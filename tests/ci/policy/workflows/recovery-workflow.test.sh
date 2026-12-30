#!/usr/bin/env bash
#
# The shape of recover.yml, the workflow that publishes a previous package set again: it is started by hand only,
# from main, in the environment `publish`; it holds the archive key and the bucket and purge credentials in one step
# and in no other; its permissions are the least it needs; every action is pinned by a full commit SHA; and the
# record it leaves is the one publish.yml's next run reads.
#
# The workflow is read as YAML, and each rule is also shown to fail on a planted copy that breaks it.
set -u

cd "$(dirname "$0")/../../../.." || exit 1
pass=0; fail=0

check() { # <description> <expected> <actual>
	if [ "$2" = "$3" ]; then
		echo "ok    $1"; pass=$((pass + 1))
	else
		echo "FAIL  $1"; echo "        expected: $2"; echo "        actual:   $3"
		fail=$((fail + 1))
	fi
}

WF=".github/workflows/recover.yml"
PUB=".github/workflows/publish.yml"

# offences <workflow> -> one line per rule the workflow breaks; empty when it holds them all.
offences() {
	python3 -I - "$1" "${2:-$PUB}" <<'PY'
import re
import sys

import yaml

text = open(sys.argv[1]).read()
publish = open(sys.argv[2]).read()
wf = yaml.safe_load(text)
pub = yaml.safe_load(publish)
out = []

# Triggers: started by hand, from main, and by nothing else.
on = wf.get(True, wf.get('on'))
if set(on) != {'workflow_dispatch'}:
    out.append('the workflow is started by something other than a run by hand: ' + ','.join(sorted(on)))
run_id = on.get('workflow_dispatch', {}).get('inputs', {}).get('run_id', {})
if run_id.get('required') is not True or run_id.get('type') != 'string':
    out.append('the run to recover from is not a required string input')

if wf.get('permissions') != {}:
    out.append('the workflow does not start with no permissions at all')
if wf.get('concurrency') != {'group': 'publish-apt', 'cancel-in-progress': False} \
        or pub.get('concurrency') != wf.get('concurrency'):
    out.append('the concurrency group is not the publication\'s, or it may cancel a run in flight')

jobs = wf.get('jobs', {})
if list(jobs) != ['recover']:
    out.append('the workflow has jobs other than recover: ' + ','.join(jobs))
job = jobs.get('recover', {})
if job.get('environment') != 'publish':
    out.append('the job is not in the environment publish')
if job.get('permissions') != {'contents': 'read', 'actions': 'read'}:
    out.append('the job does not declare exactly contents: read and actions: read')
if 'timeout-minutes' not in job:
    out.append('the job declares no timeout')

steps = job.get('steps', [])
names = [s.get('name', s.get('uses', '?')) for s in steps]
guard = steps[0].get('run', '') if steps else ''
if '[ "$REF" = refs/heads/main ] ||' not in guard or 'REF' not in steps[0].get('env', {}):
    out.append('the first step does not refuse any ref but refs/heads/main')

# Every action is pinned by a full commit SHA.
for s in steps:
    uses = s.get('uses')
    if uses and not re.search(r'@[0-9a-f]{40}$', uses.split(' #')[0]):
        out.append(f'{uses} is not pinned by a full commit SHA')

# The signing key and the bucket and purge credentials: named exactly, and in one step only.
secrets = sorted(set(re.findall(r'secrets\.([A-Z0-9_]+)', text)))
expected = sorted(['GLYNDOR_APT_GPG_PRIVATE_KEY', 'GLYNDOR_APT_R2_ACCESS_KEY_ID', 'GLYNDOR_APT_R2_SECRET_ACCESS_KEY',
                   'GLYNDOR_APT_R2_ENDPOINT', 'GLYNDOR_CF_PURGE_TOKEN', 'GLYNDOR_CF_ZONE_ID'])
if secrets != expected:
    out.append('the secrets the workflow names are not exactly the six of the publication: ' + ','.join(secrets))
holders = [s.get('name', '') for s in steps
           if any('secrets.GLYNDOR_APT_GPG_PRIVATE_KEY' in str(v) for v in s.get('env', {}).values())]
if holders != ['Publish the previous package set again, and write the record']:
    out.append('the archive key is not held by exactly the republish step: ' + ','.join(holders))
key_expr = '${{ secrets.GLYNDOR_APT_GPG_PRIVATE_KEY }}'
pub_key = [s for s in pub['jobs']['publish']['steps'] if 'GLYNDOR_APT_GPG_PRIVATE_KEY' in str(s.get('env', {}))]
if not pub_key or pub_key[0]['env'].get('GLYNDOR_APT_GPG_PRIVATE_KEY') != key_expr \
        or steps[names.index('Publish the previous package set again, and write the record')]['env'] \
        .get('GLYNDOR_APT_GPG_PRIVATE_KEY') != pub_key[0]['env']['GLYNDOR_APT_GPG_PRIVATE_KEY']:
    out.append('the archive key is not referenced exactly as publish.yml references it')

# The run to recover from is checked before anything is downloaded, and its artifact is the only one downloaded.
if names.index('Check the run to recover from') > names.index('Download the index the run kept'):
    out.append('the run is not checked before its artifact is downloaded')
checked = [s for s in steps if s.get('name') == 'Check the run to recover from'][0]
if checked['env'].get('RUN_ID') != '${{ inputs.run_id }}' \
        or './scripts/publish/check-recovery-run.sh "$RUN_ID" "$RUNNER_TEMP/previous-artifact"' not in checked.get('run', ''):
    out.append('the check does not get the run the operator named, or does not choose the artifact')
if checked.get('id') != 'check' or 'name=%s' not in checked.get('run', ''):
    out.append('the check does not hand the chosen artifact name to the download')
dl = [s for s in steps if str(s.get('uses', '')).startswith('actions/download-artifact@')]
if len(dl) != 1 or dl[0]['with'].get('name') != '${{ steps.check.outputs.name }}' \
        or dl[0]['with'].get('run-id') != '${{ inputs.run_id }}':
    out.append('the download is not the artifact the check chose, of the run the operator named')

# The record: the name the next publication reads, kept 90 days, overwritten within this run only.
ups = [s for s in steps if str(s.get('uses', '')).startswith('actions/upload-artifact@')]
rec = [s for s in ups if s.get('with', {}).get('name') == 'apt-published-index']
if len(ups) != 1 or len(rec) != 1 or rec[0]['with'].get('retention-days') != 90 \
        or rec[0]['with'].get('overwrite') is not True:
    out.append('the record is not kept as the publication keeps it (apt-published-index, 90 days, overwrite)')
# The record is kept whatever the run's outcome, cancellation included, and only when the publish step says it wrote it
# after the bucket was replaced: a stale file or a refusal before the replacement must never be uploaded.
pub_step = [s for s in steps if s.get('id') == 'publish']
if rec and (not pub_step or "steps.publish.outputs.record == 'written'" not in str(rec[0].get('if', ''))
            or 'always()' not in str(rec[0].get('if', '')) or 'success()' in str(rec[0].get('if', ''))
            or rec[0]['with'].get('if-no-files-found') != 'error'):
    out.append('the record is not kept only when the publish step wrote it: its upload is not gated on that output, or it is not run after any outcome')
# The purge, the installers and the read-back come after the record is uploaded. The publish step stops at the record; the
# upload comes straight after it, with no step between; and the verify step runs once the publish step wrote the record, runs
# the verify mode of republish-previous.sh, and fails the job. The purge credential is held by the verify step alone.
PUBLISH = 'Publish the previous package set again, and write the record'
UPLOAD = 'Keep the record for the next publication'
VERIFY = 'Purge the cache and read the archive back'
ORDER = ('the record is not uploaded straight after the publish step, before the purge and the read-back: a step runs between '
         'the replacement and the upload, or the verify step comes first')
if VERIFY not in names:
    out.append('the purge and the read-back are not in a verify step after the record upload')
elif PUBLISH not in names or UPLOAD not in names:
    out.append(ORDER)
else:
    p_i, u_i, v_i = names.index(PUBLISH), names.index(UPLOAD), names.index(VERIFY)
    pub_s, up_s, ver_s = steps[p_i], steps[u_i], steps[v_i]
    if u_i != p_i + 1 or v_i != u_i + 1:
        out.append(ORDER)
    if '--stop-after record' not in pub_s.get('run', ''):
        out.append('the publish step does not stop after the record: --stop-after record is missing')
    if '--verify' not in ver_s.get('run', '') or 'set -euo pipefail' not in ver_s.get('run', '') \
            or 'continue-on-error' in ver_s:
        out.append('the verify step does not run the verify mode of republish-previous.sh, or can continue on error')
    if ver_s.get('if') is None or ver_s.get('if') != up_s.get('if'):
        out.append('the verify step does not run only once the publish step wrote the record')
    if 'GLYNDOR_CF_PURGE_TOKEN' in str(pub_s.get('env', {})) or 'secrets.GLYNDOR_CF_PURGE_TOKEN' not in str(ver_s.get('env', {})):
        out.append('the purge credential is not held by the verify step alone')

# The previous index the run reads is kept by publish.yml for 14 days, and is not overwritten.
kept = [s for s in pub['jobs']['publish']['steps'] if s.get('name') == 'Keep the index this publication is about to replace']
prev = [s for s in pub['jobs']['publish']['steps'] if str(s.get('with', {}).get('name', '')).startswith('previous-index-')]
if not prev or prev[0]['with'].get('name') != 'previous-index-${{ github.run_attempt }}' \
        or prev[0]['with'].get('retention-days') != 14 or 'overwrite' in prev[0]['with'] or not kept:
    out.append('publish.yml does not keep previous-index-<attempt> for 14 days without overwrite')

# The install step is the publication's, byte for byte: the same tools, the same checks.
inst = [s for s in steps if s.get('name') == 'Install reprepro and the signature verifier']
pub_inst = [s for s in pub['jobs']['publish']['steps'] if s.get('name') == 'Install reprepro and the signature verifier']
if not inst or not pub_inst or inst[0].get('run') != pub_inst[0].get('run'):
    out.append('the install step is not the one publish.yml runs')

# The recovery makes no request of its own: it calls the scripts that do.
if re.search(r'\bcurl\b', text):
    out.append('the workflow makes a curl request of its own')

# The roster and the URL are the publication's: a recovery that repeats them must repeat them exactly.
for key in ('ARCHIVE_URL', 'PRODUCTS', 'EXTRA_PACKAGES'):
    if wf.get('env', {}).get(key) != pub.get('env', {}).get(key):
        out.append(f'{key} of recover.yml differs from publish.yml: the recovery would publish another roster')

# The release assets are downloaded, proved and parsed by the step that holds no archive key: --prepare. The step that
# holds the key runs --publish, which reads only what --prepare left, and it runs after the preparation.
PREPARE = 'Download and prove the previous package set'
PUBLISH = 'Publish the previous package set again, and write the record'
prepare = [s for s in steps if s.get('name') == PREPARE]
if len(prepare) != 1 or 'republish-previous.sh --prepare' not in prepare[0].get('run', ''):
    out.append('no step runs the prepare mode of republish-previous.sh, which proves the packages without the archive key')
elif names.index(PREPARE) > names.index(PUBLISH):
    out.append('the preparation runs after the publication that holds the archive key')
# The bucket is written by the publish step only. The step that downloads and parses packages holds no bucket credential:
# the same holders check that keeps the archive key in one step, applied to each credential the bucket needs.
for secret in ('GLYNDOR_APT_R2_ACCESS_KEY_ID', 'GLYNDOR_APT_R2_SECRET_ACCESS_KEY', 'GLYNDOR_APT_R2_ENDPOINT'):
    held = [s.get('name', '') for s in steps if any(f'secrets.{secret}' in str(v) for v in s.get('env', {}).values())]
    if held != [PUBLISH]:
        out.append(f'the bucket credential {secret} is held by {",".join(held)}; only the publish step may hold it')
if 'PATH="$mldsa_venv/bin:$PATH"' not in (prepare[0].get('run', '') if prepare else ''):
    out.append('the preparation does not put the ML-DSA-65 venv on PATH, so a release with a second signature cannot be verified')
republish = [s for s in steps if s.get('name') == PUBLISH][0]
if 'republish-previous.sh --publish' not in republish.get('run', '') or '--prepare' in republish.get('run', ''):
    out.append('the step that holds the archive key does not run the publish mode of republish-previous.sh')
# The publish mode takes its package set from the signed kept index, which is the artifact of the run to recover from,
# and it holds no GitHub token.
if '--previous "$RUNNER_TEMP/previous"' not in republish.get('run', ''):
    out.append('the step that holds the archive key is not given the kept index it derives the package set from')
if 'GH_TOKEN' in republish.get('env', {}):
    out.append('the step that holds the archive key is given a GitHub token')

print('\n'.join(out))
PY
}

