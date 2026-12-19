#!/usr/bin/env bash
set -euo pipefail

# SPECTRA Test: nothing counts as done without evidence
# Agent files installed, Verify commands run, clear verdicts required, plan and
# final reviews obeyed. Runs the real spectra-loop.sh against a stub claude.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export SPECTRA_HOME
SPECTRA_HOME="$(dirname "${SCRIPT_DIR}")"

PASS=0
FAIL=0
SKIP=0
pass() { echo "  PASS  $1"; PASS=$((PASS + 1)); }
fail() { echo "  FAIL  $1"; FAIL=$((FAIL + 1)); }
check() { local name="$1"; shift; if "$@" >/dev/null 2>&1; then pass "$name"; else fail "$name"; fi; }
refute() { local name="$1"; shift; if "$@" >/dev/null 2>&1; then fail "$name"; else pass "$name"; fi; }

tmp_root=$(cd "$(mktemp -d)" && pwd -P)
trap 'rm -rf "${tmp_root}"' EXIT

# The loop records lessons under SPECTRA_HOME; keep the test's out of the repo.
REAL_HOME="$SPECTRA_HOME"
SPECTRA_HOME="${tmp_root}/home"
mkdir -p "${SPECTRA_HOME}/lessons"
for entry in "${REAL_HOME}"/*; do
    [[ "$(basename "$entry")" == lessons ]] || cp -R "$entry" "${SPECTRA_HOME}/"
done
cp "${REAL_HOME}/lessons/schema-version" "${SPECTRA_HOME}/lessons/"

export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com
export CLAUDE_CONFIG_DIR="${tmp_root}/claude"
"${SPECTRA_HOME}/bin/spectra-install-agents.sh" > /dev/null

# Stub claude: logs each agent call; what it says comes from the environment.
mkdir -p "${tmp_root}/bin"
cat > "${tmp_root}/bin/claude" <<'STUB'
#!/usr/bin/env bash
args="$*"
if [[ " $args " == *" auth status "* ]]; then
    echo '{"loggedIn":true,"authMethod":"claude.ai","subscriptionType":"max"}'; exit 0
fi
case "$args" in
    *spectra-builder*)
        echo build >> "$CALLS"
        cp .spectra/logs/task-001-verify.md "$CALLS.seen" 2>/dev/null
        echo "$(wc -l < "$CALLS")" > file.txt ;;
    *spectra-verifier*) echo verify >> "$CALLS"; echo "$VERIFIER_SAYS"; exit "${VERIFIER_RC:-0}" ;;
    *spectra-reviewer*"Perform a final PR review"*) echo final >> "$CALLS"; echo "$FINAL_SAYS" ;;
    *spectra-reviewer*) echo plan-review >> "$CALLS"; echo "$PLAN_REVIEW_SAYS" ;;
    *spectra-planner*) echo plan >> "$CALLS"; exit 1 ;;
    *) echo 'test_failure' ;;
esac
STUB
chmod +x "${tmp_root}/bin/claude"
export PATH="${tmp_root}/bin:${PATH}"

new_project() { # name, verify command
    P="${tmp_root}/$1"
    mkdir -p "${P}/.spectra/logs" "${P}/.spectra/signals"
    echo "level: 1" > "${P}/.spectra/project.yaml"
    cat > "${P}/.spectra/plan.md" <<PLAN
# SPECTRA Execution Plan

## Project: t
## Level: 1
## Generated: 2026-01-01
## Source: test

---

## Task 001: Only part
- [ ] 001: Only part
- AC:
  - works
- Files: file.txt
- Verify: \`$2\`
- Risk: low
- Max-iterations: 3
- Scope: code
- File-ownership:
  - owns: [file.txt]
  - touches: []
  - reads: []
- Wiring-proof:
  - CLI: true
  - Integration: none
PLAN
    printf '.spectra/\nCLAUDE.md\n' > "${P}/.gitignore"
    git -C "$P" init -q -b main
    git -C "$P" add -A
    git -C "$P" commit -qm base
    export CALLS="${P}.calls"
    : > "$CALLS"
    export VERIFIER_SAYS='{"result": "PASS"}' VERIFIER_RC=0
    export FINAL_SAYS='{"verdict": "APPROVED"}' PLAN_REVIEW_SAYS='{"verdict": "APPROVED"}'
}
run_loop() {
    set +e
    (cd "$P" && timeout 60 "${SPECTRA_HOME}/bin/spectra-loop.sh" "$@") > "${P}.out" 2>&1 < /dev/null
    RC=$?
    set -e
}
calls() { grep -cx "$1" "$CALLS" || true; }
done_tasks() { grep -c '^- \[x\]' "${P}/.spectra/plan.md" || true; }
signal() { test -f "${P}/.spectra/signals/$1"; }
stopped() { [[ $RC -ne 0 ]] && signal STUCK && ! signal COMPLETE; }

echo "  Scenario: everything passes"
new_project good true
run_loop --skip-planning
check "finishes with exit 0" test "$RC" -eq 0
check "COMPLETE is raised" signal COMPLETE
check "the task is done" test "$(done_tasks)" -eq 1
[[ $FAIL -eq 0 ]] || tail -60 "${P}.out"

echo "  Scenario: the agent says PASS but the Verify command fails"
new_project verifyfails 'echo expected-42-got-7; false'
run_loop --skip-planning
check "the run stops" stopped
check "the task is not done" test "$(done_tasks)" -eq 0
check "the builder got another try" test "$(calls build)" -ge 2
check "the retry saw the command's output" grep -q expected-42-got-7 "${CALLS}.seen"
check "nothing was committed for the task" test "$(git -C "$P" log --oneline --all | wc -l)" -eq 1

echo "  Scenario: the retry fixes it"
new_project verifyfixed 'test "$(cat file.txt)" -ge 3'
run_loop --skip-planning
check "finishes once the command passes" test "$RC" -eq 0
check "it took two builds" test "$(calls build)" -eq 2

echo "  Scenario: the project's test suite fails"
new_project suitefails true
printf '{"name":"t","scripts":{"test":"echo suite-broke; exit 1"}}' > "${P}/package.json"
printf '#!/bin/sh\n[ "$1" = test ] && { echo suite-broke; exit 1; }\nexit 0\n' > "${tmp_root}/bin/npm"
chmod +x "${tmp_root}/bin/npm"
git -C "$P" add -A && git -C "$P" commit -qm pkg
run_loop --skip-planning
check "the run stops" stopped
check "the retry saw the suite's output" grep -q suite-broke "${CALLS}.seen"
printf '#!/bin/sh\necho "npm error Missing script: \\"test\\""\nexit 1\n' > "${tmp_root}/bin/npm"
new_project nosuite true
echo '{"name":"t"}' > "${P}/package.json"
git -C "$P" add -A && git -C "$P" commit -qm pkg
run_loop --skip-planning
check "a project without tests yet is not blocked" test "$RC" -eq 0
rm "${tmp_root}/bin/npm"

echo "  Scenario: a Verify command that never ends"
new_project hangs 'sleep 300'
CHECKS_TIMEOUT=2 run_loop --skip-planning
check "is stopped and fails the task" stopped

echo "  Scenario: the verifier gives no clear verdict"
for said in "You've hit your usage limit" "Not all tests passed. 3 failures remain" $'Result: PASS\nResult: FAIL'; do
    new_project "unclear-${#said}" true
    VERIFIER_SAYS="$said" run_loop --skip-planning
    check "stops on: ${said//$'\n'/ / }" stopped
    check "  and the task is not done" test "$(done_tasks)" -eq 0
    check "  after asking twice and building once" test "$(calls verify)-$(calls build)" = 2-1
done
new_project crash true
VERIFIER_RC=1 run_loop --skip-planning
check "stops when the verifier crashed after saying PASS" stopped

echo "  Scenario: the plan was rejected"
new_project rejected true
echo '{"verdict": "APPROVED"}' > "${P}/.spectra/signals/plan-review.md"
PLAN_REVIEW_SAYS='{"verdict": "REJECTED"}' run_loop
check "a rejected plan is not built" test "$(calls build)" -eq 0
check "a plan that was already there is not overwritten" test "$(calls plan)" -eq 0
check "the run stops" stopped
rm "${P}/.spectra/signals/STUCK"
run_loop
check "running again stops without a new review" test "$RC-$(calls plan-review)-$(calls build)" = 1-1-0
rm "${P}/.spectra/signals/STUCK"
sed -i 's/  - works/  - works better/' "${P}/.spectra/plan.md"
run_loop
check "an edited plan is reviewed again, then built" test "$RC-$(calls plan-review)-$(calls build)" = 0-2-1

echo "  Scenario: --plan-only"
new_project planonly true
echo '{"verdict": "APPROVED"}' > "${P}/.spectra/signals/plan-review.md"
run_loop --plan-only
check "reviews and exits 0" test "$RC-$(calls plan-review)" = 0-1
run_loop --plan-only
check "an approved plan is not reviewed twice" test "$RC-$(calls plan-review)" = 0-1
check "nothing is ever built" test "$(calls build)" -eq 0
run_loop
check "a normal run then builds it" test "$RC-$(calls plan-review)-$(calls build)" = 0-1-1

echo "  Scenario: the final review"
for said in '{"verdict": "REJECTED"}' '- **Verdict:** REQUEST_CHANGES' "You've hit your usage limit"; do
    new_project "final-${#said}" true
    touch "${P}/.spectra/signals/COMPLETE"
    FINAL_SAYS="$said" run_loop --skip-planning
    check "does not finish on: ${said}" stopped
done
check "an unclear review is asked for twice" test "$(calls final)" -eq 2
rm "${P}/.spectra/signals/STUCK"
FINAL_SAYS='- **Verdict:** APPROVE' run_loop --skip-planning
check "a later run repeats only the review and finishes" test "$RC-$(calls build)" = 0-1

echo "  Scenario: agent files"
INSTALL="${SPECTRA_HOME}/bin/spectra-install-agents.sh"
check "installed copies pass the check" "$INSTALL" --check
echo "mine" >> "${CLAUDE_CONFIG_DIR}/agents/spectra-oracle.md"
set +e; "$INSTALL" --check > /dev/null; RC=$?; set -e
check "a different copy is reported" test "$RC" -eq 3
"$INSTALL" > /dev/null
check "installing updates it" "$INSTALL" --check
check "and keeps the old one" grep -rqx mine "${CLAUDE_CONFIG_DIR}/agents" --include='spectra-oracle.md.bak-*'
rm "${CLAUDE_CONFIG_DIR}/agents/spectra-oracle.md"
refute "a missing one fails the check" "$INSTALL" --check
refute "and fails the runner's check" "${SPECTRA_HOME}/bin/spectra-agent-run.sh" --check
set +e; "${SPECTRA_HOME}/bin/spectra-doctor.sh" "$P" > "${tmp_root}/doctor" 2>&1; RC=$?; set -e
check "and fails the doctor" grep -qE 'FAIL +required +agent-files .*spectra-oracle' "${tmp_root}/doctor"
check "with exit 1" test "$RC" -eq 1
HOME="${tmp_root}/newhome"; mkdir -p "$HOME"
env -u CLAUDE_CONFIG_DIR "${SPECTRA_HOME}/install.sh" > /dev/null
check "install.sh installs all seven" test "$(find "${HOME}/.claude/agents" -name 'spectra-*.md' | wc -l)" -eq 7

echo ""
echo "  run-gates: ${PASS} passed, ${FAIL} failed, ${SKIP} skipped"
echo "SPECTRA_TEST_RESULT suite=run-gates pass=${PASS} fail=${FAIL} skip=${SKIP} total=$((PASS + FAIL + SKIP))"
[[ ${FAIL} -eq 0 ]]
