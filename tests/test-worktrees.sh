#!/usr/bin/env bash
set -euo pipefail

# SPECTRA Test: parallel builders work in separate git worktrees
# Runs the real spectra-loop.sh against a stub claude.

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

export CLAUDE_CONFIG_DIR="${tmp_root}/claude"
"${SPECTRA_HOME}/bin/spectra-install-agents.sh" > /dev/null

export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com
export SPECTRA_WORKTREE_ROOT="${tmp_root}/worktrees"
mkdir -p "$SPECTRA_WORKTREE_ROOT"

# Stub claude: builders follow BEHAVIOR; the verifier passes a task when its
# file reached the checkout the verifier runs in.
mkdir -p "${tmp_root}/bin"
cat > "${tmp_root}/bin/claude" <<'STUB'
#!/usr/bin/env bash
args="$*"
if [[ " $args " == *" auth status "* ]]; then
    echo '{"loggedIn":true,"authMethod":"claude.ai","subscriptionType":"max"}'; exit 0
fi
id=$(grep -oE 'Task [0-9]{3}' <<< "$args" | head -1 | cut -d' ' -f2)
case "$args" in
    *spectra-builder*)
        echo "$id $(pwd -P)" >> "$STUB_LOG"
        echo "new $id" > "file-$id.txt"
        [[ -e node_modules/dep ]] && echo "$id" >> "$STUB_LOG.deps"
        echo "report $id" > ".spectra/logs/task-$id-build.md"
        case "$BEHAVIOR" in
            overlap) [[ -f .spectra/logs/task-$id-unmerged.patch ]] || echo "by $id" > shared.txt ;;
            commit)  git add -A && git commit -qm "builder $id" ;;
            stuck)   echo "blocked $id" > .spectra/signals/STUCK ;;
        esac ;;
    *spectra-verifier*)
        if [[ -f "file-$id.txt" ]]; then
            echo '{"result": "PASS"}'
        else
            echo '{"result": "FAIL", "failure_type": "test_failure"}'
        fi ;;
    *) echo '{"verdict": "APPROVED"}' ;;
esac
STUB
chmod +x "${tmp_root}/bin/claude"
export PATH="${tmp_root}/bin:${PATH}"

