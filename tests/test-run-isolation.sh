#!/usr/bin/env bash
set -euo pipefail

# SPECTRA Test: nothing a run does reaches the user's other files
# Their branches, ignored files, installed dependencies and local settings.
# Most cases come from Codex's review of the loop.
#
# Commands for the stub and the plan are meant to expand later.
# shellcheck disable=SC2016

# shellcheck source=tests/run-harness.sh
source "$(dirname "${BASH_SOURCE[0]}")/run-harness.sh"

ignore() { printf '%s\n' "$@" >> "${P}/.gitignore"; g commit -qam ignore; }

echo "  Scenario: a user's branch has the name of a temporary one"
for hook in 0 1; do
    new_project "name$hook" true
    g branch spectra/run-1; checkpoint spectra/run-1
    theirs=spectra/run-1-task-001-commit
    g switch -qc "$theirs"; echo work > "${P}/side.txt"; g add side.txt; g commit -qm work
    g switch -q spectra/run-1
    before=$(g rev-parse "$theirs")
    printf '#!/bin/sh\nexit %s\n' "$hook" > "${P}/.git/hooks/pre-commit"; chmod +x "${P}/.git/hooks/pre-commit"
    run_loop --resume
    check "it stays when a hook exits ${hook}" test "$(g rev-parse "$theirs")-$RC" = "${before}-${hook}"
    check "  and no other branch is left" test "$(g branch | wc -l)" -eq 3
done

echo "  Scenario: the task's files need the place of a user's file"
new_project folder true
ignore data
echo precious > "${P}/data"
BUILDER=script BUILDER_DOES='rm -f data; mkdir data; echo new > data/nested.txt; git add -f data; echo built' run_loop --skip-planning
check "an ignored file is not replaced by a folder" test "$(cat "${P}/data")-$RC" = precious-1
new_project relative true
mkdir -p "${P}/app"; mv "${P}/.spectra" "${P}/app/"
g config diff.relative true
printf 'app/file.txt\napp.out\n' >> "${P}/.git/info/exclude"
echo keep > "${P}/app/main.txt"; g add -A; g commit -qm app
echo precious > "${P}/app/file.txt"
root=$P; P="${P}/app"
BUILDER=script BUILDER_DOES='echo good > file.txt; git add -f file.txt; echo built' run_loop --skip-planning
P=$root
check "nor an ignored file, in a subfolder with diff.relative" test "$(cat "${P}/app/file.txt")-$(calls build)" = precious-2

echo "  Scenario: going back to the run branch"
for kind in ignored folder clean; do
    new_project "back$kind" true
    BUILDER=script BUILDER_DOES='mkdir -p data; echo good | tee file.txt > data/nested.txt; echo built' run_loop --skip-planning
    g switch -q main
    case $kind in
        ignored) echo /file.txt >> "${P}/.git/info/exclude"; echo precious > "${P}/file.txt" ;;
        folder)  echo /data >> "${P}/.git/info/exclude"; echo precious > "${P}/data" ;;
    esac
    : > "$CALLS"
    run_loop --resume
    case $kind in
        ignored) check "an ignored file is not replaced" test "$(cat "${P}/file.txt")-$RC-$(g branch --show-current)" = precious-1-main ;;
        folder)  check "nor one where the branch has a folder" test "$(cat "${P}/data")-$RC" = precious-1 ;;
        clean)   check "without one, it resumes" test "$(cat "${P}/file.txt")-$RC" = good-0 ;;
    esac
    [[ $kind == clean ]] || check "  and no agent runs" test ! -s "$CALLS"
done

echo "  Scenario: taking back a commit that removed a file"
new_project removed false
echo /kept.txt >> "${P}/.git/info/exclude"
BUILDER=script BUILDER_DOES='git rm -q kept.txt; echo built' DURING=script VERIFIER_DOES='echo precious > "$P/kept.txt"' run_loop --skip-planning
check "a new ignored file in its place stays" test "$(cat "${P}/kept.txt")" = precious
check "  and the run stops" stopped

echo "  Scenario: the note about an unverified commit can't be written"
new_project journal true
mkdir "${P}/.spectra/signals/CANDIDATE.new"
run_loop --skip-planning
check "the run stops" stopped
check "  before the branch moves" untouched

echo "  Scenario: installed dependencies and local settings"
deps() { # name, verify command
    new_project "$1" "$2"
    ignore node_modules/ .env
    mkdir "${P}/node_modules"; echo theirs > "${P}/node_modules/dep"; echo theirs > "${P}/.env"
}
theirs() { [[ "$(cat "${P}/node_modules/dep" "${P}/.env" | sort -u)" == theirs ]]; }
deps broken false
BUILDER=script BUILDER_DOES='cat node_modules/dep .env >> "$CALLS.seen"; echo changed | tee node_modules/dep > .env; echo good > file.txt; echo built' \
    run_loop --skip-planning
