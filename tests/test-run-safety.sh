#!/usr/bin/env bash
set -euo pipefail

# SPECTRA Test: the user's work is safe and failed work is never published
# Run branches, uncommitted changes, failed builders, refused commits, stuck
# tasks and changed plans. Runs the real spectra-loop.sh against a stub claude.
# Several cases come from Codex's review of the loop.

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
        n=$(grep -cx build "$CALLS")
        [[ ! -f file.txt ]] || echo "start: $(cat file.txt)" >> "$CALLS.start"
        case "$BUILDER" in
            nothing) exit 0 ;;
            reason)  echo 'No change needed: already there' > .spectra/logs/task-001-build.md; exit 0 ;;
            fail)    echo partial > file.txt; exit 7 ;;
            hang)    echo partial > file.txt; exec sleep 20 ;;
            stuck)   echo partial > file.txt; echo 'Reason: missing package' > .spectra/signals/STUCK; exit 0 ;;
            failonce) [[ $n -gt 1 ]] || { echo partial > file.txt; exit 7; } ;;
        esac
        echo "good $n" > file.txt
        git add file.txt && git commit -qm mine
        echo "- Commit: $(git rev-parse --short HEAD)" > .spectra/logs/task-001-build.md ;;
    *spectra-verifier*)
        echo verify >> "$CALLS"
        echo "$(git rev-parse HEAD) $(grep -oE '[0-9a-f]{40}' .spectra/logs/task-001-build.md | sort -u | tr '\n' ' ')" >> "$CALLS.sha"
        case "${DURING:-}" in
            switch) git switch -qc elsewhere ;;
            stage)  echo edited > kept.txt; git add kept.txt ;;
            plan)   sed -i 's/^- Verify: .*/- Verify: `true`/' .spectra/plan.md ;;
            kill)   kill -9 "$(cat "$CALLS.pid")"; sleep 1 ;;
        esac
        echo "$VERIFIER_SAYS" ;;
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
    echo original > "${P}/kept.txt"
    git -C "$P" init -q -b main
    git -C "$P" add -A
    git -C "$P" commit -qm base
    export CALLS="${P}.calls"
    : > "$CALLS"
    export VERIFIER_SAYS='{"result": "PASS"}' 
    export BUILDER=good DURING=""
    export FINAL_SAYS='{"verdict": "APPROVED"}' PLAN_REVIEW_SAYS='{"verdict": "APPROVED"}'
}
run_loop() {
    set +e
    (cd "$P" && echo "$BASHPID" > "${CALLS}.pid" && exec "${SPECTRA_HOME}/bin/spectra-loop.sh" --builder-timeout 3 "$@") > "${P}.out" 2>&1 < /dev/null
    RC=$?
    set -e
}
calls() { grep -cx "$1" "$CALLS" || true; }
done_tasks() { grep -c '^- \[x\]' "${P}/.spectra/plan.md" || true; }
signal() { test -f "${P}/.spectra/signals/$1"; }
stopped() { [[ $RC -ne 0 ]] && signal STUCK && ! signal COMPLETE; }

g() { git -C "$P" "$@"; }
commits() { g rev-list --count HEAD; }
refused() { [[ $RC -eq 1 ]] && [[ $(calls build) -eq 0 ]] && ! signal COMPLETE; }
untouched() { [[ $(commits) -eq 1 ]] && [[ -z $(g status --porcelain) ]]; }
checkpoint() { printf '{"completed": [], "stuck": [],\n  "branch": "%s"\n}\n' "$1" > "${P}/.spectra/signals/CHECKPOINT"; }
show() { [[ $FAIL -eq 0 ]] || tail -40 "${P}.out"; }

echo "  Scenario: a normal run"
new_project good 'grep -q good file.txt'
echo "my rules" > "${P}/CLAUDE.md"
run_loop --skip-planning
check "finishes" test "$RC-$(commits)" = 0-2
check "main is untouched" test "$(g rev-list --count main)" -eq 1
check "CLAUDE.md is left alone" test "$(cat "${P}/CLAUDE.md")" = "my rules"
check "agents get the context in .spectra" grep -q 'SPECTRA Context' "${P}/.spectra/context.md"
check "the build report names only the commit being verified" test "$(tr -d '\n ' < "${CALLS}.sha")" = "$(g rev-parse HEAD HEAD | tr -d '\n')"
show

