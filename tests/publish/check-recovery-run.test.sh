#!/usr/bin/env bash
# Exercise check-recovery-run.sh against a fake gh on PATH. The fake answers the calls the script makes: the run's
# fields from a file written for the case, and the run's artifacts as JSON that the script's own jq filter is applied
# to, so the expired filter is part of what is tested. No network, token or real run is involved.
set -euo pipefail
cd "$(dirname "$0")/../.."
python3 - <<'PY'
import json
import os
from pathlib import Path
import subprocess
import tempfile

root = Path.cwd()
passed = 0


def check(condition, message):
    global passed
    assert condition, message
    passed += 1
    print('ok   ', message, flush=True)


REPO = 'Glyndor/apt'
PUBLISH = '.github/workflows/publish.yml'
GOOD = '0123456789abcdef0123456789abcdef01234567'

with tempfile.TemporaryDirectory() as temp:
    work = Path(temp)
    (work / 'bin').mkdir()
    fake = work / 'bin/gh'
    fake.write_text(
        '#!/usr/bin/env python3\n'
        'import os, subprocess, sys\n'
        'from pathlib import Path\n'
        'args = sys.argv[1:]\n'
        'joined = " ".join(args)\n'
        'with open(os.environ["GH_LOG"], "a") as log:\n'
        '    log.write(joined + "\\n")\n'
        'def fail(code, text):\n'
        '    print(f"gh: {text} (HTTP {code})", file=sys.stderr)\n'
        '    sys.exit(1)\n'
        'if "/artifacts" in joined:\n'
        '    if os.environ.get("GH_FAIL_ARTIFACTS") == "1":\n'
        '        fail(500, "Server Error")\n'
        '    filt = args[args.index("--jq") + 1]\n'
        '    sys.exit(subprocess.call(["jq", "-r", filt, os.environ["GH_ARTIFACTS"]]))\n'
        'if "/git/ref/heads/main" in joined:\n'
        '    if os.environ.get("GH_MAIN_FAIL") == "1":\n'
        '        fail(500, "Server Error")\n'
        '    print(os.environ["GH_MAIN"])\n'
        '    sys.exit(0)\n'
        'if "/git/ref/tags/main" in joined:\n'
        '    state = os.environ.get("GH_TAG", "missing")\n'
        '    if state == "present":\n'
        '        print(os.environ["GH_MAIN"])\n'
        '        sys.exit(0)\n'
        '    if state == "500":\n'
        '        fail(500, "Server Error")\n'
        '    fail(404, "Not Found")\n'
        'if "/compare/" in joined:\n'
        '    if os.environ.get("GH_COMPARE_FAIL") == "1":\n'
        '        fail(500, "Server Error")\n'
        '    print(os.environ.get("GH_COMPARE", "identical"))\n'
        '    sys.exit(0)\n'
        'if os.environ.get("GH_FAIL") == "1":\n'
        '    fail(500, "Server Error")\n'
        'sys.stdout.write(Path(os.environ["GH_FIXTURE"]).read_text())\n')
    fake.chmod(0o755)

    def run(run_id, path=PUBLISH, branch='main', event='schedule', status='completed',
            conclusion='success', repo=REPO, gh_fail=False, artifacts=('previous-index-1',),
            artifacts_fail=False, expired=(), out=None, head_sha=GOOD, main_sha=GOOD, tag='missing',
            compare='identical', main_fail=False, compare_fail=False):
        (work / 'gh-log').unlink(missing_ok=True)
        fixture = work / f'run-{run_id}.tsv'
        fixture.write_text('\t'.join([path, branch, event, status, conclusion, repo, head_sha]) + '\n')
        listing = work / f'artifacts-{run_id}.json'
        listing.write_text(json.dumps({'artifacts': [
            {'name': name, 'expired': name in expired} for name in artifacts]}))
        out = Path(out or work / f'out-{run_id}')
        env = dict(os.environ, PATH=str(work / 'bin') + ':' + os.environ['PATH'],
                   GH_FIXTURE=str(fixture), GH_ARTIFACTS=str(listing), GH_LOG=str(work / 'gh-log'),
                   GH_FAIL='1' if gh_fail else '0', GH_FAIL_ARTIFACTS='1' if artifacts_fail else '0',
                   GH_MAIN=main_sha, GH_TAG=tag, GH_COMPARE=compare,
                   GH_MAIN_FAIL='1' if main_fail else '0', GH_COMPARE_FAIL='1' if compare_fail else '0',
                   REPO=REPO, GH_TOKEN='fixture', RUNNER_TEMP=str(work))
        result = subprocess.run(['bash', 'scripts/publish/check-recovery-run.sh', str(run_id), str(out)],
                                cwd=root, env=env, capture_output=True, text=True)
        chosen = out.read_text() if out.exists() else ''
        return result, result.stdout + result.stderr, chosen

    result, text, chosen = run(101)
    check(result.returncode == 0 and 'is a finished publication of Glyndor/apt from main' in text,
          'a scheduled publication that succeeded on main is accepted')

    result, text, chosen = run(102, event='workflow_dispatch')
    check(result.returncode == 0, 'a publication started by hand that succeeded on main is accepted')

    result, text, chosen = run(103, path='.github/workflows/recover.yml')
    check(result.returncode != 0 and 'it is .github/workflows/recover.yml, not the publication' in text,
          'a run of another workflow is refused')

    result, text, chosen = run(104, branch='ci/recover-forward')
    check(result.returncode != 0 and 'ran on ci/recover-forward, not main' in text,
          'a run from another branch is refused')

    result, text, chosen = run(105, event='pull_request')
    check(result.returncode != 0 and 'was started by pull_request' in text,
          'a run started by a pull request is refused')

    result, text, chosen = run(106, repo='someone/fork')
    check(result.returncode != 0 and 'belongs to someone/fork, not Glyndor/apt' in text,
          'a run that belongs to another repository is refused')

    result, text, chosen = run(107, status='in_progress', conclusion='-')
    check(result.returncode != 0 and 'is in_progress' in text,
          'a run that has not finished is refused')

    result, text, chosen = run(108, conclusion='failure')
    check(result.returncode == 0 and chosen == 'previous-index-1\n',
          'a publication that failed is accepted: it kept the index the archive served before it')
    result, text, chosen = run(109, conclusion='cancelled')
    check(result.returncode != 0 and 'concluded with cancelled' in text,
          'a publication that was cancelled is refused: it may have stopped halfway through the upload')
    result, text, chosen = run(110, conclusion='timed_out')
    check(result.returncode != 0 and 'concluded with timed_out' in text,
          'a publication that timed out is refused: it may have stopped halfway through the upload')

    result, text, chosen = run(109, gh_fail=True)
    check(result.returncode == 1 and 'cannot read run 109' in text and 'not a finished publication' not in text,
          'an answer of GitHub that cannot be read is the only refusal, not an accepted run')

    result, text, chosen = run('12x')
    check(result.returncode != 0 and '12x is not a run id' in text,
          'a run id that is not a number is refused before GitHub is asked')

    # The index is the lowest attempt that kept one: attempts 1 and 2 give attempt 1, and a retry keeps no second one.
    result, text, chosen = run(110, artifacts=('previous-index-2', 'previous-index-1', 'apt-published-index'))
    check(result.returncode == 0 and chosen == 'previous-index-1\n',
          'a run whose attempts 1 and 2 kept an index reads the index of attempt 1')

    result, text, chosen = run(111, artifacts=('previous-index-2',))
    check(result.returncode == 0 and chosen == 'previous-index-2\n',
          'a run that only kept one from attempt 2 reads the index of attempt 2')

    result, text, chosen = run(112, artifacts=('previous-index-10', 'previous-index-9'))
    check(result.returncode == 0 and chosen == 'previous-index-9\n',
          'attempts are compared as numbers: attempt 9 is read before attempt 10')

    result, text, chosen = run(113, artifacts=('apt-published-index', 'previous-index-1'), expired=('previous-index-1',))
    check(result.returncode != 0 and 'keeps no index of any attempt' in text and chosen == '',
          'an index of an attempt that has expired is not read, and a run with none is refused')

    result, text, chosen = run(114, artifacts=('apt-published-index',))
    check(result.returncode != 0 and 'keeps no index of any attempt' in text and chosen == '',
          'a run with no index of any attempt is refused')

    result, text, chosen = run(115, artifacts=('previous-index-1x', 'previous-index-', 'previous-index-3'))
    check(result.returncode == 0 and chosen == 'previous-index-3\n',
          'a name that is not previous-index-<number> is not an index: previous-index-1x and previous-index- are ignored')

    result, text, chosen = run(116, artifacts=('previous-index-1x', 'previous-index-'))
    check(result.returncode != 0 and 'keeps no index of any attempt' in text,
          'a run whose only names are not previous-index-<number> is refused')

    result, text, chosen = run(117, artifacts=('previous-index-1', 'previous-index-1'))
    check(result.returncode != 0 and 'it keeps two indexes for attempt 1' in text and chosen == '',
          'two indexes for the same attempt are refused')

    result, text, chosen = run(118, artifacts_fail=True)
    check(result.returncode != 0 and 'cannot list the artifacts of run 118' in text and chosen == '',
          'an answer of GitHub about the artifacts that cannot be read is refused')

    # The run's commit must be in main's history, not only its branch named main: a tag named main reads the same.
    def calls(run_id):
        log = (work / 'gh-log').read_text() if (work / 'gh-log').exists() else ''
        return [line for line in log.splitlines() if 'gh-log' not in line]

    def last_calls(before):
        log = (work / 'gh-log').read_text().splitlines() if (work / 'gh-log').exists() else []
        return log[before:]

    for label, status in (('ahead', 'ahead'), ('identical', 'identical')):
        (work / 'gh-log').unlink(missing_ok=True)
        result, text, chosen = run(130 + len(label), compare=status)
        check(result.returncode == 0 and chosen == 'previous-index-1\n',
              f'a run whose commit is in main\'s history (compare {label}) is accepted')

    for label, status in (('behind', 'behind'), ('diverged', 'diverged')):
        result, text, chosen = run(140 + len(label), compare=status)
        check(result.returncode != 0 and 'ran on commit' in text and 'which is not in the history of main' in text
              and chosen == '', f'a run whose commit is not in main\'s history (compare {label}) is refused')

    result, text, chosen = run(150, compare_fail=True)
    check(result.returncode == 1 and chosen == '' and 'cannot compare run 150' in text
          and 'is not in the history of main' not in text,
          'a compare call that fails is fatal, and nothing is written to the output file')

    result, text, chosen = run(151, main_fail=True)
    check(result.returncode == 1 and 'cannot read the commit of main' in text and chosen == ''
          and 'is not a commit id' not in text,
          'a call for the commit of main that fails is fatal, and it is the only refusal printed')

    result, text, chosen = run(152, main_sha='not-a-commit')
    check(result.returncode == 1 and 'the commit of main in Glyndor/apt is not a commit id' in text,
          'a commit of main that is not 40 hex characters is fatal')

    result, text, chosen = run(153, tag='present')
    check(result.returncode == 1 and 'a tag named main exists in Glyndor/apt' in text
          and 'delete the tag and start again' in text and chosen == '',
          'a tag named main that exists is refused')
    check(not any('/artifacts' in line for line in calls(153)),
          'and the artifacts of a run on a tag named main are not listed')

    result, text, chosen = run(154, tag='500')
    check(result.returncode == 1 and 'cannot tell whether a tag named main exists' in text,
          'a tag call that fails with HTTP 500 is fatal')

    result, text, chosen = run(155, tag='missing')
    check(result.returncode == 0 and chosen == 'previous-index-1\n',
          'a tag call that answers 404 means there is no tag named main, and the run goes on')

    for label, sha in (('empty', ''), ('39 characters', GOOD[:39]), ('uppercase', GOOD[:39] + 'A')):
        result, text, chosen = run(160 + len(label), head_sha=sha)
        check(result.returncode == 1 and 'run %d has no usable commit' % (160 + len(label)) in text and chosen == '',
              f'a run whose commit is {label} is refused')

    result, text, chosen = run(170, branch='ci/recover-forward', head_sha='nothex')
    check(result.returncode != 0 and 'ran on ci/recover-forward, not main' in text
          and not any(('git/ref' in line or 'compare' in line) for line in calls(170)),
          'a run on another branch is refused by its own message, with none of the three new calls')

    # Without the run id, the out-file or the repository the script refuses with its usage, at once.
    env = dict(os.environ, PATH=str(work / 'bin') + ':' + os.environ['PATH'], GH_LOG=str(work / 'gh-log'),
               GH_FIXTURE=str(work / 'run-101.tsv'), REPO=REPO, GH_TOKEN='fixture')
    result = subprocess.run(['bash', 'scripts/publish/check-recovery-run.sh'], cwd=root, env=env,
                            capture_output=True, text=True)
    check(result.returncode == 2 and 'usage: check-recovery-run.sh <run-id> <out-file>' in result.stdout + result.stderr,
          'without a run id and an out-file the script refuses with its usage and exits 2')
    env.pop('REPO')
    result = subprocess.run(['bash', 'scripts/publish/check-recovery-run.sh', '101', str(work / 'out-x')], cwd=root,
                            env=env, capture_output=True, text=True)
    check(result.returncode == 2 and 'REPO is not set' in result.stdout + result.stderr,
          'without the repository the script refuses before it asks GitHub, and exits 2')

    # The attempt number is the number itself: no leading zero, at most four digits. A name with a leading zero is
    # not one the publication writes, so it is refused loudly; a name of another shape is ignored like any foreign name.
    result, text, chosen = run(119, artifacts=('previous-index-01',))
    check(result.returncode != 0 and 'an index named previous-index-01, which the publication does not write' in text
          and chosen == '', 'an index named with a leading zero is refused, even alone')

    result, text, chosen = run(120, artifacts=('previous-index-1', 'previous-index-01'))
    check(result.returncode != 0 and 'previous-index-01, which the publication does not write' in text and chosen == '',
          'a leading-zero name beside attempt 1 is refused: the pair is never read as two copies of attempt 1')

    result, text, chosen = run(121, artifacts=('previous-index-00',))
    check(result.returncode != 0 and 'previous-index-00, which the publication does not write' in text,
          'an index named with zero is refused')

    result, text, chosen = run(122, artifacts=('previous-index--1',))
    check(result.returncode != 0 and 'keeps no index of any attempt' in text and chosen == '',
          'a name with a dash where the number is, is not an index: ignored, and a run with none is refused')

    result, text, chosen = run(123, artifacts=('previous-index-99999999999999999999',))
    check(result.returncode != 0 and 'keeps no index of any attempt' in text and chosen == '',
          'a number of more than four digits is not an index: ignored, and a run with none is refused')

    result, text, chosen = run(124, artifacts=('previous-index-2', 'previous-index-10'))
    check(result.returncode == 0 and chosen == 'previous-index-2\n',
          'attempts 2 and 10 read the index of attempt 2, compared as numbers')

print(f'{passed} passed, 0 failed')
print(f'DONE check-recovery-run.test.sh {passed} 0')
PY
