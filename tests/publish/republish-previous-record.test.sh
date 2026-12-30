#!/usr/bin/env bash
# The publication record and the verify mode of republish-previous.sh. The record is kept, and uploaded, only when
# the publish step says it wrote it after the bucket was replaced. The steps after the replacement (the purge, the
# installers and the read-back) run under --stop-after or under --verify, in that order, and a failure in any of
# them fails the run with the record already written. The steps after the replacement are stubs that fail when
# the case says so. The other parts are republish-previous.test.sh and republish-previous-index.test.sh; the
# fixtures are in tests/fixtures/publish/republish_harness.py.
set -euo pipefail
export PYTHONDONTWRITEBYTECODE=1
python3 - <<'PY'
import os
import http.server
import shutil
import subprocess
import sys
import tempfile
import threading
from pathlib import Path

root = Path.cwd()
sys.path.insert(0, str(root / 'tests/fixtures/publish'))
from republish_harness import build, make_deb, sha

with tempfile.TemporaryDirectory() as temp:
    work = Path(temp)
    globals().update(vars(build(work, root)))

    # The public address the verify mode reads back: a local server that answers 404 unless a case says otherwise, so no
    # case reaches the network. ANSWER maps a request path to the status the server gives it.
    ANSWER = {}
    SEEN = []

    class Edge(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            SEEN.append(self.path)
            self.send_response(ANSWER.get(self.path, 404))
            self.send_header('Content-Length', '0')
            self.end_headers()

        def log_message(self, *args):
            pass

    edge = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Edge)
    threading.Thread(target=edge.serve_forever, daemon=True).start()
    LOCAL = f'http://127.0.0.1:{edge.server_address[1]}'
    (work / 'nosleep').mkdir()
    (work / 'nosleep/sleep').write_text('#!/bin/sh\nexit 0\n')
    (work / 'nosleep/sleep').chmod(0o755)

    # --- the record of a publication is kept, and uploaded, only when the publish step says it wrote it after the bucket
    # was replaced. The steps after the replacement are stubs that fail when the case says so.
    def finished_tree(name, real_write=True):
        tree = stub_tree(name, build='real')

        def stub(path, body):
            (tree / path).write_text('#!/usr/bin/env bash\n' + body)
            (tree / path).chmod(0o755)
        # Each step names itself in STEP_LOG, when a case gives one, so a case can say which steps ran.
        stub('scripts/build/build-installers.sh', 'exit 0\n')
        stub('scripts/publish/sync-archive.sh', 'exit 0\n')
        # The prefix the purge is asked for is recorded on its own line, in PREFIX_LOG, so the step lists above stay as they are.
        stub('scripts/publish/purge-cache.sh', 'echo purge >> "${STEP_LOG:-/dev/null}"\n'
             'echo "prefix=${PURGE_PREFIX-unset}" >> "${PREFIX_LOG:-/dev/null}"\n'
             '[ -z "${PURGE_FAIL:-}" ] || { echo "purge failed" >&2; exit 1; }\n')
        stub('scripts/verify/verify-installers.sh', 'echo installers >> "${STEP_LOG:-/dev/null}"\n'
             '[ -z "${INSTALLERS_FAIL:-}" ] || { echo "installers failed" >&2; exit 1; }\n')
        stub('scripts/verify/verify-published.sh', 'echo read-back >> "${STEP_LOG:-/dev/null}"\n'
             '[ -z "${READBACK_FAIL:-}" ] || { echo "read-back failed" >&2; exit 1; }\n')
        if real_write:
            shutil.copy(root / 'scripts/verify/write-publication-record.sh', tree / 'scripts/verify/write-publication-record.sh')
        else:
            stub('scripts/verify/write-publication-record.sh', 'echo "::error::the index that was published cannot be recorded" >&2\nexit 1\n')
        return tree
    kept_built = work / 'built-kept'
    kept_built.write_bytes(built_at('Thu, 24 Dec 2026 10:00:00 UTC'))
    kept_record = f'2026-12-24T10:00:00Z {sha(kept_built.read_bytes())}\n'

    # The index this run builds: the same packages as the kept one, except the keyring, which the new build replaces with
    # a new version. The old keyring is therefore the one package the recovery removes.
    built_tsv = ''.join(
        ('glyndor-archive-keyring\t1.0.1\tall\tpool/main/g/glyndor-archive-keyring/glyndor-archive-keyring_1.0.1_all.deb\t'
         + '\t'.join(line.split('\t')[4:6]) + '\n') if line.split('\t')[0] == 'glyndor-archive-keyring' else line + '\n'
        for line in tsv.splitlines())
    # The bucket before the run: the served packages, the old keyring among them, and what a case adds.
    def kept_bucket(extra=None):
        objects = {line.split('\t')[3]: b'served' for line in tsv.splitlines()}
        objects.update(extra or {})
        return objects

    def kept_case(label, extra=None, tamper_fn=None, tree_name=None, built=kept_built, publish_extra=None, real_write=True,
                  bucket_extra=None):
        output = work / f'github-output-{label}'
        output.write_text('')
        steps_file = work / f'steps-{label}'
        steps_file.write_text('')
        packages = work / f'built-packages-{label}'
        packages.write_bytes(stanzas(built_tsv))
        built_pool = work / f'built-pool-{label}'
        built_pool.write_text(''.join(line.split('\t')[3] + '\n' for line in built_tsv.splitlines()))
        env = {'BUILT_INRELEASE': str(built), 'BUILT_PACKAGES': str(packages), 'BUILT_POOL': str(built_pool), 'INDEX_NOW': '1800000000',
               'GITHUB_OUTPUT': str(output), 'STEP_LOG': str(steps_file), 'PREFIX_LOG': str(work / f'prefix-{label}')}
        env.update(extra or {})
        result, text, gh_log, case = run_case(f'kept-{label}', rows, served, served_tsv=tsv, bucket_index=served_body,
                                              env_extra=env, tree=finished_tree(tree_name or f'tree-kept-{label}', real_write),
                                              tamper=tamper_fn, publish_extra=publish_extra, base_url=LOCAL,
                                              bucket_files=kept_bucket(bucket_extra))
        record = case / 'out/record/published-index'
        written = record.read_text() if record.exists() else 'absent'
        return result, text, written, output.read_text(), case
    # The bucket is replaced: the record is written, its output is set, and the run fails when a later step fails.
    for label, flag in (('purge', 'PURGE_FAIL'), ('installers', 'INSTALLERS_FAIL'), ('read-back', 'READBACK_FAIL')):
        result, text, written, output, case = kept_case(label, {flag: '1'})
        check(result.returncode != 0 and written == kept_record and output == 'record=written\n',
              f'a --publish whose {label} fails after the bucket is replaced keeps the record, sets its output, and exits non-zero')
    result, text, written, output, case = kept_case('clean')
    check(result.returncode == 0 and written == kept_record and output == 'record=written\n',
          'a --publish that completes keeps the record and sets its output, and exits zero')
    # Refused before the replacement: no output, and a record left by an earlier step is not kept either.
    def stale(state):
        (state.parent / 'out/record').mkdir(parents=True, exist_ok=True)
        (state.parent / 'out/record/published-index').write_text('2026-11-26T16:00:00Z ' + '0' * 64 + '\n')
    older_built = work / 'built-kept-older'
    older_built.write_bytes(built_at('Tue, 22 Dec 2026 10:00:00 UTC'))
    result, text, written, output, case = kept_case('refused', built=older_built, tamper_fn=stale)
    check(result.returncode == 1 and written == 'absent' and output == '',
          'a --publish refused before the bucket is replaced keeps no record and sets no output, and a stale record is removed')

    # --- --stop-after record: the record and its output, and nothing after the replacement: no purge, no installers, no
    # read-back. The verify mode then does those three, in that order, on what the publish left; and each failure in it
    # fails the run with the record already written.
    result, text, written, output, case = kept_case('stop', publish_extra=['--stop-after', 'record'])
    stopped = (work / 'steps-stop').read_text().split()
    check(result.returncode == 0 and written == kept_record and output == 'record=written\n' and stopped == [],
          '--stop-after record returns after the record and its output, and calls neither the purge nor the read-back')
    def verify_args(case):
        return ['--verify', str(case / 'state'), '--base-url', LOCAL, '--pubkey', str(ARCHIVE_PUB),
                '--out', str(case / 'out')]
    def run_verify(tree, case, label, env_extra=None):
        steps_file = work / f'steps-verify-{label}'
        steps_file.write_text('')
        env = dict(os.environ, STEP_LOG=str(steps_file), PREFIX_LOG=str(work / f'prefix-verify-{label}'))
        env.update(env_extra or {})
        result = subprocess.run(['bash', str(tree / 'scripts/publish/republish-previous.sh'), *verify_args(case)],
                                cwd=tree, env=env, capture_output=True, text=True)
        return result, steps_file.read_text().split()
    result, steps = run_verify(work / 'tree-kept-stop', work / 'kept-stop', 'alone')
    check(result.returncode == 0 and steps == ['purge', 'installers', 'read-back'],
          'verify mode alone runs the purge, the installers and the read-back, in that order, on the state the publish left')
    for label, flag in (('purge', 'PURGE_FAIL'), ('installers', 'INSTALLERS_FAIL'), ('read-back', 'READBACK_FAIL')):
        result, text, written, output, case = kept_case(f'stop-{label}', publish_extra=['--stop-after', 'record'])
        result, steps = run_verify(work / f'tree-kept-stop-{label}', case, label, {flag: '1'})
        check(result.returncode != 0 and written == kept_record and output == 'record=written\n',
              f'verify mode fails the run when the {label} fails, and the record was written before it')
    # An unknown value of --stop-after is refused before anything runs.
    case = work / 'kept-stop'
    unknown = subprocess.run(['bash', str(work / 'tree-kept-stop/scripts/publish/republish-previous.sh'), '--publish',
                              str(case / 'state'), '--previous', str(case / 'previous'), '--base-url', 'https://apt.invalid',
                              '--pubkey', str(ARCHIVE_PUB), '--out', str(case / 'out'), '--run', '50', '--self', '99',
                              '--stop-after', 'nothing'], cwd=work / 'tree-kept-stop', env=dict(os.environ, STEP_LOG=str(work / 'steps-unknown')),
                             capture_output=True, text=True)
    check(unknown.returncode == 2 and 'usage: republish-previous.sh' in unknown.stderr,
          'an unknown value of --stop-after is refused with the usage')
    # The verify mode refuses what it cannot run on: no base URL, and a state that --prepare did not leave.
    verify_tree = work / 'tree-kept-stop'
    no_base = subprocess.run(['bash', str(verify_tree / 'scripts/publish/republish-previous.sh'), '--verify', str(case / 'state'),
                              '--pubkey', str(ARCHIVE_PUB), '--out', str(case / 'out')], cwd=verify_tree, capture_output=True, text=True)
    check(no_base.returncode == 2, 'the verify mode refuses a run without the base URL, with the usage')
    empty_state = work / 'empty-state'
    empty_state.mkdir(exist_ok=True)
    no_state = subprocess.run(['bash', str(verify_tree / 'scripts/publish/republish-previous.sh'), '--verify', str(empty_state),
                               '--base-url', 'https://apt.invalid', '--pubkey', str(ARCHIVE_PUB), '--out', str(case / 'out')],
                              cwd=verify_tree, capture_output=True, text=True)
    check(no_state.returncode == 1 and '--verify: ' in no_state.stdout + no_state.stderr
          and 'holds no state of --prepare' in no_state.stdout + no_state.stderr,
          'the verify mode refuses a state that --prepare did not leave, and says so')
    # The bucket is replaced and the record cannot be written: one error line says so and what to do; nothing is kept.
    result, text, written, output, case = kept_case('write-fail', publish_extra=['--stop-after', 'record'], real_write=False)
    check(result.returncode == 1 and written == 'absent' and output == '' and text.count('::error::') == 1
          and 'the bucket was replaced by this run and no record was written' in text and 'run the recovery again' in text,
          'a record that cannot be written after the replacement fails with one error line that says the bucket was replaced')
    # The record is written but the workflow cannot be told: the run fails, and says so.
    result, text, written, output, case = kept_case('output-fail', {'GITHUB_OUTPUT': str(work / 'no-such-dir' / 'output')},
                                                    publish_extra=['--stop-after', 'record'])
    check(result.returncode == 1 and written == kept_record and 'the workflow was not told' in text,
          'a record written but not announced fails the run, and says the workflow was not told')

    # --- the removed packages: the list is kept in the state folder, and the verify mode reads each of them back.
    keyring_path = next(line.split('\t')[3] for line in tsv.splitlines() if line.split('\t')[0] == 'glyndor-archive-keyring')
    result, text, written, output, case = kept_case('removed-list')
    listed = (case / 'state/removed-pool.txt').read_text().split('\n') if (case / 'state/removed-pool.txt').exists() else None
    check(result.returncode == 0 and listed is not None and keyring_path in listed
          and not any(p.startswith('pool/main/p/podup') or p.startswith('pool/main/e/epistle') for p in listed if p),
          'a --publish keeps the list of the packages it removed in the state, and the packages both indexes name are not in it: ' + repr(listed))
    removed = [p for p in (listed or []) if p]
    def prefix_seen(label):
        path = work / f'prefix-{label}'
        return path.read_text().split() if path.exists() else None
    # The publish mode runs the same purge, and asks it for the whole of pool/ with the list it was given.
    check(prefix_seen('removed-list') == ['prefix=pool/'],
          'a --publish with removed packages asks the purge for the whole of pool/: ' + repr(prefix_seen('removed-list')))
    # A list with no path in it is a valid list: the verify mode says so in one line, and purges nothing.
    result, steps = run_verify(work / 'tree-kept-removed-list', case, 'removed-list')
    check(result.returncode == 0 and 'answer 404 or 403 through' in result.stdout and steps == ['purge', 'installers', 'read-back'],
          'verify mode reads each removed package back and answers 404 or 403, then runs the purge and the read-back')
    check(prefix_seen('verify-removed-list') == ['prefix=pool/'],
          'verify mode asks the purge for the whole of pool/ with a list of removed packages: ' + repr(prefix_seen('verify-removed-list')))
    (case / 'state/removed-pool.txt').write_text('')
    result, steps = run_verify(work / 'tree-kept-removed-list', case, 'removed-none')
    check(result.returncode == 0 and 'this recovery removed no package; everything under pool/ is purged all the same' in result.stdout
          and steps == ['purge', 'installers', 'read-back'],
          'an empty list of removed packages is valid and is said in one line, with the whole of pool/ purged all the same')
    check(prefix_seen('verify-removed-none') == ['prefix=pool/'],
          'verify mode asks the purge for the whole of pool/ with an empty list of removed packages: ' + repr(prefix_seen('verify-removed-none')))
    (case / 'state/removed-pool.txt').unlink()
    result, steps = run_verify(work / 'tree-kept-removed-list', case, 'removed-missing')
    check(result.returncode == 1 and 'holds no list of the packages this recovery removed' in result.stdout + result.stderr
          and steps == [], 'verify mode refuses a state with no list of removed packages, before the purge')
    (case / 'state/removed-pool.txt').write_text(removed[0] + '\n' if removed else '')
    if removed:
        ANSWER['/' + removed[0]] = 200
        result, steps = run_verify(work / 'tree-kept-removed-list', case, 'removed-200', {'PATH': f"{work / 'nosleep'}:{os.environ['PATH']}"})
        ANSWER.clear()
        check(result.returncode == 1 and f"{LOCAL}/{removed[0]} still answers 200" in result.stdout + result.stderr
              and 'run this workflow again' in result.stdout + result.stderr and 'read-back' not in steps,
              'a removed package that still answers 200 fails the step, names its URL, and says to run this workflow again')

    # --- THE case of the bad publication: its package is in the bucket, absent from the kept index and not built. It is listed,
    # and the read-back asks for it under its three spellings. Its name holds '+', so the three spellings differ.
    BAD_PLUS = 'pool/main/p/podup/podup+x_9.9.9_amd64.deb'
    result, text, written, output, case = kept_case('bad-package', bucket_extra={BAD_PLUS: b'bad publication'})
    listed = (case / 'state/removed-pool.txt').read_text().splitlines() if (case / 'state/removed-pool.txt').exists() else None
    check(result.returncode == 0 and listed is not None and BAD_PLUS in listed,
          'the package a bad publication left in the bucket, which the kept index does not name, is listed for removal: ' + repr(listed))
    SEEN.clear()
    result, steps = run_verify(work / 'tree-kept-bad-package', case, 'bad-package')
    asked = sorted(p for p in SEEN if 'x_9.9.9' in p)
    check(result.returncode == 0 and asked == sorted(['/' + BAD_PLUS, '/' + BAD_PLUS.replace('+', '%2B'), '/' + BAD_PLUS.replace('+', '%2b')]),
          'the read-back asks for the removed package under its three spellings: ' + repr(asked))
    ANSWER['/' + BAD_PLUS.replace('+', '%2b')] = 200
    result, steps = run_verify(work / 'tree-kept-bad-package', case, 'bad-package-200',
                               {'PATH': f"{work / 'nosleep'}:{os.environ['PATH']}"})
    ANSWER.clear()
    check(result.returncode == 1 and f"{LOCAL}/pool/main/p/podup/podup%2bx_9.9.9_amd64.deb still answers 200" in result.stdout + result.stderr,
          'one spelling of a removed package that still answers 200 fails the step, and that URL is named')
    # A mixed escape is a spelling too: the edge answers 200 only for '%2B' with '%7e', and the step fails on that address.
    BAD_BOTH = 'pool/main/p/podup/podup+x~y_9.9.9_amd64.deb'
    result, text, written, output, case = kept_case('bad-both', bucket_extra={BAD_BOTH: b'bad publication'})
    check(result.returncode == 0 and BAD_BOTH in (case / 'state/removed-pool.txt').read_text().splitlines(),
          'the package with + and ~ that a bad publication left is listed for removal, as written')
    ANSWER['/pool/main/p/podup/podup%2Bx%7ey_9.9.9_amd64.deb'] = 200
    result, steps = run_verify(work / 'tree-kept-bad-both', case, 'bad-both-200', {'PATH': f"{work / 'nosleep'}:{os.environ['PATH']}"})
    ANSWER.clear()
    check(result.returncode == 1 and f"{LOCAL}/pool/main/p/podup/podup%2Bx%7ey_9.9.9_amd64.deb still answers 200" in result.stdout + result.stderr
          and 'read-back' not in steps,
          'a mixed-escape spelling of a removed package that still answers 200 fails the step, and that URL is named')

    # --- an extra package of extra-packages.txt: recovered from its product's repository and release, and given no page ----
    extra_deb = make_deb(work, 'podup-extra', '1.2.3', 'all', b'extra as released')
    SIZE_OF[sha(extra_deb)] = len(extra_deb)
    extra_row = '\t'.join(['podup-extra', '1.2.3', 'all', 'pool/main/p/podup-extra/podup-extra_1.2.3_all.deb',
                           sha(extra_deb), str(len(extra_deb))]) + '\n'
    with_extra = dict(served)
    with_extra[('podup', 'v1.2.3')] = {'podup_1.2.3_amd64.deb': podup_deb, 'podup-extra_1.2.3_all.deb': extra_deb}
    declared = 'podup=podup-extra:all'

    def extra_case(label, index_tsv=tsv + extra_row, releases=with_extra, entries=declared):
        steps_file = work / f'steps-extra-{label}'
        steps_file.write_text('')
        tree = finished_tree(f'tree-extra-{label}')
        listing = tree / 'scripts/publish/extra-packages.txt'
        if entries is None:
            listing.unlink()
        else:
            listing.write_text('# one entry per line\n' + entries + '\n')
        for path in ('scripts/build/build-installers.sh', 'scripts/verify/verify-installers.sh',
                     'scripts/verify/verify-attestations.sh', 'scripts/verify/verify-debs.sh'):
            (tree / path).write_text('#!/usr/bin/env bash\necho "${0##*/} $*" >> "$STEP_LOG"\n')
        new_tsv = built_tsv + (extra_row if 'podup-extra' in index_tsv else '')
        packages = work / f'built-packages-extra-{label}'
        packages.write_bytes(stanzas(new_tsv))
        built_pool = work / f'built-pool-extra-{label}'
        built_pool.write_text(''.join(line.split('\t')[3] + '\n' for line in new_tsv.splitlines()))
        case_env = {'BUILT_INRELEASE': str(kept_built), 'BUILT_PACKAGES': str(packages), 'BUILT_POOL': str(built_pool),
                    'INDEX_NOW': '1800000000', 'GITHUB_OUTPUT': str(work / f'github-output-extra-{label}'),
                    'STEP_LOG': str(steps_file), 'PREFIX_LOG': str(work / f'prefix-extra-{label}')}
        objects = {line.split('\t')[3]: b'served' for line in index_tsv.splitlines()}
        result, text, gh_log, case = run_case(f'extra-{label}', rows, releases, served_tsv=index_tsv, bucket_index=served_body,
                                              env_extra=case_env, tree=tree, base_url=LOCAL, bucket_files=objects)
        return result, text, gh_log, steps_file.read_text().splitlines()

    result, text, gh_log, steps = extra_case('recovered')
    check(result.returncode == 0, 'a declared extra is recovered with its product: ' + repr(text[-300:]))
    check(any('"download"' in line and 'podup-extra_1.2.3_all.deb' in line and 'Glyndor/podup"' in line
              for line in gh_log.splitlines()) and 'Glyndor/podup-extra' not in gh_log,
          'it is downloaded from the repository of its product')
    check(any(line.startswith('verify-attestations.sh podup v1.2.3 ') and line.endswith('/debs/podup-extra') for line in steps),
          'its attestation is that of its product')
    check(any(line.startswith('verify-debs.sh --require-tag --required-like podup ') and '/debs/podup-extra ' in line
              for line in steps), 'it is held to the second signature its product is held to')
    installers = [line for line in steps if line.startswith(('build-installers.sh', 'verify-installers.sh'))]
    check(len(installers) == 2 and all(line.split()[-2:] == ['podup', 'epistle'] for line in installers),
          'no installer page is built or verified for an extra: ' + repr(installers))
    result, text, gh_log, steps = extra_case('malformed', entries='podup=podup-extra:all garbage')
    check(result.returncode == 1 and "extra-packages.txt entry 'garbage' is not <product>=<package>:<arch>" in text
          and not gh_log, 'a malformed extra-packages.txt entry refuses the recovery before any download')
    result, text, gh_log, steps = extra_case('not-in-index', index_tsv=tsv)
    check(result.returncode == 1 and 'extra-packages.txt names podup-extra, which the previous index does not hold' in text
          and not gh_log, 'an extra declared after the index was published refuses before any download')
    result, text, gh_log, steps = extra_case('undeclared', entries='')
    check(result.returncode == 1 and 'podup-extra' in text and '"download"' not in gh_log,
          'an index that holds an extra nobody declares is refused before any download')
    result, text, gh_log, steps = extra_case('no-list', entries=None)
    check(result.returncode == 1 and '/scripts/publish/extra-packages.txt, the list of additional packages' in text
          and not gh_log, 'a recovery with no list of additional packages stops, it does not take it as empty')
    other = dict(served)
    other[('podup', 'v1.2.3')] = {'podup_1.2.3_amd64.deb': podup_deb,
                                 'podup-extra_1.2.3_all.deb': make_deb(work, 'podup-extra', '1.2.3', 'all', b'changed')}
    result, text, gh_log, steps = extra_case('differ', releases=other)
    check(result.returncode == 1 and 'no release of Glyndor/podup carries the bytes the signed index names for podup-extra 1.2.3' in text,
          'an extra whose release carries other bytes is refused')

print(f'{passed[0]} passed, 0 failed')
print(f'DONE republish-previous-record.test.sh {passed[0]} 0')
PY