echo "  Scenario: choosing the run branch"
new_project exact true
g branch spectra/run-1; g branch spectra/run-2; checkpoint spectra/run-1
run_loop --resume
check "resume uses the checkpoint's branch" test "$RC-$(g branch --show-current)" = 0-spectra/run-1
check "a newer run branch is untouched" test "$(g rev-parse spectra/run-2)" = "$(g rev-parse main)"
new_project gone true
g branch spectra/run-2; checkpoint spectra/run-1
run_loop --resume
check "a missing checkpoint branch stops the run" refused
new_project ambiguous true
g branch spectra/run-1; g branch spectra/run-2
run_loop --resume
check "several candidates and no checkpoint stop the run" refused
new_project collision true
g branch spectra
run_loop --skip-planning
check "a branch git can't create stops the run" refused
check "nothing is committed to main" test "$(g branch --show-current)-$(commits)" = main-1

echo "  Scenario: uncommitted changes"
for kind in staged unstaged untracked; do
    new_project "dirty-$kind" true
    if [[ $kind == untracked ]]; then echo mine > "${P}/new.txt"; else echo mine > "${P}/kept.txt"; fi
    [[ $kind != staged ]] || g add kept.txt
    before=$(g status --porcelain)
    run_loop --skip-planning
    check "${kind} changes stop the run" refused
    check "  and stay as they were, on the same branch" test "$(g status --porcelain)-$(g branch --show-current)" = "${before}-main"
done

echo "  Scenario: a builder that failed"
for how in fail hang stuck nothing; do
    new_project "builder-$how" true
    BUILDER=$how run_loop --skip-planning
    check "${how}: the run stops" stopped
    check "${how}: the work is never verified" test "$(calls verify)" -eq 0
    check "${how}: nothing reaches the branch or the checkout" untouched
done
check "a builder that changed nothing gets told what is missing" grep -q 'No change needed:' "${P}/.spectra/logs/task-001-verify.md"
new_project reason true
BUILDER=reason run_loop --skip-planning
check "with a stated reason, no change can pass" test "$RC-$(calls verify)-$(commits)" = 0-1-1
new_project failonce true
BUILDER=failonce run_loop --skip-planning
check "the retry starts from the failed work" grep -qx 'start: partial' "${CALLS}.start"
check "  and is published once it succeeds" test "$RC-$(calls build)-$(calls verify)-$(commits)" = 0-2-1-2

echo "  Scenario: verification fails"
new_project rejected 'false'
run_loop --skip-planning
check "the run stops" stopped
check "the commit is taken back off the branch" untouched
check "the work is kept as a patch" grep -q '^+good' "${P}/.spectra/logs/task-001-unmerged.patch"

echo "  Scenario: git refuses the commit"
for mode in worktree checkout; do
    new_project "hook-$mode" true
    printf '#!/bin/sh\n[ -f .git ] && exit 0\necho reformatted >> file.txt; git add file.txt\necho hook-says-no; exit 1\n' > "${P}/.git/hooks/pre-commit"
    chmod +x "${P}/.git/hooks/pre-commit"
    if [[ $mode == worktree ]]; then
        run_loop --skip-planning
        check "${mode}: nothing is left behind" untouched
    else
        # This builder leaves the commit to the loop
        sed -i 's/git add file.txt && git commit -qm mine/:/' "${tmp_root}/bin/claude"
        run_loop --skip-planning --no-worktrees
        sed -i 's/^        :$/        git add file.txt \&\& git commit -qm mine/' "${tmp_root}/bin/claude"
    fi
    check "${mode}: the task is not complete" test "$(done_tasks)-$(commits)" = 0-1
    check "${mode}: the run stops" stopped
    check "${mode}: the retry sees why" grep -q hook-says-no "${P}/.spectra/logs/task-001-verify.md"