check "recover.yml holds every rule" "" "$(offences "$WF")"

# planted evaluates only the edit expressions written below, as publish-workflow-index-baseline.test.sh does:
# they are literals of this file, never input from outside it.
planted() { # <name> <python expression over the text s>
	python3 -I -c 'import sys
s = open(sys.argv[1]).read(); n = eval(sys.argv[3]); assert n != s, "the edit changed nothing"; open(sys.argv[2], "w").write(n)' \
		"$WF" "$WORK/$1.yml" "$2" || { echo "the edit of $1 did not apply"; return; }
	offences "$WORK/$1.yml"
}
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
check "a schedule starts the recovery" "the workflow is started by something other than a run by hand: schedule,workflow_dispatch" \
	"$(planted sched 's.replace("on:\n  workflow_dispatch:", "on:\n  schedule:\n    - cron: \"0 6 * * *\"\n  workflow_dispatch:", 1)')"
# shellcheck disable=SC2016 # the planted edits are python source that keeps the workflow's own $ text
check "a run from another branch can publish" "the first step does not refuse any ref but refs/heads/main" \
	"$(planted branch 's.replace("[ \"$REF\" = refs/heads/main ] ||", "true ||", 1)')"
# shellcheck disable=SC2016 # the planted edits are python source that keeps the workflow's own $ text
check "the archive key is held by a second step" "the archive key is not held by exactly the republish step: Check the run to recover from,Publish the previous package set again, and write the record" \
	"$(planted keyleak 's.replace("      - name: Check the run to recover from\n        id: check\n        env:\n", "      - name: Check the run to recover from\n        id: check\n        env:\n          K: ${{ secrets.GLYNDOR_APT_GPG_PRIVATE_KEY }}\n", 1)')"
