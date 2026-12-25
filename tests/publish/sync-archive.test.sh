#!/usr/bin/env bash
# Exercise the shipped sync and purge steps against a readable local origin/edge.
# No credentials, sockets or real AWS/Cloudflare calls are involved.
set -euo pipefail
export PYTHONDONTWRITEBYTECODE=1
cd "$(dirname "$0")/../.."
python3 - <<'PY'
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

root = Path.cwd()
passed = 0


def check(condition, message):
    global passed
    assert condition, message
    passed += 1
    print('ok   ', message, flush=True)


def tree(path):
    return {p.relative_to(path).as_posix(): p.read_bytes()
            for p in path.rglob('*') if p.is_file()}


def put(base, key, value, stamp):
    path = base / key
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(value)
    os.utime(path, (stamp, stamp))


def archive(generation, by_hash=True):
    result = {'pool/shared.deb': b'reproducible keyring'}
    packages = [f'pool/product_{generation}_{arch}.deb' for arch in ('amd64', 'arm64', 'all')]
    result.update({key: key.encode() for key in packages})
    for arch in ('amd64', 'arm64'):
        prefix = f'dists/stable/main/binary-{arch}/'
        result[prefix + 'Packages'] = ''.join(
            f'Package: product\nFilename: {key}\n\n' for key in packages).encode() + \
            b'Package: glyndor-archive-keyring\nFilename: pool/shared.deb\n\n'
        result[prefix + 'Packages.gz'] = b'compressed ' + result[prefix + 'Packages']
        result[prefix + 'Release'] = f'architecture {arch} generation {generation}'.encode()
    indices = {key: value for key, value in result.items() if key.startswith('dists/')}
    # The copy apt asks for when the index offers Acquire-By-Hash, beside each
    # file. An archive from before the field has neither the field nor copies.
    if by_hash:
        for key, value in indices.items():
            result[key.rsplit('/', 1)[0] + '/by-hash/SHA256/' + hashlib.sha256(value).hexdigest()] = value
    release = (b'Acquire-By-Hash: yes\n' if by_hash else b'') + b'SHA256:\n' + b''.join(
        f' {hashlib.sha256(value).hexdigest()} {len(value)} {key.removeprefix("dists/stable/")}\n'.encode()
        for key, value in indices.items())
    result.update({'dists/stable/Release': release,
                   'dists/stable/InRelease': b'signed fixture ' + release,
                   'dists/stable/Release.gpg': f'signature {generation}'.encode(),
                   'glyndor-archive-keyring.deb': f'keyring {generation}'.encode(),
                   'glyndor-archive-keyring.deb.asc': f'keyring signature {generation}'.encode(),
                   'install/product': f'installer {generation}'.encode(),
                   'index.html': f'page {generation}'.encode()})
    return result


# Two archives a publish can start from: one already offered by hash, and one
# from before Acquire-By-Hash, whose InRelease sends every client to the fixed
# names. The second is what the first publish with the field replaces.
old, legacy, new = archive('old'), archive('old', by_hash=False), archive('new')
retired = 'dists/stable/retired-index'
old[retired] = legacy[retired] = b'allowed residual metadata'
old_pool = {key for key in old if key.startswith('pool/') and key not in new}
new_pool = {key for key in new if key.startswith('pool/') and key not in old}
copy_keys = {key for key in new if '/by-hash/' in key}
signed_index = {'dists/stable/InRelease', 'dists/stable/Release', 'dists/stable/Release.gpg'}
mutable = {key for key in new if not key.startswith('pool/') and key not in copy_keys | signed_index}
check(b'Acquire-By-Hash' not in legacy['dists/stable/InRelease'] and not any('/by-hash/' in k for k in legacy),
      'the archive from before the field has neither the field nor copies')


def residual_of(start):
    """What a converged bucket keeps besides the new build: no pass over dists/
    deletes, so the residual index and every earlier by-hash copy stay."""
    return {key: value for key, value in start.items()
            if key == retired or ('/by-hash/' in key and key not in new)}