done

echo "  Scenario: the project changes during verification"
new_project staged true
DURING=stage run_loop --skip-planning
check "a staged edit stops the run" stopped
check "  and stays staged and uncommitted" test "$(g show :kept.txt)-$(g show HEAD:kept.txt)" = edited-original
new_project switched true
DURING=switch run_loop --skip-planning
check "a branch switch stops the run" stopped
check "  and the branch is left as chosen" test "$(g branch --show-current)" = elsewhere
new_project replan false
DURING=plan run_loop --skip-planning
check "a changed Verify command is not run" stopped
check "  and the commit is taken back" untouched

echo "  Scenario: the run is killed during verification"
new_project killed true
DURING=kill run_loop --skip-planning
check "an unverified commit is on the branch" test "$(commits)-$(done_tasks)" = 2-0
run_loop --resume
check "resume takes it back, reuses the work and finishes" test "$RC-$(commits)-$(grep -c 'start: good 1' "${CALLS}.start")" = 0-2-1
check "  and says so" grep -q "Took back Task 001" "${P}.out"

echo "  Scenario: a stuck task"
new_project stucktask 'test -f .spectra/fixed'
run_loop --skip-planning
check "stops" stopped
rm "${P}/.spectra/signals/STUCK"
run_loop --skip-planning
check "can't complete by clearing the signal" stopped
rm "${P}/.spectra/signals/STUCK"
touch "${P}/.spectra/fixed"
: > "$CALLS"
run_loop --resume
check "is built and verified again on --resume" test "$RC-$(calls build)-$(calls verify)-$(done_tasks)" = 0-1-1-1

echo "  Scenario: a box ticked by hand"
new_project ticked false
sed -i 's/^- \[ \] 001/- [x] 001/' "${P}/.spectra/plan.md"
run_loop --skip-planning
check "does not count as done" refused
echo "001: checked on the device" > "${P}/.spectra/accepted-tasks"
run_loop --skip-planning
check "unless the user accepts it in writing" test "$RC-$(calls build)-$(calls final)" = 0-0-1
check "  and the final report says so" grep -qx -- '- 001: checked on the device' "${P}/.spectra/logs/final-report.md"

echo "  Scenario: what an approval covers"
new_project approval false
echo '{"verdict": "APPROVED"}' > "${P}/.spectra/signals/plan-review.md"
run_loop --plan-only
sed -i '/^- \[ \] 001:/s/$/ Verify: `true`/' "${P}/.spectra/plan.md"
run_loop
check "an edited task line is reviewed again" test "$(calls plan-review)" -eq 2
check "  and only the Verify line is run" stopped
new_project prd true
echo '{"verdict": "APPROVED"}' > "${P}/.spectra/signals/plan-review.md"
echo one > "${P}/.spectra/prd.md"
run_loop --plan-only
echo two > "${P}/.spectra/prd.md"
run_loop --plan-only
check "changed requirements are reviewed again" test "$(calls plan-review)" -eq 2
new_project twice false
sed -i '/^- Verify:/i- Verify: `true`' "${P}/.spectra/plan.md"
run_loop --skip-planning
check "two Verify lines are refused" refused
for flag in --resume --skip-planning; do
    new_project "no$flag" true
    echo '{"verdict": "APPROVED"}' > "${P}/.spectra/signals/plan-review.md"
    PLAN_REVIEW_SAYS='{"verdict": "REJECTED"}' run_loop --plan-only
    rm "${P}/.spectra/signals/STUCK"
    run_loop "$flag"
    check "${flag} does not build a rejected plan" refused
done

echo ""
echo "  run-safety: ${PASS} passed, ${FAIL} failed, ${SKIP} skipped"
echo "SPECTRA_TEST_RESULT suite=run-safety pass=${PASS} fail=${FAIL} skip=${SKIP} total=$((PASS + FAIL + SKIP))"
[[ ${FAIL} -eq 0 ]]