check "the record is kept for a week" "the record is not kept as the publication keeps it (apt-published-index, 90 days, overwrite)" \
	"$(planted week 's.replace("          retention-days: 90\n          overwrite: true", "          retention-days: 7\n          overwrite: true", 1)')"
# shellcheck disable=SC2016 # the planted edit is python source that keeps the workflow's own $ text
python3 -I -c 'import sys
s = open(sys.argv[1]).read(); n = s.replace("name: previous-index-${{ github.run_attempt }}", "name: previous-index", 1)
assert n != s, "the edit changed nothing"; open(sys.argv[2], "w").write(n)' "$PUB" "$WORK/attempt-publish.yml" || echo "the edit of attempt did not apply"
check "the index is kept under a name that is not the attempt's" "publish.yml does not keep previous-index-<attempt> for 14 days without overwrite" \
	"$(offences "$WF" "$WORK/attempt-publish.yml")"
check "an action is pinned by a tag" "actions/checkout@v7 is not pinned by a full commit SHA" \
	"$(planted tag 's.replace("actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1", "actions/checkout@v7", 1)')"
check "the job may write more than it reads" "the job does not declare exactly contents: read and actions: read" \
	"$(planted perms 's.replace("      actions: read # the run to recover from and its artifact", "      actions: write", 1)')"