check "a builder has them" test "$(sort -u "${CALLS}.seen")" = theirs
check "what it does to them does not reach the user's" theirs
check "  nor the next attempt" test "$(wc -l < "${CALLS}.seen")" -ge 4
check "  and the run stops" stopped
deps hook true
printf '#!/bin/sh\necho changed | tee node_modules/dep > .env\n' > "${P}/.git/hooks/pre-commit"; chmod +x "${P}/.git/hooks/pre-commit"
run_loop --skip-planning
check "a commit hook can't change them either" theirs
deps verifier 'grep -qx ready node_modules/extra || grep -qx ready .env || test -f .spectra/logs/extra'
DURING=script VERIFIER_DOES='echo ready | tee node_modules/extra .env > .spectra/logs/extra' run_loop --skip-planning
check "a check can't pass on what the verifier wrote" stopped
check "  which does not reach the user's" theirs
deps install 'grep -qx new node_modules/lib'
add_task 002 second.txt 'grep -qx new node_modules/lib'
BUILDER=script BUILDER_DOES='case "$args" in *"Task 002"*) echo 2 > second.txt ;; *) echo new > node_modules/lib; echo good > file.txt ;; esac; echo built' \
    run_loop --skip-planning
check "what a task installs is there for its checks and for later tasks" test "$RC-$(done_tasks)" = 0-2
check "  but not in the user's folder" test ! -e "${P}/node_modules/lib"
check "  and the run says so" grep -q 'installed dependencies that your folder does not have' "${P}.out"
deps update 'grep -qx theirs node_modules/dep'
BUILDER=script BUILDER_DOES='mkdir node_modules/.cache; echo x > node_modules/.cache/x; echo good > file.txt; echo built' run_loop --skip-planning
check "a cache is not an installed dependency" test "$RC-$(grep -c 'installed dependencies that' "${P}.out")" = 0-0
: > "$CALLS"
run_loop --resume
check "unchanged dependencies need no new checks" test "$RC-$(grep -c 'Running its checks again' "${P}.out")" = 0-0
echo different > "${P}/node_modules/dep"
run_loop --resume
check "changed ones do" test "$(grep -c 'Running its checks again' "${P}.out")-$(calls build)" != 0-0
check "  and a task that fails them is open again" stopped
deps discarded 'grep -qx new node_modules/lib'
BUILDER=script BUILDER_DOES='echo new > node_modules/lib; echo good > file.txt; echo built' run_loop --skip-planning
: > "$CALLS"
BUILDER=script BUILDER_DOES='exit 7' run_loop --resume
check "what a finished run installed no longer counts" test "$RC-$(grep -c 'Running its checks again' "${P}.out")" = 1-1
deps conflict 'grep -qx theirs node_modules/dep && grep -qx good file.txt'
add_task 002 second.txt 'grep -qx new node_modules/dep'
BUILDER=script BUILDER_DOES='case "$args" in *"Task 002"*) echo new > node_modules/dep; echo "No change needed: installed" > .spectra/logs/task-002-build.md ;; *) echo good > file.txt ;; esac; echo built' \
    run_loop --skip-planning
check "a later install that breaks an earlier task is noticed, without a commit" stopped
check "  and the earlier task is open again" grep -q '^- \[ \] 001' "${P}/.spectra/plan.md"
deps deleted 'test ! -e node_modules/dep'
BUILDER=script BUILDER_DOES='rm -rf node_modules; echo good > file.txt; echo built' run_loop --skip-planning
check "a deleted dependency folder is gone for the checks" test "$RC" -eq 0
check "  but not for the user" theirs

echo "  Scenario: links to files outside the project"
new_project links true
printf '.claude/\n' >> "${P}/.git/info/exclude"
outside="${tmp_root}/outside"; mkdir -p "$outside" "${P}/.claude/agent-memory"
for name in claude note prd; do echo safe > "${outside}/${name}"; done
ln -s "${outside}/claude" "${P}/CLAUDE.md"
ln -s "${outside}/note" "${P}/.claude/agent-memory/note.md"
ln -s "${outside}/prd" "${P}/.spectra/prd.md"
BUILDER=script BUILDER_DOES='cat CLAUDE.md .spectra/prd.md >> "$CALLS.seen"; echo w | tee CLAUDE.md .spectra/prd.md .claude/agent-memory/note.md > .claude/agent-memory/new.md; echo good > file.txt; echo built' \
    DURING=script VERIFIER_DOES='echo w | tee CLAUDE.md .claude/agent-memory/note.md > .claude/agent-memory/verifier.md' run_loop --skip-planning