check(len(residual_of(old)) == 7 and len(residual_of(legacy)) == 1,
      'the fixture has old copies to keep, and none from before the field')


def declared_by_name(index):
    """(path under dists/stable, sha256) of every file a fixture InRelease declares."""
    return [(path, sha) for sha, _, path in
            (line.split() for line in index.decode().splitlines() if line.startswith(' '))]

# Extract the actual block bodies, so fail-fast and delegation are exercised too.
lines = (root / '.github/workflows/publish.yml').read_text().splitlines()


def step(name):
    start = next(i for i, line in enumerate(lines) if line.startswith('      - name: ' + name))
    run = next(i for i in range(start + 1, len(lines)) if lines[i] == '        run: |')
    body = []
    for line in lines[run + 1:]:
        if line.strip() and not line.startswith(' ' * 10):
            break
        body.append(line[10:])
    return '\n'.join(body) + '\n'


publish = step('Publish to R2')
purge = step('Purge Cloudflare cache')
check('./scripts/publish/sync-archive.sh' in publish, 'workflow delegates to the script under test')
check('./scripts/publish/purge-cache.sh' in purge, 'workflow delegates to the real purge script')
immutable = ['--cache-control', 'public, max-age=31536000, immutable']
day = ['--cache-control', 'public, max-age=86400']
signed_names = ['dists/stable/InRelease', 'dists/stable/Release', 'dists/stable/Release.gpg']
passes = [
    ['--no-progress', '--size-only', '--exclude', '*', '--include', 'pool/*'] + immutable,
    ['--no-progress', '--size-only', '--exclude', '*', '--include', 'dists/*/by-hash/*'] + immutable,
    ['--no-progress', '--exclude', '*'] + [arg for name in signed_names for arg in ('--include', name)] + day,
    ['--no-progress', '--exclude', 'pool/*', '--exclude', 'dists/*/by-hash/*']
    + [arg for name in signed_names for arg in ('--exclude', name)] + day,
    ['--delete', '--no-progress', '--size-only', '--exclude', '*', '--include', 'pool/*'] + immutable,
]
expected_calls = [['s3', 'sync', 'public/', 's3://glyndor-apt/'] + args
                  for args in passes]

list_call = ['s3api', 'list-objects-v2', '--bucket', 'glyndor-apt', '--prefix', 'install/',
             '--output', 'json', '--no-paginate']
# settle-pool-bytes.sh downloads the pool, into a directory of its own, before pass 1.
download_call = ['s3', 'sync', 's3://glyndor-apt/pool/', 'DOWNLOAD', '--no-progress']
complete_calls = [download_call] + expected_calls + [list_call, list_call]