# The job that runs the commit checks and the recovery reads refs and compares commits: contents: read, and no write.
check "the job grants contents: read for the commit checks, and no write permission" "the job does not declare exactly contents: read and actions: read" \
	"$(planted contents 's.replace("      contents: read\n      actions: read", "      contents: write\n      actions: read", 1)')"
check "a curl of its own" "the workflow makes a curl request of its own" \
	"$(planted curl 's.replace("          set -euo pipefail\n          # The ML-DSA-65", "          set -euo pipefail\n          curl -fsS https://apt.glyndor.net/ > /dev/null\n          # The ML-DSA-65", 1)')"

check "a roster of the recovery that drops a product is refused" "PRODUCTS of recover.yml differs from publish.yml: the recovery would publish another roster" \
	"$(planted roster 's.replace("  PRODUCTS: \"podup epistle podman\"", "  PRODUCTS: \"podup epistle\"", 1)')"
# shellcheck disable=SC2016 # the planted edit is python source that keeps the workflow's own $ text
check "a preparation without the ML-DSA-65 venv on PATH is refused" "the preparation does not put the ML-DSA-65 venv on PATH, so a release with a second signature cannot be verified" \
	"$(planted mldsa 's.replace("            PATH=\"$mldsa_venv/bin:$PATH\"\n", "", 1)')"
