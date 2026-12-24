#!/usr/bin/env bash
# The placeholder of recover.yml, which stands in for the recovery until the change that brings the recovery joins
# its job. The lint that refuses switchable jobs reads a pull request's conditions from the base commit, so the
# placeholder carries none: its job has no condition, waits for nothing and can fail nothing; it names no secret and no
# environment, reads the repository only, and is bounded. The rules of the real job are a different suite, which the
# change that brings the recovery adds, and this suite goes with the placeholder.
#
# Each rule is shown to refuse a planted variant of the placeholder, with the message it names, before the placeholder
# is judged. Requires: bash, python3 with PyYAML.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../.." && pwd)"
python3 -I - "$HERE" <<'PY'
import os
import re
import sys

import yaml

root = sys.argv[1]
WORKFLOW = os.path.join(root, ".github/workflows/recover.yml")
# A reference to a secret in the job, under any of the forms the workflows write.
SECRET = re.compile(r"secrets\s*[.\[]")
# What a step's `run:` may not carry: an expression, which reads a value the placeholder does not need, or a line that
# stops the run with an error.
RUN_REFUSED = re.compile(r"\$\{\{|\bexit\b|::error::")
# Keys that let a job be skipped, wait for another job, or fail without failing the run.
JOB_REFUSED = ("if", "needs", "continue-on-error")
# An output named record, which the recovery's real publish step writes and the placeholder must not.
RECORD_WRITTEN = re.compile(r"\brecord=")
STEP_REFUSED = ("if", "continue-on-error")
passed = failed = 0


def problems(text):
    spec = yaml.safe_load(text) or {}
    job = (spec.get("jobs") or {}).get("recover")
    if not isinstance(job, dict):
        return ["there is no job recover"]
    found = []
    if SECRET.search(yaml.dump(job)):
        found.append("recover names a secret")
    if "environment" in job:
        found.append("recover has an environment")
    # The step publish is the producer the recovery's conditions read, so the base must hold it; it writes no record.
    if not any(isinstance(s, dict) and s.get("id") == "publish" for s in job.get("steps") or []):
        found.append("there is no step publish in recover")
    if job.get("permissions") != {"contents": "read"}:
        found.append("the permissions of recover are not exactly contents: read")
    if "timeout-minutes" not in job:
        found.append("recover has no timeout-minutes")
    for key in JOB_REFUSED:
        if key in job:
            found.append(f"recover has {key}, so it can be skipped, wait for a job or fail without failing the run")
    for step in job.get("steps") or []:
        if not isinstance(step, dict):
            continue
        if "uses" in step:
            found.append("recover runs an action, which the placeholder does not need")
        for key in STEP_REFUSED:
            if key in step:
                found.append(f"a step of recover has {key}, so it can be skipped or fail without failing the run")
        if RECORD_WRITTEN.search(str(step.get("run", ""))):
            found.append("the placeholder writes an output named record")
        if RUN_REFUSED.search(str(step.get("run", ""))):
            found.append("recover has an expression in a run, or stops with an error")
    return found


def check(label, expected, actual):
    global passed, failed
    if expected == actual:
        passed += 1
        print(f"ok    {label}")
    else:
        failed += 1
        print(f"FAIL  {label}: expected {expected!r}, got {actual!r}")


real = open(WORKFLOW).read() if os.path.exists(WORKFLOW) else ""


def planted(old, new):
    if real.count(old) != 1:
        return [f"the placeholder no longer holds {old!r} once, so the planted case cannot be made"]
    return problems(real.replace(old, new, 1))


check("the placeholder of recover.yml names no rule it breaks", [], problems(real))

check("a job renamed away from recover is refused", ["there is no job recover"],
      planted("  recover:\n    name: recover\n", "  recovery:\n    name: recover\n"))
check("a step that names a secret is refused", ["recover names a secret"],
      planted("        run: echo \"::notice::",
              "        env:\n          K: ${{ secrets.GLYNDOR_APT_GPG_PRIVATE_KEY }}\n        run: echo \"::notice::"))
check("a job with an environment is refused", ["recover has an environment"],
      planted("    runs-on: ubuntu-26.04\n    # Bound",
              "    runs-on: ubuntu-26.04\n    environment: publish\n    # Bound"))
check("a job that may write is refused", ["the permissions of recover are not exactly contents: read"],
      planted("      contents: read\n    steps:", "      contents: write\n    steps:"))
check("a job with no timeout is refused", ["recover has no timeout-minutes"],
      planted("    timeout-minutes: 5\n", ""))
check("a job with a condition is refused",
      ["recover has if, so it can be skipped, wait for a job or fail without failing the run"],
      planted("    # Bound", "    if: always()\n    # Bound"))
check("a job that waits for another job is refused",
      ["recover has needs, so it can be skipped, wait for a job or fail without failing the run"],
      planted("    # Bound", "    needs: scope\n    # Bound"))
check("a job that may fail is refused",
      ["recover has continue-on-error, so it can be skipped, wait for a job or fail without failing the run"],
      planted("    # Bound", "    continue-on-error: true\n    # Bound"))
check("a step with a condition is refused",
      ["a step of recover has if, so it can be skipped or fail without failing the run"],
      planted("        run: echo \"::notice::", "        if: always()\n        run: echo \"::notice::"))
check("a step that may fail is refused",
      ["a step of recover has continue-on-error, so it can be skipped or fail without failing the run"],
      planted("        run: echo \"::notice::", "        continue-on-error: true\n        run: echo \"::notice::"))
check("a step with an expression in its run is refused", ["recover has an expression in a run, or stops with an error"],
      planted("this run did nothing\"", "this run did nothing ${{ github.sha }}\""))
check("a step that stops with an error is refused", ["recover has an expression in a run, or stops with an error"],
      planted("::notice::the recovery", "::error::the recovery"))
check("a step that runs an action is refused", ["recover runs an action, which the placeholder does not need"],
      planted("    steps:\n      - name: Placeholder",
              "    steps:\n      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1\n"
              "      - name: Placeholder"))

check("a publish step that writes record=written is refused", ["the placeholder writes an output named record"],
      planted("        run: echo \"::notice::the recovery of a publication joins this job in the next change; this run did nothing\"",
              "        run: echo \"record=written\" >> \"$GITHUB_OUTPUT\""))
check("a publish step without its id is refused", ["there is no step publish in recover"],
      planted("        id: publish\n", ""))

print(f"\n{passed} passed, {failed} failed")
print(f"DONE recovery-placeholder.test.sh {passed} {failed}")
sys.exit(1 if failed else 0)
PY