with tempfile.TemporaryDirectory() as temp:
    work = Path(temp)
    (work / 'scripts').symlink_to(root / 'scripts', target_is_directory=True)
    (work / 'bin').mkdir()
    for command in ('aws', 'curl'):
        (work / 'bin' / command).symlink_to(root / 'tests/fixtures/publish' / (command + '.py'))
    # The delay between two attempts at a pass is recorded, not slept.
    (work / 'bin/sleep').write_text('#!/bin/sh\necho "$@" >> "$SLEEPS"\n')
    (work / 'bin/sleep').chmod(0o755)
    for name, body in [('publish', publish), ('purge', purge)]:
        (work / (name + '.sh')).write_text(body)
    # Separate bash -e processes match Actions steps. A failed step stops the job.
    (work / 'job.sh').write_text('bash -e publish.sh\nbash -e purge.sh\necho PUBLICATION_COMPLETE\n')
    env = dict(os.environ, PATH=str(work / 'bin') + ':' + os.environ['PATH'],
               AWS_ACCESS_KEY_ID='fixture', AWS_SECRET_ACCESS_KEY='fixture',
               AWS_ENDPOINT_URL='https://r2.invalid', CF_TOKEN='fixture', CF_ZONE='test-zone',
               ARCHIVE_URL='https://apt.invalid', CF_API_BASE='https://cloudflare.invalid', PRUNED_PATHS='pruned-installers.txt',
               BUCKET=str(work / 'bucket'), FAKE_BUCKET=str(work / 'bucket'), EDGE=str(work / 'edge'),
               AWS_STATE=str(work / 'state'), AWS_CALLS=str(work / 'aws-calls'),
               AWS_WRITES=str(work / 'writes'), PURGE_CALLS=str(work / 'purges'), SLEEPS=str(work / 'sleeps'))

    def reset(start=old):
        for directory in ('public', 'bucket', 'edge'):
            shutil.rmtree(work / directory, ignore_errors=True)
            (work / directory).mkdir()
        for key, value in new.items():
            put(work / 'public', key, value, 2000)
        for key, value in start.items():
            put(work / 'bucket', key, value, 1000)
            if not key.startswith('pool/'):
                put(work / 'edge', key, value, 1000)
        put(work / 'edge', 'pool/shared.deb', b'bad cached copy', 1000)

    def run(fail_pass=0, after=0, fail_purge=0, order='forward', missing=None, version=None, extra=None):
        for name in ('state', 'aws-calls', 'writes', 'purges', 'sleeps'):
            (work / name).unlink(missing_ok=True)
        current = dict(env, FAIL_PASS=str(fail_pass), FAIL_AFTER=str(after),
                       FAIL_PURGE=str(fail_purge), OBJECT_ORDER=order)
        if missing:
            current.pop(missing)
        if version:
            current['FAKE_AWS_VERSION'] = version
        current.update(extra or {})
        return subprocess.run(['bash', '-e', 'job.sh'], cwd=work, env=current,
                              capture_output=True, text=True)

    def records(name):
        path = work / name
        found = [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []
        if name == 'aws-calls':
            for call in found:
                if call[:3] == download_call[:3]:
                    call[3] = 'DOWNLOAD'
        return found

    def converged(result, label, start=old):
        check(result.returncode == 0 and 'PUBLICATION_COMPLETE' in result.stdout, label + ': retry succeeds')
        check(tree(work / 'bucket') == dict(new, **residual_of(start)),
              label + ': origin converges, keeping the residual index and the earlier by-hash copies')
        edge = tree(work / 'edge')
        check(all(edge.get(key, tree(work / 'bucket').get(key)) == value for key, value in new.items()),
              label + ': all published URLs are readable through the edge with correct bytes')
        check(records('aws-calls') == complete_calls, label + ': exact AWS argv and pass order')
        check(len(records('purges')) == 2, label + ': content and index purges both execute')

    reset()
    converged(run(), 'positive control')
    # All credentials must fail before the first write, not merely at fake AWS.
    for credential in ('AWS_ACCESS_KEY_ID', 'AWS_SECRET_ACCESS_KEY', 'AWS_ENDPOINT_URL'):
        reset()
        result = run(missing=credential)
        check(result.returncode != 0 and credential + ' is not configured.' in result.stdout,
              credential + ': named credential rejection')
        check(not records('aws-calls') and tree(work / 'bucket') == old, 'credential rejection writes nothing')

    # A CLI that does not read AWS_ENDPOINT_URL would send the sync to AWS, so it
    # is refused before the first call; the oldest that reads it is accepted.
    for version, accepted in (('aws-cli/2.12.9 Python/3.11', False), ('aws-cli/1.28.0 Python/3.11', False),
                              ('not a version', False), ('aws-cli/2.13.0 Python/3.11', True),
                              ('aws-cli/1.29.0 Python/3.11', True)):
        reset()
        result = run(version=version)
        if accepted:
            check(result.returncode == 0 and len(records('aws-calls')) == len(complete_calls),
                  version + ': a CLI that reads the endpoint from the environment syncs')
        else:
            check(result.returncode != 0 and 'does not read AWS_ENDPOINT_URL' in result.stdout,
                  version + ': refused for the endpoint it would ignore')
            check(not records('aws-calls') and tree(work / 'bucket') == old, version + ': and nothing is written')

    # Two variables decide the endpoint ahead of AWS_ENDPOINT_URL. Set, even empty,
    # each one stops the sync before its first call.
    for name, value in (('AWS_ENDPOINT_URL_S3', 'https://elsewhere.invalid'), ('AWS_ENDPOINT_URL_S3', ''),
                        ('AWS_IGNORE_CONFIGURED_ENDPOINT_URLS', 'true')):
        reset()
        result = run(extra={name: value})
        check(result.returncode != 0 and f'{name} is set, and it would decide the S3 endpoint' in result.stdout,
              f'{name}={value!r}: refused for the endpoint it would decide')
        check(not records('aws-calls') and tree(work / 'bucket') == old, f'{name}={value!r}: and nothing is written')

    # Every point a pass can fail at, from an archive already offered by hash and
    # from one before the field: the first publish that carries it starts from
    # the second.
    for start_name, start in (('by hash', old), ('before the field', legacy)):
        start_pool = {key for key in start if key.startswith('pool/') and key not in new}
        new_copies = {key for key in copy_keys if key not in start}
        for order in ('forward', 'reverse'):
            for phase, count in ((1, len(new_pool)), (2, len(new_copies)), (3, len(signed_index)),
                                 (4, len(mutable)), (5, len(start_pool))):
                for after in range(1, count + 1):
                    label = f'{start_name}, {order} pass {phase} after {after}/{count}'
                    reset(start)
                    result = run(phase, after, order=order)
                    check(result.returncode == (1 if phase in (3, 4) else 42)
                          and f'injected aws failure: pass {phase} after {after} writes'
                          in result.stderr, label + ': preserves the injected failure')
                    check('PUBLICATION_COMPLETE' not in result.stdout and not records('purges'),
                          label + ': no success or purge after failed sync')
                    attempts = 3 if phase in (3, 4) else 1
                    check(records('aws-calls') == [download_call] + expected_calls[:phase - 1]
                          + [expected_calls[phase - 1]] * attempts,
                          label + ': the pass is attempted that often and no later sync executes')
                    writes = records('writes')
                    last = [entry for entry in writes if entry[0] == phase]
                    check(len(last) == after, label + ': failure occurs after N visible mutations')
                    expected = dict(start)
                    if phase >= 2:
                        expected.update({key: new[key] for key in new_pool})
                    if phase >= 3:
                        expected.update({key: new[key] for key in new_copies})
                    if phase >= 4:
                        expected.update({key: new[key] for key in signed_index})
                    if phase >= 5:
                        expected.update({key: new[key] for key in mutable})
                    for _, action, key in last:
                        if action == 'upload':
                            expected[key] = new[key]
                        else:
                            expected.pop(key)
                    check(tree(work / 'bucket') == expected, label + ': exact accessible keys and bytes')
                    visible = expected['dists/stable/InRelease']
                    declared = declared_by_name(visible)
                    # What the read-back compares: each file the visible index
                    # declares, fetched by its fixed name, against its hash.
                    by_name_stale = [path for path, sha in declared
                                     if hashlib.sha256(expected.get('dists/stable/' + path, b'')).hexdigest() != sha]
                    if b'Acquire-By-Hash: yes' in visible:
                        # A client that offers by hash asks for the copies the
                        # visible InRelease declares, and every one is served:
                        # the new InRelease never lands before its copies.
                        copies = ['dists/stable/' + path.rsplit('/', 1)[0] + '/by-hash/SHA256/' + sha
                                  for path, sha in declared]
                        check(declared and all(hashlib.sha256(expected.get(key, b'')).hexdigest()
                                               == key.rsplit('/', 1)[1] for key in copies),
                              label + ': every by-hash copy the visible InRelease declares is served')
                    else:
                        # An InRelease from before the field sends every client
                        # to the fixed names, and they are unchanged for as long
                        # as it is the one served.
                        check(declared and not by_name_stale,
                              label + ': the index from before the field is served over the files it declares')
                    # A fixed-name file that is not the declared one is left only
                    # under the new InRelease, by a cut after it landed and before
                    # pass 4 wrote the fixed names. A client that offers by hash
                    # does not see it (above), and the read-back, which compares
                    # each file the index declares by its fixed name, names it.
                    if by_name_stale:
                        check(phase in (3, 4) and visible == new['dists/stable/InRelease'],
                              label + ': a stale fixed-name file is left only under the new index, before pass 4 ends')
                    # The metadata passes may mix generations; all referenced pool versions still exist.
                    if phase <= 4:
                        indices = [value for key, value in expected.items() if key.endswith('/Packages')]
                        check(all(line.split()[1] in expected for value in indices
                                  for line in value.decode().splitlines() if line.startswith('Filename:')),
                              label + ': every visible Packages reference remains accessible')
                    else:
                        check(len(start_pool - expected.keys()) == after,
                              label + ': stale edge indices can reference already deleted packages')
                    check(tree(work / 'edge').get('dists/stable/InRelease') == start['dists/stable/InRelease'],
                          label + ': failed sync leaves the previous cached index')
                    check('upload: ' in result.stdout, label + ': AWS output remains visible')
                    converged(run(order=order), label, start)

    # A failure of pass 3 or 4 that clears is repaired inside the same publish.
    def slept():
        path = work / 'sleeps'
        return path.read_text().split() if path.exists() else []

    for phase, count in ((3, len(signed_index)), (4, len(mutable))):
        for after in (1, count):
            for times in (1, 2):
                label = f'pass {phase} fails {times} time(s) after {after} writes'
                reset()
                result = run(phase, after, extra={'FAIL_TIMES': str(times)})
                check(result.returncode == 0 and 'PUBLICATION_COMPLETE' in result.stdout, label + ': publishes')
                check(result.stdout.count('::warning::publish pass failed on attempt') == times
                      and '::error::' not in result.stdout, label + ': each failed attempt is reported')
                check(slept() == ['10'] * times, label + ': waits between attempts')
                check(records('aws-calls') == [download_call] + expected_calls[:phase - 1]
                      + [expected_calls[phase - 1]] * (times + 1) + expected_calls[phase:] + [list_call, list_call],
                      label + ': only that pass is attempted again')
                check(tree(work / 'bucket') == dict(new, **residual_of(old)), label + ': origin converges')
        reset()
        result = run(phase, 1)
        check(result.returncode == 1 and 'PUBLICATION_COMPLETE' not in result.stdout and not records('purges'),
              f'pass {phase} that keeps failing: the job fails')
        check('::warning::publish pass failed on attempt 3 of 3' in result.stdout and slept() == ['10', '10']
              and '::error::the signed index may be served over index files it does not declare' in result.stdout,
              f'pass {phase} that keeps failing: three attempts, two waits, and it says what is left')

    for batch, group in ((1, 'content'), (2, 'index')):
        reset()
        result = run(fail_purge=batch)
        label = f'purge {group} failure'
        check(result.returncode != 0 and f'Cloudflare purge failed on {group} batch {batch}' in result.stdout
              and 'injected purge failure' in result.stdout, label + ': real purge rejects API response')
        check('PUBLICATION_COMPLETE' not in result.stdout and 'Cloudflare cache purged,' not in result.stdout,
              label + ': no success declared')
        check(tree(work / 'bucket') == dict(new, **residual_of(old)), label + ': origin already replaced')
        check(len(records('purges')) == batch, label + ': no subsequent purge batch')
        edge = tree(work / 'edge')
        check(edge['dists/stable/InRelease'] == old['dists/stable/InRelease'], label + ': stale index stays cached')
        check(all(key not in tree(work / 'bucket') for key in old_pool),
              label + ': stale index references missing origin packages; no rollback')
        check(('install/product' in edge) == (batch == 1), label + ': exact partial content eviction')
        converged(run(), label)

print(f'{passed} passed, 0 failed')
print(f'DONE sync-archive.test.sh {passed} 0')
PY
