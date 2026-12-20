#!/usr/bin/env bash
set -euo pipefail

# Shared by test-run-safety.sh, test-run-records.sh and test-run-isolation.sh:
# runs the real spectra-loop.sh in throwaway projects against a stub claude.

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
            waive)   echo '001: carried over' > .spectra/accepted-tasks; echo '{}' > .spectra/signals/CHECKPOINT; exit 7 ;;
            two)     echo old > old-only.txt ;;
            race)    echo mine > "$USER_FILE" ;;
            script)  eval "$BUILDER_DOES"; exit 0 ;;
            failonce) [[ $n -gt 1 ]] || { echo partial > file.txt; exit 7; } ;;
        esac
        echo "good $n" > file.txt
        git add file.txt && git commit -qm mine
        echo "- Commit: $(git rev-parse --short HEAD)" > .spectra/logs/task-001-build.md ;;
    *spectra-verifier*)
        echo verify >> "$CALLS"
        echo "$(git rev-parse HEAD) $(grep -oE '[0-9a-f]{40}' .spectra/logs/task-001-build.md | sort -u | tr '\n' ' ')" >> "$CALLS.sha"
        case "${DURING:-}" in
            # The user, in their own folder
            switch) git -C "$P" switch -qc elsewhere ;;
            stage)  echo edited > "$P/kept.txt"; git -C "$P" add kept.txt ;;
            extra)  echo ready > "$P/required.txt" ;;
            plan)   sed -i 's/^- Verify: .*/- Verify: `true`/' "$P/.spectra/plan.md" ;;
            script) eval "$VERIFIER_DOES" ;;
            kill)   kill -9 "$(cat "$CALLS.pid")"; sleep 1 ;;
        esac
        echo "$VERIFIER_SAYS" ;;
    *spectra-reviewer*"Perform a final PR review"*) echo final >> "$CALLS"; echo "$FINAL_SAYS" ;;
    *spectra-reviewer*NEGOTIATE*) echo "$NEGOTIATE_SAYS" ;;
    *spectra-reviewer*) echo plan-review >> "$CALLS"; echo "$PLAN_REVIEW_SAYS" ;;
    *spectra-planner*) echo plan >> "$CALLS"; exit 1 ;;
    *) echo 'test_failure' ;;
esac
STUB
chmod +x "${tmp_root}/bin/claude"
export PATH="${tmp_root}/bin:${PATH}"

new_project() { # name, verify command
    export P="${tmp_root}/$1"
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
    export NEGOTIATE_SAYS=""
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

add_task() { # ID, file, verify command
    cat >> "${P}/.spectra/plan.md" <<PLAN

## Task $1: Part $1
- [ ] $1: Part $1
- AC:
  - works
- Files: $2
- Verify: \`$3\`
- Risk: low
- Max-iterations: 1
- Scope: code
- File-ownership:
  - owns: [$2]
  - touches: []
  - reads: []
- Wiring-proof:
  - CLI: true
  - Integration: none
PLAN
}

finish() { # suite
    echo ""
    echo "  $1: ${PASS} passed, ${FAIL} failed, ${SKIP} skipped"
    echo "SPECTRA_TEST_RESULT suite=$1 pass=${PASS} fail=${FAIL} skip=${SKIP} total=$((PASS + FAIL + SKIP))"
    [[ ${FAIL} -eq 0 ]]
}