new_project() { # name
    P="${tmp_root}/$1"
    mkdir -p "${P}/.spectra/logs" "${P}/.spectra/signals" "${P}/node_modules"
    touch "${P}/node_modules/dep"
    echo "level: 3" > "${P}/.spectra/project.yaml"
    {
        printf '# SPECTRA Execution Plan\n\n## Project: t\n## Level: 3\n## Generated: 2026-01-01\n## Source: test\n\n---\n'
        local id
        for id in 001 002; do
            cat <<PLAN

## Task ${id}: Part ${id}
- [ ] ${id}: Part ${id}
- AC:
  - works
- Files: file-${id}.txt
- Verify: \`true\`
- Risk: low
- Max-iterations: 3
- Scope: code
- File-ownership:
  - owns: [file-${id}.txt]
  - touches: []
  - reads: []
- Wiring-proof:
  - CLI: true
  - Integration: none
PLAN
        done
        printf '\n## Parallelism Assessment\n- Independent tasks: [001, 002]\n- Sequential dependencies: [none]\n- Recommendation: TEAM_ELIGIBLE\n'
    } > "${P}/.spectra/plan.md"
    printf 'node_modules/\n.spectra/\nCLAUDE.md\n' > "${P}/.gitignore"
    echo base > "${P}/shared.txt"
    git -C "$P" init -q -b main
    git -C "$P" add -A
    git -C "$P" commit -qm base
    export STUB_LOG="${P}.builders"
    : > "$STUB_LOG"
}
run_loop() { # behavior, extra args
    export BEHAVIOR="$1"; shift
    set +e
    (cd "$P" && timeout 50 "${SPECTRA_HOME}/bin/spectra-loop.sh" --skip-planning "$@") > "${P}.out" 2>&1 < /dev/null
    set -e
}
commit_files() { git -C "$P" log --format= --name-only --grep="task-$1" | sort -u | tr '\n' ' '; }
leftovers() { git -C "$P" worktree list | tail -n +2; find "$SPECTRA_WORKTREE_ROOT" -mindepth 2; }
completed() { grep -c '^- \[x\]' "${P}/.spectra/plan.md" || true; }

echo "  Scenario: two independent tasks"
new_project clean
run_loop commit
check "builders ran in two different directories" test "$(cut -d' ' -f2 "$STUB_LOG" | sort -u | wc -l)" -eq 2
refute "no builder ran in the project checkout" grep -qE " ${P}\$" "$STUB_LOG"
check "task 001's commit has only its file" test "$(commit_files 001)" = "file-001.txt "
check "task 002's commit has only its file" test "$(commit_files 002)" = "file-002.txt "
check "linked dependencies were visible to both" test "$(cat "${STUB_LOG}.deps" 2>/dev/null | wc -l)" -eq 2
check "build reports came back" test -f "${P}/.spectra/logs/task-002-build.md"
check "both tasks completed" test "$(completed)" -eq 2
check "no worktrees left behind" test -z "$(leftovers)"
check "checkout is clean" test -z "$(git -C "$P" status --porcelain)"
[[ $FAIL -eq 0 ]] || tail -60 "${P}.out"

echo "  Scenario: undeclared overlap between tasks"
new_project overlap
run_loop overlap
check "one change to the shared file wins intact" grep -qx 'by 001' "${P}/shared.txt"
check "the other task was failed, then rebuilt" test "$(wc -l < "$STUB_LOG")" -eq 3
check "its first attempt was saved as a patch" grep -q 'by 002' "${P}/.spectra/logs/task-002-unmerged.patch"
check "both tasks completed in the end" test "$(completed)" -eq 2

echo "  Scenario: both builders raise STUCK"
new_project stuck
run_loop stuck
check "both messages reached the project" test "$(cat "${P}.out" <(grep -rh . "${P}/.spectra") | grep -oE 'blocked 00[12]' | sort -u | wc -l)" -eq 2

echo "  Scenario: --no-worktrees"
new_project optout
run_loop plain --no-worktrees
check "builds in the checkout" test "$(cut -d' ' -f2 "$STUB_LOG" | sort -u)" = "$P"
check "one task at a time" test "$(grep -c '^  Batch .*1 task(s)' "${P}.out")" -eq 2

# ── Module-level cases ──
echo "  Scenario: subdirectory project, rejected commit, killed run"
new_project module
mkdir -p "${P}/app/.spectra/logs" "${P}/app/.spectra/signals"
echo x > "${P}/app/main.txt"
git -C "$P" add -A
git -C "$P" commit -qm app
cd "${P}/app"
# RATIONALE: these globals are read by the sourced module
# shellcheck disable=SC2034
SPECTRA_DIR=.spectra LOGS_DIR=.spectra/logs SIGNALS_DIR=.spectra/signals BRANCH_NAME=main
# shellcheck source=/dev/null
source "${SPECTRA_HOME}/lib/loop-git.sh"
# shellcheck source=/dev/null
source "${SPECTRA_HOME}/lib/loop-worktree.sh"
# shellcheck source=/dev/null
source "${SPECTRA_HOME}/lib/loop-checkpoint.sh"
integrate() { worktree_harvest "$1" && candidate_commit "$1" "$2"; }

worktree_create 001
W=$(worktree_workdir 001)
echo changed > "${W}/main.txt"
echo up > "${W}/../root.txt"
integrate 001 "mono"
check "changes inside and above the project merge" test "$(cat main.txt ../root.txt | tr '\n' ' ')" = "changed up "

printf '#!/bin/sh\nexit 1\n' > "${P}/.git/hooks/pre-commit"
chmod +x "${P}/.git/hooks/pre-commit"
worktree_create 002
echo rejected > "$(worktree_workdir 002)/main.txt"
refute "a rejected commit fails the task" integrate 002 "hook"
check "the hook's refusal is reported" grep -q 'git refused the commit' .spectra/signals/ATTEMPT_FAILED_002
check "a rejected commit leaves the branch untouched" test -z "$(git status --porcelain)"
check "a rejected commit keeps the work" grep -q rejected .spectra/logs/task-002-unmerged.patch
rm "${P}/.git/hooks/pre-commit"

worktree_create 003
echo halfway > "$(worktree_workdir 003)/main.txt"
worktree_create 003 > /dev/null
check "work from a killed run is saved" grep -rq halfway .spectra/logs --include='task-003-recovered-*.patch'
check "the replacement starts clean" grep -qx changed "$(worktree_workdir 003)/main.txt"

echo ""
echo "  worktrees: ${PASS} passed, ${FAIL} failed, ${SKIP} skipped"
echo "SPECTRA_TEST_RESULT suite=worktrees pass=${PASS} fail=${FAIL} skip=${SKIP} total=$((PASS + FAIL + SKIP))"
[[ ${FAIL} -eq 0 ]]
