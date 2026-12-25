#!/usr/bin/env bash
# Execute the shipped publish/purge bodies against local origin and edge trees.
set -euo pipefail
export PYTHONDONTWRITEBYTECODE=1
cd "$(dirname "$0")/../../.."
python3 - <<'PY'
import json
import re
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
from urllib.parse import quote
import yaml

root = Path.cwd()
steps = yaml.safe_load((root / '.github/workflows/publish.yml').read_text())['jobs']['publish']['steps']
publish = next(s for s in steps if s.get('name') == 'Publish to R2')
purge = next(s for s in steps if s.get('name', '').startswith('Purge Cloudflare cache'))
passed = 0


def check(ok, message):
    global passed
    assert ok, message
    passed += 1
    print('ok   ', message, flush=True)


with tempfile.TemporaryDirectory() as temp:
    work = Path(temp)
    (work / 'bin').mkdir()
    (work / 'scripts').symlink_to(root / 'scripts', target_is_directory=True)
    for command in ('aws', 'curl'):
        (work / 'bin' / command).symlink_to(root / 'tests/fixtures/publish' / (command + '.py'))
    # The delay between two attempts at a pass is not slept.
    (work / 'bin/sleep').write_text('#!/bin/sh\n')
    (work / 'bin/sleep').chmod(0o755)
    env = dict(os.environ, PATH=str(work / 'bin') + ':' + os.environ['PATH'],
               BUCKET=str(work / 'bucket'), FAKE_BUCKET=str(work / 'bucket'), EDGE=str(work / 'edge'),
               AWS_STATE=str(work / 'state'), AWS_CALLS=str(work / 'calls'),
               AWS_WRITES=str(work / 'writes'), DELETE_STATE=str(work / 'deletes'),
               PURGE_CALLS=str(work / 'purges'), ARCHIVE_URL='https://apt.invalid',
               CF_TOKEN='fixture', CF_ZONE='test-zone', CF_API_BASE='https://cloudflare.invalid',
               AWS_ACCESS_KEY_ID='fixture', AWS_SECRET_ACCESS_KEY='fixture',
               AWS_ENDPOINT_URL='https://r2.invalid')
    # Read the workflow's actual hand-off, so dropping or misnaming it is observable.
    pruned = purge.get('env', {}).get('PRUNED_PATHS')
    if pruned:
        env['PRUNED_PATHS'] = pruned
    journal = work / 'pruned-installers.txt'
    removed = ['install/retired', 'install/retired panel', 'install/odd?#%name']

    def put(directory, key, value='fixture'):
        path = work / directory / key
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(value)
        os.utime(path, (1000, 1000))

    def records(name):
        path = work / name
        return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []

    def reset():
        for directory in ('public', 'bucket', 'edge'):
            shutil.rmtree(work / directory, ignore_errors=True)
            (work / directory).mkdir()
        journal.unlink(missing_ok=True)
        put('public', 'dists/stable/main/binary-amd64/Packages', 'Package: glyndor-archive-keyring\nFilename: pool/current.deb\n')
        put('public', 'dists/stable/Release', 'SHA256:\n hash 1 main/binary-amd64/Packages\n')
        for key in ('dists/stable/InRelease', 'dists/stable/Release.gpg', 'pool/current.deb',
                    'glyndor-archive-keyring.deb', 'glyndor-archive-keyring.deb.asc',
                    'index.html', 'install/epistle', 'install/epistle-panel'):
            put('public', key)
        for key in removed + ['dists/stable/Release', 'pool/obsolete.deb']:
            put('bucket', key, 'old cached bytes')
            put('edge', key, 'old cached bytes')
        put('bucket', 'outside/sentinel', 'untouched')
        put('edge', 'outside/sentinel', 'untouched')

    def run(body, **overrides):
        return subprocess.run(['bash', '-e', '-c', body], cwd=work, env=dict(env, **overrides),
                              capture_output=True, text=True)

    def job(**overrides):
        for name in ('calls', 'writes', 'deletes', 'state', 'purges'):
            (work / name).unlink(missing_ok=True)
        first = run(publish['run'], **overrides)
        if first.returncode:
            return first
        return run(purge['run'], **overrides)

    def covered(result, label):
        check(result.returncode == 0 and 'Cloudflare cache purged,' in result.stdout,
              label + ': workflow publication and purge succeed: ' + result.stderr)
        urls = [u for batch in records('purges') for u in batch]
        check(all('https://apt.invalid/' + quote(k, safe='/') in urls for k in removed),
              label + ': payload covers every removed URL, with path encoding')
        check(all(not (work / 'bucket' / k).exists() and not (work / 'edge' / k).exists() for k in removed),
              label + ': removed origin and cached copies are both gone')
        check((work / 'bucket/install/epistle').exists() and (work / 'bucket/install/epistle-panel').exists(),
              label + ': built sibling installers remain readable')
        check((work / 'bucket/outside/sentinel').read_text() == 'untouched'
              and (work / 'edge/outside/sentinel').read_text() == 'untouched',
              label + ': origin and edge outside install remain intact')
        check(not any(u == 'https://apt.invalid/' for u in urls), label + ': never purges archive root')
        calls = records('calls')
        delete_at = next(i for i, record in enumerate(calls) if record[1] == 'delete-object')
        check(len([c for c in calls[:delete_at] if c[:3] == ['s3', 'sync', 'public/']]) == 5
              and (work / 'bucket/dists/stable/Release').read_bytes()
              == (work / 'public/dists/stable/Release').read_bytes(),
              label + ': metadata published before the first installer delete')
        check(all('/dists/' not in u for u in records('purges')[0])
              and all('/dists/' in u for u in records('purges')[-1]),
              label + ': content purged before metadata')

    reset()
    covered(job(), 'positive control')
    reset()
    result = job(FAIL_DELETE_AFTER='1')
    check(result.returncode == 42 and 'injected delete failure' in result.stderr,
          'partial prune fails the actual publish step')
    check(not records('purges') and all((work / 'edge' / k).exists() for k in removed),
          'failed prune stops the job before any purge')
    covered(job(), 'retry after partial prune')
    reset()
    # Pass 3 publishes the signed index; pass 2 uploads the by-hash copies, which this tree has none of.
    result = job(FAIL_PASS='3', FAIL_AFTER='1')
    check(result.returncode == 1 and 'injected aws failure: pass 3 after 1 writes' in result.stderr
          and not any(c[1] == 'delete-object' for c in records('calls')),
          'metadata failure prevents installer pruning')
    check(not records('purges'), 'metadata failure prevents purge')

    reset()
    result = run(publish['run'])
    check(result.returncode == 0, 'origin prepared for purge rejection controls')
    for bad, reason in [('missing', 'missing'), ('directory', 'missing'),
                        ('outside', 'neither install/<name> nor pool/'), ('traversal', "containing '..'")]:
        if journal.is_dir():
            journal.rmdir()
        else:
            journal.unlink(missing_ok=True)
        if bad == 'directory':
            journal.mkdir()
        elif bad == 'outside':
            journal.write_text('pool/obsolete.deb\n')
        elif bad == 'traversal':
            journal.write_text('install/../index.html\n')
        (work / 'purges').unlink(missing_ok=True)
        result = run(purge['run'])
        check(result.returncode != 0 and reason in result.stdout + result.stderr,
              'purge rejects journal: ' + bad)
        check(not records('purges'), 'invalid journal fails before any edge request: ' + bad)
    journal.write_text('')
    result = run(purge['run'])
    check(result.returncode == 0, 'existing empty journal permits ordinary purge')
    check(not any(u == 'https://apt.invalid/' for b in records('purges') for u in b),
          'empty journal never becomes archive root URL')
    journal.write_text('install/retired\n')
    (work / 'purges').unlink(missing_ok=True)
    result = run(purge['run'], FAIL_PURGE='1')
    check(result.returncode != 0 and 'installers this publish removed were not purged' in result.stdout,
          'failed API purge reports that removed installer copies can remain cached')
    check('Cloudflare cache purged,' not in result.stdout, 'failed purge never declares success')

    # A list of the two accepted shapes: a package whose name has '+' and '~' is purged under the URL the clients request,
    # with '+' sent as '+', not %2B, and '~' as it is. The edge copies of both are gone afterwards.
    plus = 'pool/main/libf/libfoo/libfoo+bar~1.0_1.0_amd64.deb'
    podup = 'pool/main/p/podup/podup_1.2.3_amd64.deb'

    def fresh():
        reset()
        result = run(publish['run'])
        check(result.returncode == 0, 'origin prepared for the shape cases')

    def purge_only(listing, **overrides):
        (work / 'purges').unlink(missing_ok=True)
        journal.write_text(listing)
        return run(purge['run'], **overrides)

    fresh()
    for key in (podup, plus):
        put('bucket', key, 'old cached bytes')
        put('edge', key, 'old cached bytes')
    result = purge_only(podup + '\n' + plus + '\n')
    urls = [u for batch in records('purges') for u in batch]
    libfoo = 'https://apt.invalid/pool/main/libf/libfoo/'
    check(result.returncode == 0 and 'https://apt.invalid/' + podup in urls
          and all(libfoo + name in urls for name in ('libfoo+bar~1.0_1.0_amd64.deb', 'libfoo%2Bbar%7E1.0_1.0_amd64.deb',
                                                      'libfoo%2bbar%7e1.0_1.0_amd64.deb')),
          'a package whose name holds + and ~ is purged under each of its three spellings: ' + result.stderr)
    check(not (work / 'edge' / podup).exists() and not (work / 'edge' / plus).exists(),
          'the cached copies of the two packages are gone from the edge')

    # Each shape that is not one of the two is refused before any request.
    refused_shapes = [
        ('an absolute path', '/pool/main/p/podup/podup_1.2.3_amd64.deb', 'neither install/<name> nor pool/'),
        ('an empty installer name', 'install/', 'neither install/<name> nor pool/'),
        ('an empty package name', 'pool/main/p/podup/', 'neither install/<name> nor pool/'),
        ('pool alone', 'pool/', 'neither install/<name> nor pool/'),
        ('a top folder that is neither', 'dists/stable/Release', 'neither install/<name> nor pool/'),
        ('a pool path that does not end in .deb', 'pool/main/p/podup/podup_1.2.3_amd64.tar', 'neither install/<name> nor pool/'),
        ('a pool path with a suffix after .deb', 'pool/main/p/podup/podup_1.2.3_amd64.deb.asc', 'neither install/<name> nor pool/'),
        ('a pool path with three folders', 'pool/main/podup/podup_1.2.3_amd64.deb', 'neither install/<name> nor pool/'),
        ('a pool path with five folders', 'pool/main/p/podup/x/podup_1.2.3_amd64.deb', 'neither install/<name> nor pool/'),
        ('a pool path with a dash-led folder', 'pool/main/p/-podup/podup_1.2.3_amd64.deb', 'neither install/<name> nor pool/'),
        ('a pool path with a control character', 'pool/main/p/podup/podup_1.2.3\x01_amd64.deb', 'neither install/<name> nor pool/'),
        ('an installer with a control character', 'install/retired\x01panel', 'neither install/<name> nor pool/'),
        ('a pool path with a empty name before .deb', 'pool/main/p/podup/.deb', 'neither install/<name> nor pool/'),
        ('a pool path with .. in its folders', 'pool/main/../p/podup_1.2.3_amd64.deb', "containing '..'"),
        ('an installer with .. in it', 'install/a/../b', "containing '..'"),
    ]
    for label, path, reason in refused_shapes:
        fresh()
        result = purge_only(path + '\n')
        check(result.returncode != 0 and reason in result.stdout + result.stderr and not records('purges'),
              'a removed path that is ' + label + ' is refused before any request')

    # A list that mixes an installer and a package: both are purged, under their own URLs.
    fresh()
    put('bucket', podup, 'old cached bytes')
    put('edge', podup, 'old cached bytes')
    result = purge_only('install/retired\n' + podup + '\n')
    urls = [u for batch in records('purges') for u in batch]
    check(result.returncode == 0 and 'https://apt.invalid/install/retired' in urls
          and 'https://apt.invalid/' + podup in urls and not (work / 'edge' / podup).exists(),
          'a list that mixes an installer and a package purges both')

    # Thirty-one paths make two requests; the second is refused by the API, and the error says what was not purged.
    fresh()
    many = [f'pool/main/p/podup/podup_{i}.0_amd64.deb' for i in range(1, 32)]
    result = purge_only('\n'.join(many) + '\n', FAIL_PURGE='2')
    urls = [u for batch in records('purges') for u in batch]
    tail = re.search(r'; (\d+) URL\(s\) of the content group were not purged, starting with (https://\S+)', result.stdout + result.stderr)
    check(result.returncode != 0 and 'failed on content batch 2' in result.stdout + result.stderr
          and len(records('purges')) == 2 and tail is not None
          and tail.group(2) in {'https://apt.invalid/' + p for p in many} and int(tail.group(1)) >= 1
          and 'Cloudflare cache purged,' not in result.stdout,
          'a second batch refused by the API fails the purge, and names the URLs that were not purged: ' + result.stdout[-300:])

    # The spellings of a removed path: as written, every '+' and '~' escaped in upper case, every one escaped in lower case
    # (apt's own). A name with neither is one URL. Measured on the live archive, the three spellings were three copies.
    spelling_cases = [
        ('a plain name is purged under its one URL', 'podup_1.2.3_amd64.deb', ['podup_1.2.3_amd64.deb']),
        ('a name with + is purged under three spellings', 'podup+1_amd64.deb',
         ['podup+1_amd64.deb', 'podup%2B1_amd64.deb', 'podup%2b1_amd64.deb']),
        ('a name with ~ is purged under three spellings', 'podup~1_amd64.deb',
         ['podup~1_amd64.deb', 'podup%7E1_amd64.deb', 'podup%7e1_amd64.deb']),
        ('a name with + and ~ is purged under nine spellings, mixed escapes included', 'podup+1~2_amd64.deb',
         ['podup+1~2_amd64.deb', 'podup+1%7E2_amd64.deb', 'podup+1%7e2_amd64.deb',
          'podup%2B1~2_amd64.deb', 'podup%2B1%7E2_amd64.deb', 'podup%2B1%7e2_amd64.deb',
          'podup%2b1~2_amd64.deb', 'podup%2b1%7E2_amd64.deb', 'podup%2b1%7e2_amd64.deb']),
    ]
    for label, name, names in spelling_cases:
        fresh()
        result = purge_only(f'pool/main/p/podup/{name}\n')
        urls = [u for batch in records('purges') for u in batch]
        expected = sorted('https://apt.invalid/pool/main/p/podup/' + n for n in names)
        check(result.returncode == 0 and sorted(u for u in urls if '/pool/' in u and 'pool/current.deb' not in u) == expected,
              label + ': ' + repr(sorted(urls)) + ' ' + result.stderr)

    # 200 removed names with a '+' are 600 URLs, in twenty requests of thirty.
    fresh()
    plus_names = [f'pool/main/p/pkg{number}/pkg{number}+1_1.0_amd64.deb' for number in range(1, 201)]
    result = purge_only('\n'.join(plus_names) + '\n')
    batches = records('purges')
    urls = [u for batch in batches for u in batch]
    pool_urls = [u for u in urls if '/pool/' in u and 'pool/current.deb' not in u]
    content = [u for u in urls if '/dists/stable/' not in u]
    index = [u for u in urls if '/dists/stable/' in u]
    check(result.returncode == 0 and len(pool_urls) == 600 and len(set(urls)) == len(urls)
          and all(len(batch) <= 30 for batch in batches)
          and len(batches) == -(-len(content) // 30) + -(-len(index) // 30),
          f'200 names with + are 600 URLs, in requests of thirty: {len(pool_urls)} package URLs in {len(batches)} requests')

    # --- PURGE_PREFIX: the whole of pool/ is asked for in one request of its own, before every other group. The shared curl
    # fixture answers only the requests that name files, so a wrapper in a folder of its own answers the prefix request and
    # hands every other request to the fixture. The wrapper records each body as it was sent, in BODIES.
    prefix_bin = work / 'prefixbin'
    prefix_bin.mkdir()
    (prefix_bin / 'sleep').write_text('#!/bin/sh\n')
    (prefix_bin / 'sleep').chmod(0o755)
    FIXTURE = root / 'tests/fixtures/publish/curl.py'
    (prefix_bin / 'curl').write_text(
        '#!/usr/bin/env python3\n'
        'import json, os, subprocess, sys\n'
        'from pathlib import Path\n'
        'args = sys.argv[1:]\n'
        'body = args[args.index("--data") + 1]\n'
        'with Path(os.environ["BODIES"]).open("a") as out:\n'
        '    out.write(body + "\\n")\n'
        'if "prefixes" in json.loads(body):\n'
        '    ok = not os.environ.get("FAIL_PREFIX")\n'
        '    print(json.dumps({"success": ok, "errors": [] if ok else [{"message": "injected prefix failure"}]}))\n'
        '    sys.exit(0)\n'
        f'sys.exit(subprocess.run([sys.executable, {str(FIXTURE)!r}] + args).returncode)\n')
    (prefix_bin / 'curl').chmod(0o755)
    PREFIXED = '{"prefixes":["apt.invalid/pool/"]}'
    listed = 'pool/main/p/podup/podup_1.2.3_amd64.deb'

    def bodies():
        path = work / 'bodies'
        return path.read_text().splitlines() if path.exists() else []

    def prefix_run(listing, prefix=None, **overrides):
        for name in ('purges', 'bodies'):
            (work / name).unlink(missing_ok=True)
        journal.write_text(listing)
        base = {key: value for key, value in env.items() if key != 'PURGE_PREFIX'}
        if prefix is not None:
            base['PURGE_PREFIX'] = prefix
        base.update(PATH=str(prefix_bin) + ':' + env['PATH'], BODIES=str(work / 'bodies'))
        base.update(overrides)
        return subprocess.run(['bash', '-e', '-c', purge['run']], cwd=work, env=base, capture_output=True, text=True)

    fresh()
    result = prefix_run(listed + '\n', 'pool/')
    sent = bodies()
    check(result.returncode == 0 and sent[:1] == [PREFIXED] and len(sent) > 1 and all('files' in json.loads(b) for b in sent[1:]),
          'with PURGE_PREFIX=pool/ the first request is the prefix one, exactly ' + PREFIXED + ', and every other names files: ' + repr(sent[:2]) + result.stderr)
    check('purged everything under apt.invalid/pool/ from the edge' in result.stdout,
          'a prefix request that worked is said in one line: ' + result.stdout[-200:])
    count = re.search(r'in (\d+) request\(s\)', result.stdout)
    check(count is not None and int(count.group(1)) == len(sent),
          'the prefix request is counted as a batch in the final count, ' + str(len(sent)) + ' requests sent: ' + (count.group(0) if count else 'no count'))
    for label, value in (('unset', None), ('empty', '')):
        fresh()
        result = prefix_run(listed + '\n', value)
        check(result.returncode == 0 and not any('prefixes' in b for b in bodies()) and 'purged everything' not in result.stdout,
              f'a PURGE_PREFIX that is {label} sends no prefix request: ' + result.stderr)
    for value in ('pool', '/pool/', 'dists/', 'pool/../', '*'):
        fresh()
        result = prefix_run(listed + '\n', value)
        check(result.returncode != 0 and f"::error::the prefix to purge is '{value}', and only pool/ is known to this step" in result.stdout + result.stderr
              and bodies() == [] and not records('purges'),
              f'PURGE_PREFIX={value!r} is refused before any request: ' + result.stdout + result.stderr)
    fresh()
    result = prefix_run(listed + '\n', 'pool/', FAIL_PREFIX='1')
    check(result.returncode != 0 and bodies() == [PREFIXED] and not records('purges')
          and 'failed on pool prefix batch 1' in result.stdout + result.stderr
          and 'the indices were not purged' in result.stdout and 'Cloudflare cache purged,' not in result.stdout,
          'a prefix request the API refuses fails the step before any files request, with the two warnings: ' + result.stdout[-300:] + result.stderr)
    fresh()
    result = prefix_run(listed + '\n', 'pool/', ARCHIVE_URL='https://apt.invalid/')
    check(result.returncode == 0 and bodies()[:1] == [PREFIXED],
          'an ARCHIVE_URL with a trailing slash gives one slash in the prefix: ' + repr(bodies()[:1]) + result.stderr)

print(f'{passed} passed, 0 failed')
print(f'DONE purge-cache-pruned.test.sh {passed} 0')
PY