check "a builder can read them" test "$RC-$(sort -u "${CALLS}.seen")" = 0-safe
check "  but neither agent changes them" test "$(cat "$outside"/* | sort -u)" = safe
check "  and new memory files come back" test "$(cat "${P}/.claude/agent-memory/new.md" "${P}/.claude/agent-memory/verifier.md" | sort -u)" = w

echo "  Scenario: hooks in a folder that git ignores"
new_project husky true
mkdir -p "${P}/.husky/_"; echo '*' > "${P}/.husky/_/.gitignore"
printf '#!/bin/sh\nexec sh "$(dirname "$0")/../pre-commit"\n' > "${P}/.husky/_/pre-commit"; chmod +x "${P}/.husky/_/pre-commit"
echo 'exit 1' > "${P}/.husky/pre-commit"; g add -A; g commit -qm husky
g config core.hooksPath .husky/_
run_loop --skip-planning
check "they can refuse the commit" test "$RC-$(commits)" = 1-2
new_project huskyok true
mkdir -p "${P}/.husky/_"; echo '*' > "${P}/.husky/_/.gitignore"
printf '#!/bin/sh\necho ran >> "$CALLS.hook"; git add -A\n' > "${P}/.husky/_/pre-commit"; chmod +x "${P}/.husky/_/pre-commit"
g config core.hooksPath .husky/_
run_loop --skip-planning
check "  or pass, and are not committed" test "$RC-$(test -s "${CALLS}.hook" && echo ran)-$(g log -1 --format= --name-only)" = 0-ran-file.txt

for where in link parent; do
    new_project "hooks$where" true
    shared="${tmp_root}/shared-${where}"; mkdir "$shared"
    printf '#!/bin/sh\nexit 1\n' > "${shared}/pre-commit"; chmod +x "${shared}/pre-commit"
    case $where in
        link)   ln -s "$shared" "${P}/.githooks"; echo /.githooks >> "${P}/.git/info/exclude"; g config core.hooksPath .githooks ;;
        parent) g config core.hooksPath "../shared-${where}" ;;
    esac
    run_loop --skip-planning
    check "  also from outside the repository (${where})" test "$RC-$(commits)" = 1-1
done

echo "  Scenario: an empty ignored folder where a file goes"
new_project emptyfolder true
ignore file.txt
mkdir "${P}/file.txt"
BUILDER=script BUILDER_DOES='echo good > file.txt; git add -f file.txt; echo built' run_loop --skip-planning
check "it stays" test -d "${P}/file.txt"

echo "  Scenario: a virtualenv"
new_project python '.venv/bin/tool && test "$VIRTUAL_ENV" = "$PWD/.venv"'
ignore .venv/
mkdir -p "${P}/.venv/bin" "${P}/.venv/lib"
printf '#!/bin/sh\ncat "%s/.venv/lib/value" | grep -qx good\n' "$P" > "${P}/.venv/bin/tool"; chmod +x "${P}/.venv/bin/tool"
echo bad > "${P}/.venv/lib/value"
BUILDER=script BUILDER_DOES='echo good > .venv/lib/value; command -v tool >> "$CALLS.tool"; echo good > file.txt; echo built' run_loop --skip-planning
check "its scripts use the copy, not the user's" test "$RC-$(cat "${P}/.venv/lib/value")" = 0-bad
check "  and it comes first on the builder's PATH" grep -q '/task-001/.venv/bin/tool$' "${CALLS}.tool"

new_project subfolder 'test "$VIRTUAL_ENV" = "$(git rev-parse --show-toplevel)/.venv" && test "$(command -v tool)" = "$VIRTUAL_ENV/bin/tool" && case "$PYTHONPATH" in "$P"/*) false ;; esac'
ignore .venv/ app.out
mkdir -p "${P}/app" "${P}/.venv/bin"; mv "${P}/.spectra" "${P}/app/"
printf '#!/bin/sh\n' > "${P}/.venv/bin/tool"; chmod +x "${P}/.venv/bin/tool"
echo keep > "${P}/app/main.txt"; g add -A; g commit -qm app
root=$P
P="${P}/app"
BUILDER=script BUILDER_DOES='command -v tool >> "$CALLS.tool"; echo good > file.txt; echo built' \
    VIRTUAL_ENV="${root}/.venv" PYTHONPATH="${root}/src" PATH="${root}/.venv/bin:${PATH}" run_loop --skip-planning
check "an active one above the project folder is not the user's either" test "$RC-$(grep -c "^${root}/" "${CALLS}.tool")" = 0-0
P=$root

finish run-isolation
