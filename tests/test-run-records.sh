#!/usr/bin/env bash
set -euo pipefail

# SPECTRA Test: a result counts only for the task, code and checks it was about
# Killed runs, changed plans, newer code, and files a builder must not write.

# shellcheck source=tests/run-harness.sh
source "$(dirname "${BASH_SOURCE[0]}")/run-harness.sh"

verified() { awk '{print $3}' "${P}/.spectra/signals/VERIFIED"; }

echo "  Scenario: the user commits after a killed run"
new_project ours true
DURING=kill run_loop --skip-planning
journal=$(cat "${P}/.spectra/signals/CANDIDATE")
g reset -q --hard HEAD^
echo mine > "${P}/kept.txt"; g commit -qam mine
for fields in 4 3; do
    cut -d' ' -f1-$fields <<< "$journal" > "${P}/.spectra/signals/CANDIDATE"
    : > "$CALLS"
    run_loop --resume
    check "the user's commit stays (journal with $fields fields)" test "$RC-$(calls build)-$(g log -1 --format=%s)" = 1-0-mine
done

echo "  Scenario: the user edits files while a builder runs"
for hook in 0 1; do
    new_project "race$hook" true
    printf '#!/bin/sh\ncase "$PWD" in */task-[0-9][0-9][0-9]) exit 0 ;; esac\ngit add -u; exit %s\n' "$hook" > "${P}/.git/hooks/pre-commit"
    chmod +x "${P}/.git/hooks/pre-commit"
    BUILDER=race USER_FILE="${P}/kept.txt" run_loop --skip-planning
    check "the edit survives a hook that exits ${hook}" test "$(cat "${P}/kept.txt")" = mine
    check "  and is in no commit" test "$(g log --all --format=%h -S mine -- kept.txt | wc -l)-$RC" = 0-1
done
new_project hookbranch true
# shellcheck disable=SC2016
printf '#!/bin/sh\ncase "$(git branch --show-current)" in spectra/run-*) exit 1 ;; esac\n' > "${P}/.git/hooks/pre-commit"
chmod +x "${P}/.git/hooks/pre-commit"
run_loop --skip-planning
check "a hook that looks at the branch name can refuse" test "$RC-$(commits)" = 1-1
check "  and no temporary branch is left" test "$(g branch --format='%(refname)' | wc -l)" -eq 2
new_project ignored true
echo file.txt >> "${P}/.git/info/exclude"
echo precious > "${P}/file.txt"
sed -i 's/git add file.txt/git add -f file.txt/' "${tmp_root}/bin/claude"
run_loop --skip-planning
sed -i 's/git add -f file.txt/git add file.txt/' "${tmp_root}/bin/claude"
check "an ignored file of the user's is not replaced" test "$(cat "${P}/file.txt")-$RC" = precious-1

new_project tracked true
sed -i '/^.spectra/d' "${P}/.gitignore"
g add -A; g commit -qm "track .spectra"
printf '#!/bin/sh\ncase "$PWD" in */task-[0-9][0-9][0-9]) exit 0 ;; esac\ngit add -A\n' > "${P}/.git/hooks/pre-commit"
chmod +x "${P}/.git/hooks/pre-commit"
run_loop --skip-planning
check "a hook that stages everything adds only the task's file" test "$RC-$(g log -1 --format= --name-only)" = 0-file.txt

echo "  Scenario: killed between recording and ticking"
new_project recorded true
DURING=kill run_loop --skip-planning
echo "001 $(cd "$P" && SPECTRA_DIR=.spectra bash -c 'source "$SPECTRA_HOME/lib/loop-checkpoint.sh"; task_digest 001') $(g rev-parse HEAD) $(cd "$P" && bash -c 'source "$SPECTRA_HOME/lib/loop-worktree.sh"; inputs_fingerprint')" > "${P}/.spectra/signals/VERIFIED"
: > "$CALLS"
run_loop --skip-planning
check "the task is not built twice" test "$RC-$(calls build)-$(commits)-$(done_tasks)" = 0-0-2-1

