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

echo "  Scenario: a virtualenv"
new_project python '.venv/bin/tool && test "$VIRTUAL_ENV" = "$PWD/.venv"'
ignore .venv/
mkdir -p "${P}/.venv/bin" "${P}/.venv/lib"
printf '#!/bin/sh\ncat "%s/.venv/lib/value" | grep -qx good\n' "$P" > "${P}/.venv/bin/tool"; chmod +x "${P}/.venv/bin/tool"
echo bad > "${P}/.venv/lib/value"
BUILDER=script BUILDER_DOES='echo good > .venv/lib/value; command -v tool >> "$CALLS.tool"; echo good > file.txt; echo built' run_loop --skip-planning
check "its scripts use the copy, not the user's" test "$RC-$(cat "${P}/.venv/lib/value")" = 0-bad
check "  and it comes first on the builder's PATH" grep -q '/task-001/.venv/bin/tool$' "${CALLS}.tool"

finish run-isolation
