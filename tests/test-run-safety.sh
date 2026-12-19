#!/usr/bin/env bash
set -euo pipefail

# SPECTRA Test: the user's work is safe and failed work is never published
# Run branches, uncommitted changes, failed builders, refused commits, stuck
# tasks and changed plans. Several cases come from Codex's review of the loop.

# shellcheck source=tests/run-harness.sh
source "$(dirname "${BASH_SOURCE[0]}")/run-harness.sh"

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
    printf '#!/bin/sh\ncase "$PWD" in */task-[0-9][0-9][0-9]) exit 0 ;; esac\necho reformatted >> file.txt; git add file.txt\necho hook-says-no; exit 1\n' > "${P}/.git/hooks/pre-commit"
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
new_project stucktask 'test -f "$CALLS.fixed"'
run_loop --skip-planning
check "stops" stopped
rm "${P}/.spectra/signals/STUCK"
run_loop --skip-planning
check "can't complete by clearing the signal" stopped
rm "${P}/.spectra/signals/STUCK"
touch "${CALLS}.fixed"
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

finish run-safety