echo "  Scenario: old results on new code or a new plan"
new_project newcode 'grep -q good file.txt'
run_loop --skip-planning
check "the record names the verified commit" test "$(verified)" = "$(g rev-parse HEAD)"
: > "$CALLS"
echo note > "${P}/kept.txt"; g commit -qam note
run_loop --skip-planning
check "unrelated commits keep the task, after its checks ran again" test "$RC-$(calls build)-$(verified)" = "0-0-$(g rev-parse HEAD)"
echo more > "${P}/kept.txt"; g commit -qam more
(cd "$P" && SPECTRA_DIR=.spectra SIGNALS_DIR=.spectra/signals bash -c '
    source "$SPECTRA_HOME/lib/loop-checkpoint.sh"
    source "$SPECTRA_HOME/lib/loop-worktree.sh"
    TASK_IDS=(001 002); TASK_STATUS=(complete complete)
    echo "002 $(task_digest 002) $(verified_commit 001)" >> "$SIGNALS_DIR/VERIFIED"
    cp "$SIGNALS_DIR/VERIFIED" "$SIGNALS_DIR/before"
    run_task_checks() { [[ $1 == 001 ]] || kill -KILL $$; CHECKED_DIGEST=$(task_digest 001); }
    recheck_completed') > /dev/null 2>&1 || true
check "a recheck killed halfway starts over" cmp "${P}/.spectra/signals/before" "${P}/.spectra/signals/VERIFIED"
sed -i /^002/d "${P}/.spectra/signals/VERIFIED"
g rm -q file.txt; g commit -qm gone
run_loop --resume
check "a task is rebuilt when its checks fail on newer code" test "$RC-$(calls build)" = 0-1
: > "$CALLS"
sed -i 's/^- Verify: .*/- Verify: `false`/' "${P}/.spectra/plan.md"
run_loop --skip-planning
check "a changed task is built and checked again" test "$RC-$(calls build)" != 0-0
check "  and can't pass on the old result" stopped
new_project fresh true
run_loop --skip-planning
g checkout -q main
: > "$CALLS"
run_loop --skip-planning --fresh
check "--fresh builds everything again" test "$RC-$(calls build)-$(commits)" = 0-1-2

echo "  Scenario: a builder writes SPECTRA's own files"
new_project waive false
BUILDER=waive run_loop --skip-planning
check "it can't accept a task" test ! -e "${P}/.spectra/accepted-tasks"
new_project waivedirect false
BUILDER=waive run_loop --skip-planning --no-worktrees
check "nor with --no-worktrees" test ! -e "${P}/.spectra/accepted-tasks"

echo "  Scenario: checks that can't be skipped"
new_project trailing false
sed -i 's/^- Verify: .*/& # expected to fail/' "${P}/.spectra/plan.md"
run_loop --skip-planning
check "text after the Verify command is refused" refused
new_project leftover 'grep -qx ready required.txt'
DURING=extra run_loop --skip-planning
check "files outside the commit don't satisfy a check" stopped
check "  and the commit is taken back" test "$(commits)" -eq 1
new_project reapprove true
echo '{"verdict": "APPROVED"}' > "${P}/.spectra/signals/plan-review.md"
PLAN_REVIEW_SAYS='{"verdict": "REJECTED"}' run_loop --plan-only
rm "${P}/.spectra/signals/STUCK"; echo changed > "${P}/.spectra/prd.md"
PLAN_REVIEW_SAYS='{"verdict": "REJECTED"}' run_loop --resume
check "--resume has a changed, rejected plan reviewed again" refused

echo "  Scenario: a task redefined after it failed"
new_project redefined 'grep -q good file.txt && test ! -e old-only.txt'
BUILDER=two run_loop --skip-planning
rm "${P}/.spectra/signals/STUCK"
sed -i 's/^- \[.\] 001:.*/- [ ] 001: Something else/' "${P}/.spectra/plan.md"
run_loop --resume
check "does not inherit the old work" test "$RC-$(g ls-files old-only.txt)" = 0-
check "  which is kept" test -s "${P}/.spectra/logs/task-001-unmerged.patch"

echo "  Scenario: where worktrees can't be used"
new_project modules true
touch "${P}/.gitmodules"; g add -f .gitmodules; g commit -qm modules
run_loop --skip-planning
check "a repository with submodules needs --no-worktrees" refused
run_loop --skip-planning --no-worktrees
check "  and builds with it" test "$RC-$(done_tasks)" = 0-1

echo "  Scenario: a checkpoint that names another branch"
new_project main true
checkpoint main
run_loop --resume
check "never commits to main" refused


echo "  Scenario: an accepted task is changed"
new_project accepted false
sed -i 's/^- \[ \] 001/- [x] 001/' "${P}/.spectra/plan.md"
echo "001: looked at it" > "${P}/.spectra/accepted-tasks"
run_loop --skip-planning
run_loop --skip-planning
check "the acceptance holds while the task is the same" test "$RC-$(calls build)" = 0-0
sed -i 's/^  - works/  - works offline too/' "${P}/.spectra/plan.md"
run_loop --skip-planning
check "but not once it changed" refused
sed -i 's/looked at it/looked at it again/' "${P}/.spectra/accepted-tasks"
run_loop --skip-planning
check "until the user confirms it" test "$RC-$(calls build)" = 0-0
sed -i 's/^  - works offline too/  - works/' "${P}/.spectra/plan.md"
run_loop --skip-planning --fresh
check "--fresh does not bring an old acceptance back" test "$RC-$(calls build)" != 0-0
for mode in --skip-planning --resume; do
    new_project "unticked$mode" false
    echo "001: looked at it" > "${P}/.spectra/accepted-tasks"
    run_loop "$mode"
    check "an accepted task needs no tick with ${mode}" test "$RC-$(calls build)-$(done_tasks)" = 0-0-1
    check "  and the report names it" grep -q '^- 001: looked at it' "${P}/.spectra/logs/final-report.md"
done
new_project stale true
echo "001: looked at it" > "${P}/.spectra/accepted-tasks"
echo "001 $(echo "001: looked at it" | sha256sum | cut -d' ' -f1) old" > "${P}/.spectra/signals/ACCEPTED"
run_loop --skip-planning
check "a verified task is not reported as accepted" test "$RC-$(calls build)-$(grep -c 'Accepted by hand' "${P}/.spectra/logs/final-report.md")" = 0-1-0

echo "  Scenario: a builder's proposal is approved"
new_project negotiate true
truncate -s -1 "${P}/.spectra/plan.md"  # no newline at the end
echo '{"verdict": "APPROVED"}' > "${P}/.spectra/signals/plan-review.md"
run_loop --plan-only
NEGOTIATE_SAYS=$'Verdict: APPROVED\n### Constraint to Append\n> Keep it simple'
BUILDER=script BUILDER_DOES='echo simpler > .spectra/signals/NEGOTIATE; echo good > file.txt; echo built' run_loop
check "the constraint is added and the run finishes" test "$RC-$(grep -c '^> Keep it simple' "${P}/.spectra/plan.md")" = 0-1
: > "$CALLS"
run_loop
check "  and neither the review nor the task has to be repeated" test "$RC-$(calls plan-review)-$(calls build)" = 0-0-0

echo "  Scenario: the probe settings change"
new_project probe true
echo 'runtime: {}' > "${P}/.spectra/verify.yaml"
run_loop --skip-planning
run_loop --resume
check "unchanged, nothing is checked again" test "$RC-$(grep -c 'Running its checks again' "${P}.out")" = 0-0
echo '# changed' >> "${P}/.spectra/verify.yaml"
run_loop --resume
check "changed, the task is" test "$RC-$(grep -c 'Running its checks again' "${P}.out")" = 0-1

echo "  Scenario: what belongs to a task"
new_project heading 'grep -q good file.txt'
sed -i '/^- Verify:/i## Validation' "${P}/.spectra/plan.md"
run_loop --skip-planning
check "a task with its own heading passes" test "$RC" -eq 0
sed -i 's/^- Verify: .*/- Verify: `false`/' "${P}/.spectra/plan.md"
run_loop --skip-planning
check "  and a change below that heading counts" stopped

echo "  Scenario: the plan changes while the checks run"
# shellcheck disable=SC2016
new_project during 'sed -i "s/^- Verify: .*/- Verify: \x60false\x60/" "$P/.spectra/plan.md"'
run_loop --skip-planning
check "the run stops" stopped
check "  with nothing recorded or published" test "$(commits)-$(done_tasks)-$(cat "${P}/.spectra/signals/VERIFIED" 2>/dev/null)" = 1-0-

echo "  Scenario: a later task breaks an earlier one"
new_project breaks 'grep -q good file.txt'
add_task 002 second.txt 'test -f second.txt'
BUILDER=script BUILDER_DOES='case "$args" in *"Task 002"*) echo bad > file.txt; echo 2 > second.txt ;; *) echo good > file.txt ;; esac; echo built' \
    run_loop --skip-planning
check "the run does not finish" stopped
check "  and the earlier task is open again" grep -q '^- \[ \] 001' "${P}/.spectra/plan.md"
new_project keeps 'echo 1 >> "$CALLS.checks"; grep -q good file.txt'
add_task 002 second.txt 'test -f second.txt'
BUILDER=script BUILDER_DOES='case "$args" in *"Task 002"*) echo 2 > second.txt ;; *) echo good > file.txt ;; esac; echo built' \
    run_loop --skip-planning
check "an earlier task that still holds is checked again and kept" test "$RC-$(done_tasks)-$(wc -l < "${CALLS}.checks")" = 0-2-2
check "  and both records name the final commit" test "$(verified | sort -u)" = "$(g rev-parse HEAD)"

finish run-records
