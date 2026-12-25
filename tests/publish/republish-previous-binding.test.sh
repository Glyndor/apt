#!/usr/bin/env bash
# The binding of republish-previous.sh to history and to the bucket: the --run option, the record reader and its
# failures, the records before and after the run (R1, R2), the bucket (R3), and the reads of the bucket's InRelease
# (absent, unsigned, denied, a server error, a timeout, the CLI missing, the first line only, a failed listing). Every
# case stops before anything is downloaded, built or uploaded, so before the signing key is used. The fixtures are in
# tests/fixtures/publish/republish_harness.py, shared with republish-previous.test.sh.
set -euo pipefail
export PYTHONDONTWRITEBYTECODE=1
cd "$(dirname "$0")/../.."
python3 - <<'PY'
import os
import subprocess
import sys
import tempfile
from pathlib import Path

root = Path.cwd()
sys.path.insert(0, str(root / 'tests/fixtures/publish'))
from republish_harness import build, sha

with tempfile.TemporaryDirectory() as temp:
    work = Path(temp)
    globals().update(vars(build(work, root)))

    # The records: the newest one and the one before this run (R1, R2), and the bucket (R3). Every refusal here
    # comes before the first download, so before the signing key is used. A case that proceeds shows a download.
    def downloads_of(gh_log):
        return [line for line in gh_log.splitlines() if '"download"' in line]

    def not_signed(text, marker):
        # The bucket is read by --publish, after the packages are proved: a refusal there means no keyring was built.
        return marker in text and 'keyring/glyndor-archive-keyring.deb' not in text

    def kept_only(gh_log, text, marker):
        return marker in text and not downloads_of(gh_log)

    own_index = b'published by run 50\n'
    other_index = b'some other index\n'
    # A. The bucket serves the index this run published: the run recorded its own, and nothing newer exists.
    result, text, gh_log, case = run_case(
        'own-record', rows, served, served_tsv=tsv, bucket_index=own_index,
        chain=lambda k: f'newest 50 2026-11-27T09:00:00Z {sha(own_index)}\n'
                        f'before 30 2026-11-26T16:00:00Z {k}\n')
    check(bool(downloads_of(gh_log)) and not any(m in text for m in ('would undo it', 'not the one the archive served',
                                                                     'there is nothing to recover')),
          'a run that recorded its own index, which the bucket serves, proceeds to the releases')
    # B. The run wrote no record and the bucket is torn: the kept index is the one served before the run.
    result, text, gh_log, case = run_case('torn', rows, served, served_tsv=tsv)
    check(bool(downloads_of(gh_log)) and 'would undo it' not in text,
          'a run that wrote no record, over a torn bucket, proceeds to the releases')
    # C. The kept index is not the one the archive served before the run: an older genuine index is refused.
    result, text, gh_log, case = run_case(
        'kept-not-served', rows, served, served_tsv=tsv,
        chain=lambda k: f'newest 30 2026-11-26T16:00:00Z {sha(other_index)}\n'
                        f'before 30 2026-11-26T16:00:00Z {sha(other_index)}\n')
    check(result.returncode == 1 and kept_only(gh_log, text, 'the kept index is not the one the archive served before run 50'),
          'a kept index that is not the one served before the run is refused before any download')
    # D. No record before the run at all: nothing ties the kept index to what the archive served.
    result, text, gh_log, case = run_case('no-record', rows, served, served_tsv=tsv,
                                          chain='newest none\nbefore none\n')
    check(result.returncode == 1 and kept_only(gh_log, text, 'no publication record older than run 50: the kept index '
                                                             'cannot be tied to what the archive served'),
          'no publication record before the run is refused before any download')
    # E. A publication newer than the run exists: recovering the run would undo it.
    result, text, gh_log, case = run_case(
        'newer-publication', rows, served, served_tsv=tsv,
        chain=lambda k: f'newest 60 2026-11-27T12:00:00Z {sha(other_index)}\n'
                        f'before 30 2026-11-26T16:00:00Z {k}\n')
    check(result.returncode == 1 and kept_only(gh_log, text, 'run 60 published after run 50; recovering 50 would undo it'),
          'a publication newer than the run is named and refused before any download')
    # F. A newer recovery exists instead: the same refusal, naming it.
    result, text, gh_log, case = run_case(
        'newer-recovery', rows, served, served_tsv=tsv,
        chain=lambda k: f'newest 70 2026-11-27T13:00:00Z {sha(other_index)}\n'
                        f'before 30 2026-11-26T16:00:00Z {k}\n')
    check(result.returncode == 1 and kept_only(gh_log, text, 'run 70 published after run 50; recovering 50 would undo it'),
          'a recovery newer than the run is named and refused before any download')
    # G. The bucket already serves the kept index: there is nothing to recover, and nothing is signed.
    result, text, gh_log, case = run_case('nothing-to-do', rows, served, served_tsv=tsv, bucket_index=None,
                                          tree=stub_tree('tree-nothing-to-do'))
    check(result.returncode == 1 and not_signed(text, 'the archive already serves the index kept by run 50; '
                                                             'there is nothing to recover'),
          'a bucket that serves the kept index is refused as nothing to recover, and nothing is signed')
    # H. Records that cannot be read: the reader's failure is the refusal, before any download.
    result, text, gh_log, case = run_case('reader-fails', rows, served, served_tsv=tsv, reader_fail=True)
    check(result.returncode == 1 and kept_only(gh_log, text, 'cannot list the runs of the publish'),
          'a record that cannot be read refuses the recovery before any download')
    # I. --run is required and must be a run id.
    for name, args_run in (('missing', []), ('not-a-number', ['--run', 'x']),
                           ('not-a-number-with-self', ['--run', 'x', '--self', '99'])):
        result, text, gh_log, case = run_case(
            'run-' + name, rows, served, served_tsv=tsv,
            args=['--previous', 'x', '--products', 'podup', '--base-url', 'https://apt.invalid',
                  '--pubkey', str(ARCHIVE_PUB), '--out', 'o'] + args_run)
        check(result.returncode == 2 and 'usage: republish-previous.sh' in text and not gh_log,
              f'a recovery with --run {name} prints the usage and exits 2')

    # Reading the bucket's InRelease. Only an absent object is torn, and the recovery goes on; any other failure to
    # read it refuses before the signing key is used, with the CLI's first line.
    wrong_signer = clearsign(KEY_B, 'archive-b', b'Origin: Glyndor\nSuite: stable\n')
    result, text, gh_log, case = run_case('bucket-absent', rows, served, served_tsv=tsv, bucket_index='MISSING')
    check(bool(downloads_of(gh_log)) and 'cannot read the index' not in text,
          'a bucket with no InRelease is torn, and the recovery proceeds to the releases')
    result, text, gh_log, case = run_case('bucket-unsigned', rows, served, served_tsv=tsv, bucket_index=wrong_signer)
    check(bool(downloads_of(gh_log)) and 'cannot read the index' not in text,
          'a bucket InRelease that does not verify with the archive key is torn, and the recovery proceeds')
    for name, env_err, status, expect in (
            ('denied', 'An error occurred (AccessDenied) when calling the GetObject operation: Access Denied', '1',
             'An error occurred (AccessDenied) when calling the GetObject operation: Access Denied'),
            ('server-error', 'An error occurred (500) when calling the GetObject operation: Internal Error', '1',
             'An error occurred (500) when calling the GetObject operation: Internal Error'),
            ('timeout', 'Read timeout on endpoint URL: "https://r2.invalid/glyndor-apt/dists/stable/InRelease"', '1',
             'Read timeout on endpoint URL'),
            ('cli-missing', 'aws: command not found', '127', 'aws: command not found'),
            ('first-line', 'An error occurred (AccessDenied)\nsecond line of the same message', '1',
             'An error occurred (AccessDenied)')):
        result, text, gh_log, case = run_case('read-' + name, rows, served, served_tsv=tsv,
                                              env_extra={'FAKE_READ_ERROR': env_err, 'FAKE_READ_STATUS': status},
                                              tree=stub_tree('tree-read-' + name))
        check(result.returncode == 1 and not_signed(text, 'cannot read the index the archive serves: ' + expect)
              and 'second line' not in text and not (case / 'writes').exists(),
              f'a read of the bucket InRelease that fails ({name}) refuses before the key, with the first line')
    result, text, gh_log, case = run_case('listing-fails', rows, served, served_tsv=tsv, tree=stub_tree('tree-listing-fails'),
                                          env_extra={'FAKE_LIST_ERROR': 'An error occurred (AccessDenied) when calling the ListObjectsV2 operation: Access Denied'})
    check(result.returncode == 1 and not_signed(text, 'cannot read the index the archive serves: An error occurred (AccessDenied) when calling the ListObjectsV2 operation')
          and not (case / 'writes').exists(),
          'a listing that fails refuses the same way, before the key')

    # F1. The recovery's own run is handed to the reader, which refuses a publication newer than the run it recovers from.
    result, text, gh_log, case = run_case('self-passed', rows, served, served_tsv=tsv, self_run='77')
    check((case / 'chain-log').read_text().startswith('--chain 50 --self 77 '),
          'the reader is given the run being recovered from, and the recovery\'s own run as --self')
    # The recovery's own run is required, and must be a run id.
    result, text, gh_log, case = run_case(
        'self-missing', rows, served, served_tsv=tsv,
        args=['--previous', 'x', '--products', 'podup',
              '--base-url', 'https://apt.invalid', '--pubkey', str(ARCHIVE_PUB), '--out', 'o', '--run', '50'])
    check(result.returncode == 2 and 'usage: republish-previous.sh' in text and not gh_log,
          'a recovery with no --self prints the usage and exits 2')

    # --publish takes its --run as a run id, as --prepare does.
    bad_run = subprocess.run(['bash', str(reader_tree) + '/scripts/publish/republish-previous.sh', '--publish', str(work / 'x'),
                              '--previous', str(work), '--base-url', 'https://apt.invalid', '--pubkey', str(ARCHIVE_PUB),
                              '--run', 'x'], capture_output=True, text=True)
    check(bad_run.returncode == 2 and 'republish-previous.sh --publish <dir>' in bad_run.stdout + bad_run.stderr,
          'a --publish whose --run is not a run id prints the usage and exits 2')
    # J. The reader names an older record and no newest one: the answer is contradictory and refused.
    result, text, gh_log, case = run_case('no-newest', rows, served, served_tsv=tsv,
                                          chain=lambda k: f'newest none\nbefore 30 2026-11-26T16:00:00Z {k}\n')
    check(result.returncode == 1 and kept_only(gh_log, text, 'answer no newest record, but one before run 50'),
          'a record reader that names a record before the run and no newest one is refused')
    # K. The reader answers nothing: refused, not taken as a first publication.
    result, text, gh_log, case = run_case('empty-answer', rows, served, served_tsv=tsv, chain='')
    check(result.returncode == 1 and kept_only(gh_log, text, 'answer without the newest and the one before run 50'),
          'an empty answer of the record reader is refused before any download')

print(f'{passed[0]} passed, 0 failed')
print(f'DONE republish-previous-binding.test.sh {passed[0]} 0')
PY