# shellcheck disable=SC2016 # the planted edit is python source that keeps the workflow's own $ text
check "the archive key in the preparation is refused" "the archive key is not held by exactly the republish step: Download and prove the previous package set,Publish the previous package set again, and write the record" \
	"$(planted prepkey 's.replace("      - name: Download and prove the previous package set\n        env:\n", "      - name: Download and prove the previous package set\n        env:\n          K: ${{ secrets.GLYNDOR_APT_GPG_PRIVATE_KEY }}\n", 1)')"
# shellcheck disable=SC2016 # the planted edits are python source that keeps the workflow's own $ text
check "a publication that takes the package set from the state, not the kept index, is refused" "the step that holds the archive key is not given the kept index it derives the package set from" \
	"$(planted nopreviousarg 's.replace("            --previous \"$RUNNER_TEMP/previous\" --run \"$RUN_ID\" --base-url", "            --run \"$RUN_ID\" --base-url", 1)')"
# shellcheck disable=SC2016 # the planted edits are python source that keeps the workflow's own $ text
check "a publication that is given a GitHub token is refused" "the step that holds the archive key is given a GitHub token" \
	"$(planted pubtoken 's.replace("      - name: Publish the previous package set again, and write the record\n        id: publish\n        env:\n", "      - name: Publish the previous package set again, and write the record\n        id: publish\n        env:\n          GH_TOKEN: ${{ github.token }}\n", 1)')"
# shellcheck disable=SC2016 # the planted edit is python source that keeps the workflow's own $ text
check "a preparation that holds a bucket credential is refused" "the bucket credential GLYNDOR_APT_R2_ACCESS_KEY_ID is held by Download and prove the previous package set,Publish the previous package set again, and write the record; only the publish step may hold it" \
	"$(planted prepbucket 's.replace("      - name: Download and prove the previous package set\n        env:\n", "      - name: Download and prove the previous package set\n        env:\n          B: ${{ secrets.GLYNDOR_APT_R2_ACCESS_KEY_ID }}\n", 1)')"
check "the key step that runs the preparation is refused" "the step that holds the archive key does not run the publish mode of republish-previous.sh" \
	"$(planted pubmode 's.replace("./scripts/publish/republish-previous.sh --publish", "./scripts/publish/republish-previous.sh --prepare", 1)')"
check "the recovery's URL that differs from the publication's is refused" "ARCHIVE_URL of recover.yml differs from publish.yml: the recovery would publish another roster" \
	"$(planted url 's.replace("ARCHIVE_URL: \"https://apt.glyndor.net\"", "ARCHIVE_URL: \"https://apt.example.invalid\"", 1)')"

# The rules of the purge and the read-back after the upload, each shown to fail on a planted copy that breaks it.
check "a step between the replacement and the record upload is refused" "the record is not uploaded straight after the publish step, before the purge and the read-back: a step runs between the replacement and the upload, or the verify step comes first" \
	"$(planted between 's.replace("      # The record the publication leaves", "      - name: Between\n        run: echo x\n\n      # The record the publication leaves", 1)')"
check "a publish step that does not stop after the record is refused" "the publish step does not stop after the record: --stop-after record is missing" \
	"$(planted nostop 's.replace(" --stop-after record", "", 1)')"
# shellcheck disable=SC2016 # the planted edit is python source that keeps the workflow's own $ text
check "a verify step that does not run the verify mode is refused" "the verify step does not run the verify mode of republish-previous.sh, or can continue on error" \
	"$(planted noverify 's.replace("--verify \"$RUNNER_TEMP/republish-state\"", "--prepare \"$RUNNER_TEMP/republish-state\"", 1)')"
# shellcheck disable=SC2016 # the planted edit is python source that keeps the workflow's own $ text
check "a purge credential held by the publish step is refused" "the purge credential is not held by the verify step alone" \
	"$(planted cfpub 's.replace("        id: publish\n        env:\n", "        id: publish\n        env:\n          CF_TOKEN: ${{ secrets.GLYNDOR_CF_PURGE_TOKEN }}\n", 1)')"
# shellcheck disable=SC2016 # the planted edit is python source that keeps the workflow's own $ text
check "a record uploaded without the publish step's answer is refused" "the record is not kept only when the publish step wrote it: its upload is not gated on that output, or it is not run after any outcome" \
	"$(planted recordgate 's.replace("steps.publish.outputs.record == ", "steps.publish.outputs.other == ")')"
echo "$pass passed, $fail failed"
printf 'DONE %s %d %d\n' "${BASH_SOURCE[0]##*/}" "$pass" "$fail"
[ "$fail" -eq 0 ]
