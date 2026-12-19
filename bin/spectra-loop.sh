#!/usr/bin/env bash
set -euo pipefail

# ╔══════════════════════════════════════════════════════════════════╗
# ║  SPECTRA v5.5 Execution Loop — Bash-Native Parallel Architecture ║
# ║  Heritage: v5.0 introduced bash-native arch (replaced LLM lead)  ║
# ║  Core: parse_plan(), next_batch(), parallel_build(), checkpoint  ║
# ║  Architecture: Bash orchestrates. LLMs are workers.              ║
# ╚══════════════════════════════════════════════════════════════════╝
#
# Usage: spectra-loop-v5 [--plan-only] [--skip-planning] [--resume] [--dry-run]
#                        [--cost-ceiling N] [--risk-first] [--max-batch N]
#
# Pipeline: Plan → Review → [Lock] → For each batch: Audit → Build (parallel) → Verify (sequential)
#           On FAIL: retry with diminishing budget + oracle classification
#           On COMPLETE: PR review → signal
#           On STUCK: halt immediately
#
# KEY DIFFERENCE FROM v4.1:
#   v4.1 put orchestration INTO an LLM (spectra-lead agent, 47KB prompt, 200 turns of Opus bookkeeping)
#   v5.0 keeps orchestration IN BASH. LLMs only do: build, verify, classify, review.
#   Prompts are <500 bytes. Agents read from disk. Checkpoint enables deterministic resume.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SPECTRA_HOME="${SPECTRA_HOME:-$(dirname "${SCRIPT_DIR}")}"
SPECTRA_DIR=".spectra"
SIGNALS_DIR="${SPECTRA_DIR}/signals"
LOGS_DIR="${SPECTRA_DIR}/logs"
PLAN_VALIDATOR="${SPECTRA_HOME}/bin/spectra-plan-validate.sh"
# RATIONALE: CHECKPOINT_FILE is read by write_checkpoint()/restore_checkpoint() in loop-checkpoint module
# shellcheck disable=SC2034
CHECKPOINT_FILE="${SIGNALS_DIR}/CHECKPOINT"

# ── Source modules (explicit ordered list — no wildcards) ──
source "${SPECTRA_HOME}/lib/loop-signals.sh"
source "${SPECTRA_HOME}/lib/loop-retry.sh"
source "${SPECTRA_HOME}/lib/loop-wiring.sh"
source "${SPECTRA_HOME}/lib/loop-git.sh"
source "${SPECTRA_HOME}/lib/loop-structured.sh"
source "${SPECTRA_HOME}/lib/loop-checkpoint.sh"
source "${SPECTRA_HOME}/lib/loop-context.sh"
source "${SPECTRA_HOME}/lib/loop-worktree.sh"
source "${SPECTRA_HOME}/lib/loop-build.sh"
source "${SPECTRA_HOME}/lib/loop-verdict.sh"
source "${SPECTRA_HOME}/lib/loop-verify.sh"
source "${SPECTRA_HOME}/lib/loop-lessons.sh"
source "${SPECTRA_HOME}/lib/loop-session.sh"
source "${SPECTRA_HOME}/lib/loop-metrics.sh"
source "${SPECTRA_HOME}/lib/loop-stuck-recovery.sh"

# ── Guard: CLAUDECODE env var (FIX-1, Phase 9) ──
# When running inside Claude Code, CLAUDECODE is set and blocks nested `claude` CLI.
# Fail fast with clear instructions rather than silently producing zero work.
if [[ -n "${CLAUDECODE:-}" ]]; then
    echo "ERROR: CLAUDECODE environment variable detected." >&2
    echo "  spectra-loop cannot spawn nested 'claude' CLI agents inside Claude Code." >&2
    echo "  Workaround: Run spectra-loop from a standalone terminal, or use the" >&2
    echo "  Claude Code Task tool to delegate agent invocations." >&2
    exit 1
fi

# ── Defaults ──
PLAN_ONLY=false
SKIP_PLANNING=false
RESUME=false
DRY_RUN=false
COST_CEILING=""
RISK_FIRST=false
MAX_BATCH_SIZE=4
MAX_TASKS=50
# RATIONALE: USE_WORKTREES is read by the loop-worktree and loop-build modules
# shellcheck disable=SC2034
USE_WORKTREES=true
# RATIONALE: BUILDER_TIMEOUT is read by parallel_build() in loop-build module
# shellcheck disable=SC2034
BUILDER_TIMEOUT=900  # seconds per builder invocation (default 15 min)
START_TIME=$(date +%s)
ELAPSED_OFFSET=0
SPECTRA_RUN_ID="spectra-run-$(date +%Y%m%d-%H%M%S)"

# ── Plan arrays (populated by parse_plan) ──
TASK_IDS=()
TASK_TITLES=()
TASK_STATUS=()    # pending|complete|stuck
TASK_RISKS=()     # high|medium|low
TASK_OWNS=()      # comma-separated owned files
TASK_TOUCHES=()   # comma-separated touched files
TASK_VERIFY=()    # verify command
TASK_MAX_ITER=()  # max iterations per task
TASK_LINES=()     # line number of checkbox in plan.md
TASK_DEPS=()      # comma-separated dependency task IDs
TASK_READS=()     # comma-separated read-only files

PASS_HISTORY=""
BRANCH_NAME=""
# RATIONALE: FRESH_BRANCH is read by setup_branch() in loop-git module
# shellcheck disable=SC2034
FRESH_BRANCH=false

# ── Parse arguments ──
while [[ $# -gt 0 ]]; do
    case $1 in
        --plan-only)     PLAN_ONLY=true; shift ;;
        --skip-planning) SKIP_PLANNING=true; shift ;;
        --resume)        RESUME=true; SKIP_PLANNING=true; shift ;;
        --fresh)
            # RATIONALE: FRESH_BRANCH is read by setup_branch() in loop-git module
            # shellcheck disable=SC2034
            FRESH_BRANCH=true; shift ;;
        --dry-run)       DRY_RUN=true; shift ;;
        --risk-first)    RISK_FIRST=true; shift ;;
        --cost-ceiling)  COST_CEILING="$2"; shift 2 ;;
        --max-batch)     MAX_BATCH_SIZE="$2"; shift 2 ;;
        --no-worktrees)
            # RATIONALE: USE_WORKTREES is read by the loop-worktree and loop-build modules
            # shellcheck disable=SC2034
            USE_WORKTREES=false; shift ;;
        --builder-timeout)
            # RATIONALE: BUILDER_TIMEOUT is read by parallel_build() in loop-build module
            # shellcheck disable=SC2034
            BUILDER_TIMEOUT="$2"; shift 2 ;;
        -h|--help)
            cat <<EOF
SPECTRA v5.5 Execution Loop — Bash-Native Parallel Architecture

Usage: spectra-loop [OPTIONS]

Options:
  --plan-only       Run planning + review gate only, then exit
  --skip-planning   Skip to execution (plan already approved, reuses run branch if checkpoint exists)
  --resume          Resume from checkpoint and retry stuck tasks (deterministic)
  --fresh           Force new run branch (ignore checkpoint branch, start clean)
  --dry-run         Print what would be executed without spawning agents
  --risk-first      Execute high-risk tasks first (default on for Level 2+)
  --cost-ceiling N  Override legacy informational USD metadata (not enforced)
  --max-batch N     Max parallel builders per batch (default: 4, Level 0-2 forces 1)
  --no-worktrees    Build in the checkout itself, one task at a time
  --builder-timeout N  Seconds before killing a hung builder (default: 600)
  -h, --help        Show this help

Architecture (v5.5):
  Bash is the orchestrator. LLMs are workers.
  Agent billing is prepaid Claude subscription quota through spectra-agent-run.sh.
  - Planner (Opus)  — generates plan artifacts
  - Reviewer (Sonnet) — validates plan + final PR review
  - Auditor (Haiku) — pre-flight Sign scanning
  - Builder (Opus)  — implements tasks (parallel for independent tasks)
  - Verifier (Opus) — audits tasks (always sequential)
  - Oracle (Haiku)  — 3-turn failure classifier

  Prompts: <500 bytes. Agents read context from disk.
  Resume:  Deterministic. Read JSON checkpoint, set arrays, go.
  Parallel: background processes + wait. No coordination protocol.
EOF
            exit 0 ;;
        *) echo "Unknown option: $1"; exit 1 ;;
    esac
done

# ── Source env ──
if [[ -f "${SPECTRA_HOME}/.env" ]]; then
    set +u; source "${SPECTRA_HOME}/.env"; set -u
fi

# ── Virtualenv detection ──
# Prepend project's .venv/bin to PATH so builder/verifier agents inherit it.
# Without this, agents use system Python which lacks project dependencies.
if [[ -d ".venv/bin" ]]; then
    PATH="$(pwd)/.venv/bin:${PATH}"
    export PATH
    echo "  Virtualenv: .venv/bin prepended to PATH"
elif [[ -d "venv/bin" ]]; then
    PATH="$(pwd)/venv/bin:${PATH}"
    export PATH
    echo "  Virtualenv: venv/bin prepended to PATH"
fi

# ── Integration token preflight ──
PREFLIGHT_SCRIPT="${SPECTRA_HOME}/bin/spectra-preflight.sh"
if [[ -x "${PREFLIGHT_SCRIPT}" ]]; then
    if ! "${PREFLIGHT_SCRIPT}"; then
        echo ""
        echo "  Preflight failed. Fix integration tokens in ${SPECTRA_HOME}/.env"
        echo "  Re-run: spectra-preflight --force"
        echo "  Or remove tokens you don't need from .env and try again."
        exit 1
    fi
fi

# ── Verify project ──
if [[ ! -d "${SPECTRA_DIR}" ]]; then
    echo "Error: No .spectra/ directory found. Run 'spectra-init' first."
    exit 1
fi

# ── Ensure directories ──
mkdir -p "${SIGNALS_DIR}" "${LOGS_DIR}"

# ── Cost ceiling from project.yaml or override ──
if [[ -z "$COST_CEILING" ]] && [[ -f "${SPECTRA_DIR}/project.yaml" ]]; then
    COST_CEILING=$(grep 'ceiling:' "${SPECTRA_DIR}/project.yaml" 2>/dev/null | grep -oP '[\d.]+' | head -1 || echo "50.00")
fi
COST_CEILING="${COST_CEILING:-50.00}"

# ── Project level ──
PROJECT_LEVEL="1"
if [[ -f "${SPECTRA_DIR}/project.yaml" ]]; then
    PROJECT_LEVEL=$(grep 'level:' "${SPECTRA_DIR}/project.yaml" 2>/dev/null | head -1 | grep -oP '\d+' || echo "1")
fi

# Force batch=1 for Level 0-2
if [[ "$PROJECT_LEVEL" -le 2 ]]; then
    MAX_BATCH_SIZE=1
fi

# Auto-enable risk-first for Level 2+
if [[ "$PROJECT_LEVEL" -ge 2 ]] && [[ "$RISK_FIRST" == false ]]; then
    RISK_FIRST=true
fi

# ══════════════════════════════════════════════════════════════
# UTILITY FUNCTIONS (carried from legacy)
# ══════════════════════════════════════════════════════════════

sed_inplace() {
    if sed --version >/dev/null 2>&1; then
        sed -i "$@"
    else
        sed -i '' "$@"
    fi
}

elapsed() {
    local now
    now=$(date +%s)
    local diff=$(( (now - START_TIME) + ELAPSED_OFFSET ))
    printf '%02d:%02d:%02d' $((diff/3600)) $(((diff%3600)/60)) $((diff%60))
}

elapsed_seconds() {
    local now
    now=$(date +%s)
    echo $(( (now - START_TIME) + ELAPSED_OFFSET ))
}

## Functions extracted to lib/loop-signals.sh:
## write_status(), write_batch_status(), signal_stuck(), write_signal(),
## write_progress(), signal_complete(), write_final_report()

validate_plan_contract() {
    if [[ ! -f "${SPECTRA_DIR}/plan.md" ]]; then
        echo "Error: No plan.md found. Cannot execute."
        return 1
    fi

    if [[ -x "${PLAN_VALIDATOR}" ]]; then
        if ! "${PLAN_VALIDATOR}" --file "${SPECTRA_DIR}/plan.md" --quiet; then
            echo "Error: plan.md failed schema validation."
            echo "  Fix .spectra/plan.md or regenerate with 'spectra-plan'."
            return 1
        fi
    fi

    return 0
}

## signal_complete(), write_final_report() — extracted to lib/loop-signals.sh

refresh_context() {
    local project_name level signs plan_status
    project_name=$(grep 'name:' "${SPECTRA_DIR}/project.yaml" 2>/dev/null | head -1 | sed 's/name: *//' || echo "unknown")
    level=$(grep 'level:' "${SPECTRA_DIR}/project.yaml" 2>/dev/null | head -1 | grep -oP '\d+' || echo "1")

    signs=""
    if [[ -f "${SPECTRA_DIR}/guardrails.md" ]]; then
        signs=$(grep -E "^### SIGN-|^> " "${SPECTRA_DIR}/guardrails.md" 2>/dev/null | head -20 || echo "None defined")
    fi

    plan_status=""
    if [[ -f "${SPECTRA_DIR}/plan.md" ]]; then
        plan_status=$(grep -E '^\- \[.\]' "${SPECTRA_DIR}/plan.md" 2>/dev/null | head -20 || echo "No tasks")
    fi

    cat > "${SPECTRA_DIR}/context.md" <<EOF
# SPECTRA Context (auto-generated, do not edit)

## SPECTRA Context
- Project: ${project_name}
- Level: ${level}
- Phase: execution
- Branch: ${BRANCH_NAME}

## Active Signs
${signs}

## Non-Goals
$(cat "${SPECTRA_DIR}/non-goals.md" 2>/dev/null || echo "None defined")

## Wiring Proof
All tasks require 5-check wiring proof before commit:
1. CLI paths — subprocess-level tests
2. Import invocation — no dead imports
3. Pipeline completeness — full chain tested
4. Error boundaries — clean messages, no tracebacks
5. Dependencies declared — all imports in requirements

## Evidence Chain
- Commits: feat(task-N) or fix(task-N)
- Reports: .spectra/logs/task-N-{build|verify|preflight}.md

## Plan Status
${plan_status}
EOF
}

## Functions extracted to lib/loop-retry.sh:
## propagate_signs(), generate_task_summary(), max_retries_for()

count_tasks() {
    local total completed stuck remaining
    total=$(grep -cE '^\- \[[ xX!]\] [0-9]{3}:' "${SPECTRA_DIR}/plan.md" 2>/dev/null | tr -dc '0-9' || true)
    total=${total:-0}
    completed=$(grep -cE '^\- \[[xX]\] [0-9]{3}:' "${SPECTRA_DIR}/plan.md" 2>/dev/null | tr -dc '0-9' || true)
    completed=${completed:-0}
    stuck=$(grep -cE '^\- \[!\] [0-9]{3}:' "${SPECTRA_DIR}/plan.md" 2>/dev/null | tr -dc '0-9' || true)
    stuck=${stuck:-0}
    if [[ "$total" -eq 0 ]]; then
        total=$(grep -c '^\- \[.\]' "${SPECTRA_DIR}/plan.md" 2>/dev/null | tr -dc '0-9' || true)
        total=${total:-0}
        completed=$(grep -c '^\- \[[xX]\]' "${SPECTRA_DIR}/plan.md" 2>/dev/null | tr -dc '0-9' || true)
        completed=${completed:-0}
        stuck=0
    fi
    remaining=$((total - completed - stuck))
    echo "${total} ${completed} ${remaining} ${stuck}"
}

# ══════════════════════════════════════════════════════════════
# v5.0 CORE: PLAN PARSER
# ══════════════════════════════════════════════════════════════

parse_plan() {
    local plan="${SPECTRA_DIR}/plan.md"

    if [[ ! -f "${plan}" ]]; then
        echo "Error: No plan.md found."
        return 1
    fi

    # Reset arrays
    TASK_IDS=()
    TASK_TITLES=()
    TASK_STATUS=()
    TASK_RISKS=()
    TASK_OWNS=()
    TASK_TOUCHES=()
    TASK_READS=()
    TASK_VERIFY=()
    TASK_MAX_ITER=()
    TASK_LINES=()
    TASK_DEPS=()

    if structured_plan_load; then
        case "${PLAN_PARSE_SOURCE:-unknown}" in
            plan_json)
                echo "  Parsed ${#TASK_IDS[@]} tasks from plan.json (typed helper fast path)"
                ;;
            plan_md)
                echo "  Parsed ${#TASK_IDS[@]} tasks from plan.md (typed helper)"
                ;;
            *)
                echo "  Parsed ${#TASK_IDS[@]} tasks from structured helper"
                ;;
        esac
        return 0
    fi

    echo "  Warning: typed helper plan load failed, falling back to legacy markdown parser"
    parse_plan_from_markdown
    echo "  Parsed ${#TASK_IDS[@]} tasks from plan.md (legacy fallback)"
    return 0
}

parse_plan_from_markdown() {
    local plan="${SPECTRA_DIR}/plan.md"
    local current_task="" current_idx=-1
    local line_num=0

    while IFS= read -r line; do
        line_num=$((line_num + 1))

        # Detect task section header: ## Task NNN: Title
        if [[ "$line" =~ ^##\ Task\ ([0-9]{3}):\ (.+)$ ]]; then
            current_task="${BASH_REMATCH[1]}"
            local title="${BASH_REMATCH[2]}"
            current_idx=${#TASK_IDS[@]}

            TASK_IDS+=("$current_task")
            TASK_TITLES+=("$title")
            TASK_STATUS+=("pending")  # default, updated below
            TASK_RISKS+=("medium")    # default
            TASK_OWNS+=("")
            TASK_TOUCHES+=("")
            TASK_READS+=("")
            TASK_VERIFY+=("")
            TASK_MAX_ITER+=("5")      # default
            TASK_LINES+=("0")         # updated when checkbox found
            TASK_DEPS+=("")
            continue
        fi

        # Skip if not inside a task section
        if [[ $current_idx -lt 0 ]]; then
            continue
        fi

        # Detect checkbox and status: - [x] NNN: or - [ ] NNN: or - [!] NNN:
        if [[ "$line" =~ ^-\ \[([xX!\ ])\]\ ${TASK_IDS[$current_idx]}: ]]; then
            local mark="${BASH_REMATCH[1]}"
            TASK_LINES[$current_idx]="$line_num"
            case "$mark" in
                x|X) TASK_STATUS[$current_idx]="complete" ;;
                '!') TASK_STATUS[$current_idx]="stuck" ;;
                ' ') TASK_STATUS[$current_idx]="pending" ;;
            esac
            continue
        fi

        # Parse Risk (case-insensitive: normalize to lowercase)
        if [[ "${line,,}" =~ ^-\ risk:\ *(high|medium|low) ]]; then
            TASK_RISKS[$current_idx]="${BASH_REMATCH[1]}"
            continue
        fi

        # Parse Verify command (between backticks)
        if [[ "$line" =~ ^-\ Verify:\ \`(.+)\`$ ]]; then
            TASK_VERIFY[$current_idx]="${BASH_REMATCH[1]}"
            continue
        fi

        # Parse Max-iterations (accept both hyphenated and unhyphenated)
        if [[ "$line" =~ ^-\ Max-iterations:\ *([0-9]+) ]] || [[ "$line" =~ ^-\ Max\ iterations:\ *([0-9]+) ]]; then
            TASK_MAX_ITER[$current_idx]="${BASH_REMATCH[1]}"
            continue
        fi

        # Parse File-ownership owns (bracket format, then bare fallback)
        if [[ "$line" =~ owns:\ *\[([^]]*)\] ]]; then
            TASK_OWNS[$current_idx]="${BASH_REMATCH[1]}"
            continue
        elif [[ "$line" =~ ^[[:space:]]*-\ owns:\ +(.+)$ ]] && [[ ! "$line" =~ \[ ]]; then
            TASK_OWNS[$current_idx]="${BASH_REMATCH[1]}"
            continue
        fi

        # Parse File-ownership touches (bracket format, then bare fallback)
        if [[ "$line" =~ touches:\ *\[([^]]*)\] ]]; then
            TASK_TOUCHES[$current_idx]="${BASH_REMATCH[1]}"
            continue
        elif [[ "$line" =~ ^[[:space:]]*-\ touches:\ +(.+)$ ]] && [[ ! "$line" =~ \[ ]]; then
            TASK_TOUCHES[$current_idx]="${BASH_REMATCH[1]}"
            continue
        fi

        # Parse File-ownership reads (bracket format, then bare fallback)
        if [[ "$line" =~ reads:\ *\[([^]]*)\] ]]; then
            TASK_READS[$current_idx]="${BASH_REMATCH[1]}"
            continue
        elif [[ "$line" =~ ^[[:space:]]*-\ reads:\ +(.+)$ ]] && [[ ! "$line" =~ \[ ]]; then
            TASK_READS[$current_idx]="${BASH_REMATCH[1]}"
            continue
        fi

        # Parse Dependencies line: - Dependencies: Task 001, Task 003 (or just 001, 003)
        if [[ "$line" =~ ^-\ Dependencies: ]]; then
            local dep_str="${line#*Dependencies:}"
            while [[ "$dep_str" =~ ([0-9]{3}) ]]; do
                local dep_id="${BASH_REMATCH[1]}"
                if [[ "$dep_id" != "${TASK_IDS[$current_idx]}" ]]; then
                    if [[ -n "${TASK_DEPS[$current_idx]}" ]]; then
                        TASK_DEPS[$current_idx]="${TASK_DEPS[$current_idx]},${dep_id}"
                    else
                        TASK_DEPS[$current_idx]="${dep_id}"
                    fi
                fi
                dep_str="${dep_str#*${BASH_REMATCH[1]}}"
            done
            continue
        fi

    done < "$plan"

    # ── Parse Dependency Graph section ──
    parse_dependencies
}

parse_dependencies() {
    local plan="${SPECTRA_DIR}/plan.md"
    local in_dep_graph=false

    while IFS= read -r line; do
        # Enter dependency graph section (accept both headers)
        if [[ "$line" == "## Dependency Graph" ]] || [[ "$line" == "## Parallelism Assessment" ]]; then
            in_dep_graph=true
            continue
        fi

        # Exit on next section (but not on the alternate header)
        if [[ "$in_dep_graph" == true ]] && [[ "$line" =~ ^## ]] && [[ "$line" != "## Dependency Graph" ]] && [[ "$line" != "## Parallelism Assessment" ]]; then
            break
        fi

        if [[ "$in_dep_graph" != true ]]; then
            continue
        fi

        # Normalize Unicode arrows to ASCII for consistent parsing
        local norm_line="${line//→/->}"

        # Parse chain notation: any line with 001 -> 002 (-> 003 ...) chains
        if [[ "$norm_line" =~ ([0-9]{3}(\ *-\>\ *[0-9]{3})+) ]]; then
            local chain="${BASH_REMATCH[1]}"
            # Split on arrow
            local -a chain_ids=()
            while [[ "$chain" =~ ([0-9]{3}) ]]; do
                chain_ids+=("${BASH_REMATCH[1]}")
                chain="${chain#*${BASH_REMATCH[1]}}"
            done

            # Build dependencies: each task depends on the previous
            for ((i=1; i<${#chain_ids[@]}; i++)); do
                local dep_id="${chain_ids[$((i-1))]}"
                local task_id="${chain_ids[$i]}"

                # Find index for task_id
                for ((j=0; j<${#TASK_IDS[@]}; j++)); do
                    if [[ "${TASK_IDS[$j]}" == "$task_id" ]]; then
                        if [[ -n "${TASK_DEPS[$j]}" ]]; then
                            TASK_DEPS[$j]="${TASK_DEPS[$j]},${dep_id}"
                        else
                            TASK_DEPS[$j]="$dep_id"
                        fi
                        break
                    fi
                done
            done
        fi

        # Parse "depends on all above"
        if [[ "$line" =~ Task\ ([0-9]{3}).*depends\ on\ all ]]; then
            local capstone="${BASH_REMATCH[1]}"
            for ((j=0; j<${#TASK_IDS[@]}; j++)); do
                if [[ "${TASK_IDS[$j]}" == "$capstone" ]]; then
                    # Depends on all other tasks
                    local all_deps=""
                    for ((k=0; k<${#TASK_IDS[@]}; k++)); do
                        if [[ "${TASK_IDS[$k]}" != "$capstone" ]]; then
                            all_deps="${all_deps:+${all_deps},}${TASK_IDS[$k]}"
                        fi
                    done
                    TASK_DEPS[$j]="$all_deps"
                    break
                fi
            done
        # Parse "Task NNN depends on NNN, NNN, NNN" (explicit list)
        elif [[ "$line" =~ Task\ ([0-9]{3}).*depends\ on\ ([0-9]{3}(,\ *[0-9]{3})*) ]]; then
            local target="${BASH_REMATCH[1]}"
            local dep_list_str="${BASH_REMATCH[2]}"
            # Find target index
            for ((j=0; j<${#TASK_IDS[@]}; j++)); do
                if [[ "${TASK_IDS[$j]}" == "$target" ]]; then
                    # Parse comma-separated deps
                    IFS=',' read -ra explicit_deps <<< "$dep_list_str"
                    for dep in "${explicit_deps[@]}"; do
                        dep=$(echo "$dep" | tr -d ' ')
                        if [[ -n "${TASK_DEPS[$j]}" ]]; then
                            TASK_DEPS[$j]="${TASK_DEPS[$j]},${dep}"
                        else
                            TASK_DEPS[$j]="${dep}"
                        fi
                    done
                    break
                fi
            done
        fi

    done < "$plan"
}

# ══════════════════════════════════════════════════════════════
# v5.0 CORE: NEXT BATCH SELECTOR
# ══════════════════════════════════════════════════════════════

# Returns space-separated indices of tasks ready to execute
next_batch() {
    local -a candidates=()

    # Step 1: Find pending tasks with all deps complete
    for ((i=0; i<${#TASK_IDS[@]}; i++)); do
        if [[ "${TASK_STATUS[$i]}" != "pending" ]]; then
            continue
        fi

        # Check all dependencies are complete
        local deps="${TASK_DEPS[$i]}"
        local deps_met=true
        if [[ -n "$deps" ]]; then
            IFS=',' read -ra dep_list <<< "$deps"
            for dep_id in "${dep_list[@]}"; do
                dep_id=$(echo "$dep_id" | tr -d ' ')
                local dep_found=false
                for ((j=0; j<${#TASK_IDS[@]}; j++)); do
                    if [[ "${TASK_IDS[$j]}" == "$dep_id" ]]; then
                        dep_found=true
                        if [[ "${TASK_STATUS[$j]}" != "complete" ]]; then
                            deps_met=false
                        fi
                        break
                    fi
                done
                if [[ "$dep_found" == false ]]; then
                    deps_met=false
                fi
                if [[ "$deps_met" == false ]]; then break; fi
            done
        fi

        if [[ "$deps_met" == true ]]; then
            candidates+=("$i")
        fi
    done

    if [[ ${#candidates[@]} -eq 0 ]]; then
        echo ""
        return
    fi

    # Step 2: Sort by risk if risk-first enabled (high > medium > low)
    if [[ "$RISK_FIRST" == true ]]; then
        local -a high=() medium=() low=()
        for idx in "${candidates[@]}"; do
            case "${TASK_RISKS[$idx]}" in
                high)   high+=("$idx") ;;
                medium) medium+=("$idx") ;;
                low)    low+=("$idx") ;;
                *)      medium+=("$idx") ;;
            esac
        done
        candidates=("${high[@]+"${high[@]}"}" "${medium[@]+"${medium[@]}"}" "${low[@]+"${low[@]}"}")
    fi

    # Step 3: Select batch respecting file ownership conflicts
    local -a batch=()
    local -a batch_files=()  # all owned/touched files in current batch

    for idx in "${candidates[@]}"; do
        if [[ ${#batch[@]} -ge $MAX_BATCH_SIZE ]]; then
            break
        fi

        # Check for file ownership conflicts with existing batch
        local owns="${TASK_OWNS[$idx]}"
        local touches="${TASK_TOUCHES[$idx]}"
        local all_files="${owns}${owns:+,}${touches}"
        local conflict=false

        if [[ -n "$all_files" ]] && [[ ${#batch_files[@]} -gt 0 ]]; then
            IFS=',' read -ra new_files <<< "$all_files"
            for new_file in "${new_files[@]}"; do
                new_file=$(echo "$new_file" | tr -d ' ')
                [[ -z "$new_file" ]] && continue
                for existing_file in "${batch_files[@]}"; do
                    if [[ "$new_file" == "$existing_file" ]]; then
                        conflict=true
                        break 2
                    fi
                done
            done
        fi

        if [[ "$conflict" == false ]]; then
            batch+=("$idx")
            # Add this task's files to the batch file list
            if [[ -n "$all_files" ]]; then
                IFS=',' read -ra new_files <<< "$all_files"
                for f in "${new_files[@]}"; do
                    f=$(echo "$f" | tr -d ' ')
                    [[ -n "$f" ]] && batch_files+=("$f")
                done
            fi
        fi
    done

    echo "${batch[*]}"
}

# ══════════════════════════════════════════════════════════════
# v5.0 CORE: CHECKPOINT SYSTEM
# ══════════════════════════════════════════════════════════════

## Functions extracted to lib/loop-checkpoint.sh:
## write_checkpoint(), restore_checkpoint(),
## compute_plan_structure_checksum(), verify_plan_checksum()

# ══════════════════════════════════════════════════════════════
# BRANCH ISOLATION (delegated to lib/loop-git.sh)
# ══════════════════════════════════════════════════════════════

# SPECTRA used to write its context over the project's own file
if head -1 CLAUDE.md 2>/dev/null | grep -q 'SPECTRA Context (auto-generated'; then
    echo "  Note: CLAUDE.md was generated by an older SPECTRA and is no longer updated."
    echo "        Restore your own version from git, or delete it."
fi

if [[ "$DRY_RUN" == true ]] || [[ "$PLAN_ONLY" == true ]]; then
    setup_branch || exit 1
else
    rm -f "${SIGNALS_DIR}/COMPLETE"  # an earlier run's success says nothing about this one
    require_clean_checkout || exit 1
    candidate_recover || exit 1  # before a new branch can start from it
    setup_branch || exit 1
    candidate_recover || exit 1
    # --fresh builds everything again
    [[ "${FRESH_BRANCH:-false}" == false ]] || rm -f "${SIGNALS_DIR}/VERIFIED" "${CHECKPOINT_FILE}"
fi

# ══════════════════════════════════════════════════════════════
# PHASE 1: PLANNING (if not skipped)
# ══════════════════════════════════════════════════════════════

# A review counts for the files as they were when it started
finish_plan_review() {
    if [[ $PLAN_REVIEW_EXIT -ne 0 ]]; then
        record_plan_review "failed"
        signal_stuck "The plan reviewer failed (exit ${PLAN_REVIEW_EXIT}), so its verdict does not count. See ${SIGNALS_DIR}/plan-review.md"
    elif [[ "$(compute_review_checksum)" != "$REVIEWED_CHECKSUM" ]]; then
        record_plan_review "changed"
        signal_stuck "The planning files changed while they were being reviewed. Check them and run again for a new review."
    fi
    record_plan_review "$REVIEWED_CHECKSUM"
}

PLAN_STATE=$(plan_review_state)
# A plan that was reviewed and then changed is reviewed again, whatever the flags
if [[ "$SKIP_PLANNING" == true ]] && [[ "$PLAN_STATE" != rejected && "$PLAN_STATE" != unknown ]]; then
    PLAN_STATE="skipped"
fi

if [[ "$PLAN_STATE" == "rejected" ]]; then
    if [[ "$DRY_RUN" == true ]]; then
        echo "  [DRY RUN] This plan was rejected in review; a real run would stop here."
    else
        signal_stuck "The reviewer rejected this plan and it has not changed since. See ${SIGNALS_DIR}/plan-review.md. Edit .spectra/plan.md, or delete plan-review.md to have a new plan written."
    fi
elif [[ "$PLAN_STATE" == "none" || "$PLAN_STATE" == "unknown" ]]; then
    echo ""
    echo "  Phase 1: Planning"
    echo "  ────────────────────────────────────"

    if [[ "$DRY_RUN" == true ]]; then
        [[ "$PLAN_STATE" == "unknown" ]] || echo "  [DRY RUN] Would spawn: spectra-planner (Opus)"
        echo "  [DRY RUN] Would spawn: spectra-reviewer (Sonnet)"
    else
        PLAN_GENERATOR="${SPECTRA_HOME}/bin/spectra-plan.sh"
        PLAN_GEN_EXIT=0
        if [[ "$PLAN_STATE" == "unknown" ]]; then
            echo "  The plan on disk has no valid review (it changed, or the review was unclear). Reviewing it as it is."
        else
            echo "  Delegating to spectra-plan.sh (handles planner invocation, validation, plan.json)..."
            set +e
            "${PLAN_GENERATOR}" --skip-discovery 2>&1 | tee "${LOGS_DIR}/planning.log"
            PLAN_GEN_EXIT=$?
            set -e
        fi

        if [[ ${PLAN_GEN_EXIT} -ne 0 ]]; then
            signal_stuck "Plan generation failed (spectra-plan.sh exit ${PLAN_GEN_EXIT}). Check ${LOGS_DIR}/planning.log"
        fi

        if [[ ! -f "${SPECTRA_DIR}/plan.md" ]]; then
            signal_stuck "Plan generation completed but .spectra/plan.md not found. Check ${LOGS_DIR}/planning.log"
        fi

        echo "  Spawning spectra-reviewer (Sonnet) for plan validation..."
        REVIEWED_CHECKSUM=$(compute_review_checksum)
        PLAN_REVIEW_EXIT=0
        "${SPECTRA_HOME}/bin/spectra-agent-run.sh" spectra-reviewer -p --permission-mode plan --fallback-model haiku \
            --append-system-prompt "${VERDICT_SYSTEM_PROMPT}" \
            "Review all planning artifacts in .spectra/ (constitution.md, plan.md, prd.md if present). Output your verdict following the exact format in your instructions. Include a 'Verdict:' line (APPROVED, APPROVED_WITH_WARNINGS, or REJECTED)." \
            2>&1 | tee "${LOGS_DIR}/plan-review.log" "${SIGNALS_DIR}/plan-review.md" || PLAN_REVIEW_EXIT=$?
        finish_plan_review

        if [[ -f "${SIGNALS_DIR}/plan-review.md" ]]; then
            VERDICT=$(extract_verdict "${SIGNALS_DIR}/plan-review.md" "verdict" APPROVED APPROVED_WITH_WARNINGS REJECTED)
            [[ -z "$VERDICT" ]] && VERDICT="UNKNOWN"
            echo "  Plan review verdict: ${VERDICT}"

            case "$VERDICT" in
                APPROVED)
                    echo "  Plan approved. Proceeding to execution."
                    ;;
                APPROVED_WITH_WARNINGS)
                    echo "  Plan approved with warnings."
                    # Phase 9: Dedup warnings before appending to guardrails
                    while IFS= read -r warning_line; do
                        if guardrails_dedup_check "${warning_line}" "${SPECTRA_DIR}/guardrails.md"; then
                            echo "${warning_line}" >> "${SPECTRA_DIR}/guardrails.md"
                        else
                            echo "  Skipped duplicate warning: ${warning_line:0:60}..."
                        fi
                    done < <(sed -n '/### Warnings/,/### /p' "${SIGNALS_DIR}/plan-review.md" | grep '^\-' 2>/dev/null || true)
                    ;;
                REJECTED)
                    if [[ "$PLAN_STATE" == "unknown" ]]; then
                        # Someone may have edited this plan by hand: never overwrite it
                        signal_stuck "Plan rejected. See ${SIGNALS_DIR}/plan-review.md, edit .spectra/plan.md and run again."
                    fi
                    echo "  Plan rejected. Regenerating via spectra-plan.sh (ONE revision attempt)..."
                    set +e
                    "${PLAN_GENERATOR}" --skip-discovery 2>&1 | tee "${LOGS_DIR}/planning-revision.log"
                    REVISION_EXIT=$?
                    set -e

                    if [[ ${REVISION_EXIT} -ne 0 ]]; then
                        signal_stuck "Plan revision failed (spectra-plan.sh exit ${REVISION_EXIT}). Check ${LOGS_DIR}/planning-revision.log"
                    fi

                    rm -f "${SIGNALS_DIR}/plan-review.md"
                    REVIEWED_CHECKSUM=$(compute_review_checksum)
                    PLAN_REVIEW_EXIT=0
                    "${SPECTRA_HOME}/bin/spectra-agent-run.sh" spectra-reviewer -p --permission-mode plan --fallback-model haiku \
                        --append-system-prompt "${VERDICT_SYSTEM_PROMPT}" \
                        "Re-review the revised planning artifacts in .spectra/. This is the second review. Output your verdict with a 'Verdict:' line." \
                        2>&1 | tee "${LOGS_DIR}/plan-re-review.log" "${SIGNALS_DIR}/plan-review.md" || PLAN_REVIEW_EXIT=$?
                    finish_plan_review

                    RE_VERDICT=$(extract_verdict "${SIGNALS_DIR}/plan-review.md" "verdict" APPROVED APPROVED_WITH_WARNINGS REJECTED)
                    [[ -z "$RE_VERDICT" ]] && RE_VERDICT="UNKNOWN"
                    if [[ "$RE_VERDICT" == "REJECTED" ]] || [[ "$RE_VERDICT" == "UNKNOWN" ]]; then
                        signal_stuck "Plan rejected twice. Human must revise planning artifacts."
                    fi
                    echo "  Revised plan approved (${RE_VERDICT}). Proceeding."
                    ;;
                *)
                    signal_stuck "Plan review returned unknown verdict: ${VERDICT}"
                    ;;
            esac
        else
            signal_stuck "No plan-review.md generated. Reviewer may have failed silently. Check ${LOGS_DIR}/plan-review.log"
        fi
    fi

fi

if [[ "$PLAN_ONLY" == true ]]; then
    echo "  --plan-only flag set. Exiting after planning phase."
    exit 0
fi

# ══════════════════════════════════════════════════════════════
# PRE-EXECUTION CHECKS
# ══════════════════════════════════════════════════════════════

# ── Phase 10: Self-heal brownfield projects (skip in dry-run) ──
if [[ "$DRY_RUN" == false ]] && [[ ! -f "${SPECTRA_DIR}/lessons-active.md" ]]; then
    echo "  Pre-Phase10 project detected — running non-destructive upgrade..."
    project_name_upgrade=$(grep 'name:' "${SPECTRA_DIR}/project.yaml" 2>/dev/null | head -1 | sed 's/name: *//' || basename "$(pwd)")
    spectra_upgrade_project "${SPECTRA_DIR}" "${project_name_upgrade}" 2>/dev/null || true
fi

if ! validate_plan_contract; then
    exit 1
fi

if [[ -f "${SIGNALS_DIR}/STUCK" ]]; then
    echo "  STUCK signal found from previous run. Clear .spectra/signals/STUCK to continue."
    exit 1
fi

# ── RECONCILE signal check (before parse_plan so re-planning updates disk plan first) ──
if [[ -f "${SIGNALS_DIR}/RECONCILE" ]]; then
    RECONCILE_MSG=$(cat "${SIGNALS_DIR}/RECONCILE" 2>/dev/null || echo "Assessment drift detected")
    echo ""
    echo "  RECONCILE signal: ${RECONCILE_MSG}"
    echo ""
    if [[ -t 0 ]]; then
        # Interactive mode — ask user
        read -r -p "  Re-run assessment to reconcile? [y/N] " RECONCILE_ANSWER
        if [[ "${RECONCILE_ANSWER}" =~ ^[Yy] ]]; then
            echo "  Re-running assessment..."
            "${SPECTRA_HOME}/bin/spectra-assess.sh" || true
            echo "  Re-running planning..."
            "${SPECTRA_HOME}/bin/spectra-plan.sh" --level "${PROJECT_LEVEL}" || {
                echo "  ERROR: Re-planning failed after reconciliation."
                exit 1
            }
        fi
    else
        # Non-interactive — FAIL: RECONCILE requires operator decision
        echo "" >&2
        echo "FAIL: RECONCILE signal detected in non-interactive mode." >&2
        echo "  Assessment drift: plan parameters diverge from assessment.yaml." >&2
        echo "" >&2
        echo "  Next steps:" >&2
        echo "    1. Run 'spectra-loop' interactively to review and decide, or" >&2
        echo "    2. Run 'spectra-assess' to regenerate assessment.yaml, then re-plan, or" >&2
        echo "    3. Remove ${SIGNALS_DIR}/RECONCILE if drift is acceptable." >&2
        rm -f "${SIGNALS_DIR}/RECONCILE"
        exit 1
    fi
    rm -f "${SIGNALS_DIR}/RECONCILE"
fi

# ── Parse plan into arrays ──
echo ""
echo "  Parsing plan.md..."
parse_plan

# ── Plan checksum lock (functions in lib/loop-checkpoint.sh) ──
PLAN_CHECKSUM=""

if [[ -f "${SPECTRA_DIR}/plan.md" ]]; then
    PLAN_CHECKSUM=$(compute_plan_structure_checksum)
fi

# ── Initialize per-task tracking arrays ──
declare -a RETRY_COUNTS=()
declare -a FAILURE_TYPES=()
declare -a TASK_FAILURE_HISTORY=()  # per-task: comma-separated failure types seen
for ((i=0; i<${#TASK_IDS[@]}; i++)); do
    RETRY_COUNTS+=("0")
    FAILURE_TYPES+=("")
    TASK_FAILURE_HISTORY+=("")
done

# ── Resume from checkpoint if requested ──
if [[ "$RESUME" == true ]]; then
    restore_checkpoint || true
fi

# One builder per worktree, or one at a time in the checkout. Outside git there
# are no commits to mix up, so independent tasks still share the folder.
ISOLATE_BUILDS=false
RUN_TIP=""
if [[ "$DRY_RUN" == false ]]; then
    WORKTREE_EXIT=0
    worktree_usable || WORKTREE_EXIT=$?
    case $WORKTREE_EXIT in
        0) ISOLATE_BUILDS=true
           RUN_TIP=$(git rev-parse HEAD)
           if ! inputs_prepare; then
               echo "  Not started: the project's dependencies could not be copied for the builders."
               exit 1
           fi ;;
        2) exit 1 ;;
        *) ! git rev-parse --is-inside-work-tree >/dev/null 2>&1 || MAX_BATCH_SIZE=1 ;;
    esac
fi

# ── A ticked box is not evidence ──
# Every task counted as done was verified by the loop and still holds, or was
# accepted by the user in .spectra/accepted-tasks.
if [[ "$DRY_RUN" == false ]]; then
    if [[ "${FRESH_BRANCH:-false}" == true ]]; then
        for ((i=0; i<${#TASK_IDS[@]}; i++)); do
            ! task_accepted "${TASK_IDS[$i]}" || continue
            TASK_STATUS[$i]="pending"
            structured_plan_set_status "${TASK_IDS[$i]}" "pending"
        done
    fi
    recheck_completed || exit 1
    # Resuming after a stop means the cause was dealt with: try stuck tasks again
    if [[ "$RESUME" == true ]]; then
        for ((i=0; i<${#TASK_IDS[@]}; i++)); do
            [[ "${TASK_STATUS[$i]}" != complete ]] || continue
            if [[ "${TASK_STATUS[$i]}" == stuck ]]; then
                echo "  Retrying Task ${TASK_IDS[$i]}, which was stuck"
                TASK_STATUS[$i]="pending"
                RETRY_COUNTS[$i]=0
                FAILURE_TYPES[$i]=""
            fi
            structured_plan_set_status "${TASK_IDS[$i]}" "pending"
        done
    fi
fi

# Write initial signals (skip in dry-run to avoid disk pollution)
if [[ "$DRY_RUN" == false ]]; then
    write_signal "PHASE" "executing"
    write_signal "AGENT" "spectra-loop-v5"
    write_progress
fi

# ── Display banner ──
read TOTAL DONE REMAINING STUCK_COUNT <<< "$(count_tasks)"
echo ""
echo "  SPECTRA v5.5 Execution Loop"
echo "  ────────────────────────────────────"
echo "  Tasks:        ${DONE}/${TOTAL} complete (${REMAINING} remaining, ${STUCK_COUNT} stuck)"
echo "  Agent Billing: Claude subscription (prepaid quota)"
echo "  Legacy Budget: \$${COST_CEILING} (informational; not enforced)"
echo "  Branch:       ${BRANCH_NAME}"
echo "  Level:        ${PROJECT_LEVEL}"
echo "  Max Batch:    ${MAX_BATCH_SIZE}"
echo "  Risk First:   ${RISK_FIRST}"
echo "  Dry Run:      ${DRY_RUN}"
echo "  Resume:       ${RESUME}"
echo ""

# ── Install pre-commit hook (delegated to lib/loop-git.sh) ──
install_precommit_hook

# Generate the initial context file (skip in dry-run)
if [[ "$DRY_RUN" == false ]]; then
    refresh_context
fi

# ══════════════════════════════════════════════════════════════
# PHASE 3: MAIN EXECUTION LOOP
# ══════════════════════════════════════════════════════════════

# The branch can't be put back as it was: stop, and leave everything in place.
stop_with_candidate() { # task id, what is different
    write_checkpoint
    signal_stuck "Task $1 was being verified and something else changed the project. Nothing was undone. $2 An unverified commit may be on ${BRANCH_NAME}: see ${SIGNALS_DIR}/CANDIDATE. Commit or stash your changes, delete STUCK and use --resume."
}

# Take an unverified task back off the branch.
reject_candidate() { # task id
    local why
    [[ "$CANDIDATE_OPEN" == true ]] || return 0
    CANDIDATE_OPEN=false
    why=$(candidate_reject "$1" 2>&1) || stop_with_candidate "$1" "$why"
}

LOOP_COUNT=0
while [[ $LOOP_COUNT -lt $MAX_TASKS ]]; do
    LOOP_COUNT=$((LOOP_COUNT + 1))

    # Get next batch of independent tasks
    BATCH_STR=$(next_batch)
    if [[ -z "$BATCH_STR" ]]; then
        read _TOTAL _DONE _REMAINING _STUCK <<< "$(count_tasks)"
        if [[ $_REMAINING -gt 0 ]]; then
            if [[ "$DRY_RUN" == false ]]; then
                signal_stuck "Dependency deadlock: ${_REMAINING} task(s) remain but none are ready. Check Dependency Graph and task statuses."
            else
                echo "  [DRY RUN] Dependency deadlock detected: ${_REMAINING} task(s) remain but none are ready."
            fi
        fi
        echo "  No more tasks ready to execute."
        break
    fi

    read -ra BATCH <<< "$BATCH_STR"
    local_batch_size=${#BATCH[@]}

    # Verify plan.md hasn't been tampered with before executing batch
    if [[ "$DRY_RUN" == false ]]; then
        if ! verify_plan_checksum; then
            signal_stuck "Plan checksum lock violation — plan.md modified during execution"
            break
        fi
    fi

    # Describe the batch
    batch_desc=""
    for idx in "${BATCH[@]}"; do
        batch_desc="${batch_desc:+${batch_desc}, }Task ${TASK_IDS[$idx]}"
    done

    echo ""
    echo "  Batch ${LOOP_COUNT}: [${batch_desc}] (${local_batch_size} task(s))"
    echo "  ────────────────────────────────────"

    # ── Step 0: Inject active lessons (Phase 10 — live feed before each batch, skip in dry-run) ──
    if [[ "$DRY_RUN" == false ]]; then
        project_name_p10=$(grep 'name:' "${SPECTRA_DIR}/project.yaml" 2>/dev/null | head -1 | sed 's/name: *//' || basename "$(pwd)")
        inject_active_lessons "${project_name_p10}" "${SPECTRA_DIR}" 2>/dev/null || true
    fi

    # ── Step A: Pre-flight audit for each task in batch ──
    echo "  Pre-flight audit..."
    if [[ "$DRY_RUN" == false ]]; then
        audit_pids=()
        for idx in "${BATCH[@]}"; do
            task_id="${TASK_IDS[$idx]}"
            write_batch_status "${batch_desc}" "auditor"

            "${SPECTRA_HOME}/bin/spectra-agent-run.sh" spectra-auditor -p --permission-mode plan --fallback-model sonnet \
                "$(preflight_prompt "$task_id")" \
                2>&1 | tee "${LOGS_DIR}/task-${task_id}-preflight.log" "${LOGS_DIR}/task-${task_id}-preflight.md" &
            audit_pids+=($!)
        done

        # Wait for all audits (cheap Haiku, can be parallel)
        for pid in "${audit_pids[@]}"; do
            wait "$pid" 2>/dev/null || true
        done
    else
        for idx in "${BATCH[@]}"; do
            echo "    [DRY RUN] Would audit Task ${TASK_IDS[$idx]}"
        done
    fi

    # ── Step B: Parallel build ──
    if [[ "$DRY_RUN" == false ]]; then
        write_batch_status "${batch_desc}" "builder"
    fi
    echo "  Building..."

    # Set retry counts for iteration tracking
    for idx in "${BATCH[@]}"; do
        if [[ "${RETRY_COUNTS[$idx]}" -eq 0 ]]; then
            RETRY_COUNTS[$idx]=1
        fi
    done

    BATCH_START_TIME=$(date +%s)
    set +e
    parallel_build "${BATCH[@]}"
    set -e
    BATCH_END_TIME=$(date +%s)
    BATCH_ELAPSED=$((BATCH_END_TIME - BATCH_START_TIME))

    if [[ "$DRY_RUN" == true ]]; then
        echo "  [DRY RUN] All builds in batch would complete"
        # In dry run, mark in-memory only (no disk writes)
        for idx in "${BATCH[@]}"; do
            TASK_STATUS[$idx]="complete"
            PASS_HISTORY="${PASS_HISTORY:+${PASS_HISTORY}, }Task ${TASK_IDS[$idx]}: PASS (dry-run)"
        done
        continue
    fi

    # Check for infra failures before proceeding to verification
    INFRA_FAILED=false
    for idx in "${BATCH[@]}"; do
        task_id="${TASK_IDS[$idx]}"
        if [[ -f "${SIGNALS_DIR}/INFRA_FAIL_${task_id}" ]]; then
            echo "  Task ${task_id}: INFRA_FAILURE — builder had CLI/infra error, skipping verification"
            TASK_STATUS[$idx]="stuck"
            task_line="${TASK_LINES[$idx]}"
            if [[ "$task_line" -gt 0 ]]; then
                structured_plan_set_status "${TASK_IDS[$idx]}" "stuck"
            fi
            rm -f "${SIGNALS_DIR}/INFRA_FAIL_${task_id}"
            INFRA_FAILED=true
        fi
    done
    if [[ "$INFRA_FAILED" == true ]]; then
        write_checkpoint
        signal_stuck "Infrastructure failure detected: one or more builders hit CLI errors. Check build logs in ${LOGS_DIR}/"
    fi

    # Bogus run detection — suspiciously fast batch
    MIN_EXPECTED=$((local_batch_size * 30))
    if [[ "$BATCH_ELAPSED" -lt "$MIN_EXPECTED" ]]; then
        echo ""
        echo "  WARNING: Batch completed in ${BATCH_ELAPSED}s (expected >=${MIN_EXPECTED}s for ${local_batch_size} task(s))"
        echo "  This may indicate builders failed silently (bad CLI flags, empty runs)."
        echo "  Check build logs: ${LOGS_DIR}/task-*-build.log"
        echo "  WARNING" > "${SIGNALS_DIR}/BOGUS_RUN_WARNING"
    fi

    # Check for STUCK from builders — try Party Mode recovery first
    if [[ -f "${SIGNALS_DIR}/STUCK" ]]; then
        # Use batch description for attribution (task_id may be stale from prior iteration)
        if ! handle_stuck "batch-${batch_desc}"; then
            signal_stuck "Builder raised STUCK during batch [${batch_desc}]: $(head -5 "${SIGNALS_DIR}/STUCK")" "yes"
        else
            echo "  Recovery plan generated. Retrying..."
            rm -f "${SIGNALS_DIR}/STUCK"
        fi
    fi

    # ── Step C: Sequential verification for each task in batch ──
    echo "  Verifying (sequential)..."
    for idx in "${BATCH[@]}"; do
        task_id="${TASK_IDS[$idx]}"
        task_title="${TASK_TITLES[$idx]}"
        iteration="${RETRY_COUNTS[$idx]}"
        max_iter="${TASK_MAX_ITER[$idx]}"

        write_status "${task_id}" "${task_title}" "${iteration}" "${max_iter}" "verifier" "${PASS_HISTORY}"

        # Full verification on every task (Phase 3: no graduated mode)
        verify_depth="full"

        echo "    Verifying Task ${task_id} (${verify_depth})..."
        VERIFY_START=$(date +%s)
        # ── Put the attempt on the branch; it stays there only if it passes ──
        CANDIDATE_OPEN=false
        if [[ "$ISOLATE_BUILDS" == true ]] && [[ ! -f "${SIGNALS_DIR}/ATTEMPT_FAILED_${task_id}" ]]; then
            CANDIDATE_EXIT=0
            candidate_commit "$task_id" "$task_title" || CANDIDATE_EXIT=$?
            case $CANDIDATE_EXIT in
                0) CANDIDATE_OPEN=true ;;
                2) stop_with_candidate "$task_id" "$CANDIDATE_WHY" ;;
            esac
        fi

        if [[ -f "${SIGNALS_DIR}/ATTEMPT_FAILED_${task_id}" ]]; then
            attempt_failure_report "$task_id" \
                | tee "${LOGS_DIR}/task-${task_id}-verify.log" "${LOGS_DIR}/task-${task_id}-verify.md"
            rm -f "${SIGNALS_DIR}/ATTEMPT_FAILED_${task_id}"
            RESULT="FAIL"
        else
            # The verifier works in its own copy of the commit too
            VERIFY_DIR="."
            WORKTREE_ENV=("PATH=${PATH}")
            if [[ "$ISOLATE_BUILDS" == true ]]; then
                if ! worktree_discard "${task_id}-verify" || ! worktree_create "${task_id}-verify"; then
                    reject_candidate "$task_id"
                    write_checkpoint
                    signal_stuck "No worktree could be created for the verifier of Task ${task_id}."
                fi
                VERIFY_DIR=$(worktree_workdir "${task_id}-verify")
                worktree_env "${VERIFY_DIR%/}"
            fi
            # A usage limit, a crash or rambling output is not a verdict. Ask once more.
            for verify_try in 1 2; do
                set +e
                env -C "$VERIFY_DIR" "${WORKTREE_ENV[@]}" \
                    "${SPECTRA_HOME}/bin/spectra-agent-run.sh" spectra-verifier -p --permission-mode bypassPermissions \
                    --fallback-model sonnet \
                    --append-system-prompt "${VERDICT_SYSTEM_PROMPT}" \
                    "$(verify_prompt "$idx" "$verify_depth")" \
                    2>&1 | tee "${LOGS_DIR}/task-${task_id}-verify.log" "${LOGS_DIR}/task-${task_id}-verify.md"
                VERIFY_EXIT=${PIPESTATUS[0]}
                set -e

                # extract_verdict tries JSON trailer first, then an explicit "Result:" line.
                RESULT=$(extract_verdict "${LOGS_DIR}/task-${task_id}-verify.md" "result" PASS FAIL)
                if [[ "$RESULT" == "PASS" ]] && [[ $VERIFY_EXIT -ne 0 ]]; then
                    RESULT=""
                fi
                [[ -z "$RESULT" ]] || break
                echo "    No clear verdict from the verifier (attempt ${verify_try} of 2, exit ${VERIFY_EXIT})"
            done
            if [[ "$ISOLATE_BUILDS" == true ]]; then
                if [[ -d "${VERIFY_DIR%/}/.claude/agent-memory" ]]; then
                    mkdir -p .claude/agent-memory
                    cp -a "${VERIFY_DIR%/}/.claude/agent-memory/." .claude/agent-memory/ || true
                fi
                worktree_discard "${task_id}-verify" || true
            fi
        fi

        if [[ -z "$RESULT" ]]; then
            reject_candidate "$task_id"
            write_checkpoint
            signal_stuck "The verifier gave no clear PASS or FAIL for Task ${task_id}, so it was not marked complete. See ${LOGS_DIR}/task-${task_id}-verify.log"
        fi

        # ── Step D: The task's own Verify command and the test suite overrule a PASS ──
        if [[ "$RESULT" == "PASS" ]]; then
            # The command that runs must be the one that was approved
            if ! verify_plan_checksum; then
                reject_candidate "$task_id"
                write_checkpoint
                signal_stuck "plan.md was changed while Task ${task_id} was being built or verified"
            fi
            echo "    Running the Verify command and test suite for Task ${task_id}..."
            if ! run_task_checks "$task_id"; then
                RESULT="FAIL"
                echo "    Verifier said PASS, but the checks failed (see ${LOGS_DIR}/task-${task_id}-checks.log)"
            elif ! verify_plan_checksum || [[ "$CHECKED_DIGEST" != "$(task_digest "$task_id")" ]]; then
                reject_candidate "$task_id"
                write_checkpoint
                signal_stuck "plan.md was changed while the checks of Task ${task_id} were running"
            fi
        fi
        VERIFY_ELAPSED=$(( $(date +%s) - VERIFY_START ))

        FAILURE_TYPE=$(extract_verdict "${LOGS_DIR}/task-${task_id}-verify.md" "failure_type" \
            test_failure missing_dependency wiring_gap architecture_mismatch ambiguous_spec external_blocker)

        if [[ "${RESULT^^}" == "PASS" ]]; then
            # ── Wiring gate (delegated to lib/loop-wiring.sh) ──
            # When the verifier agent says PASS, wiring assertion failures are
            # logged as warnings but do NOT override the verdict. The verifier
            # already performs its own wiring proof (step 4 of 4-step audit).
            # Rigid grep assertions can't understand valid naming choices
            # (e.g., _get_sales vs _get_mike) — the verifier has full context.
            set +e
            run_wiring_gate "$task_id"
            WIRING_RESULT=$?
            set -e
            if [[ $WIRING_RESULT -ne 0 ]]; then
                echo "    WARNING: Wiring assertions had failures (see ${LOGS_DIR}/task-${task_id}-wiring.log)"
                echo "    Verifier verdict (PASS) is authoritative — proceeding."
            fi
        fi

        # ── The work that passed must be what is committed ──
        if [[ "${RESULT^^}" == "PASS" ]]; then
            if [[ "$CANDIDATE_OPEN" == true ]]; then
                if ! CANDIDATE_WHY=$(candidate_intact); then
                    stop_with_candidate "$task_id" "$CANDIDATE_WHY"
                fi
            elif ! COMMIT_OUTPUT=$(commit_task "${task_id}" "${task_title}" 2>&1); then
                RESULT="FAIL"
                FAILURE_TYPE="test_failure"
                echo "    The work passed, but git did not accept the commit"
                printf '## Verification Report — Task %s\n- **Result:** FAIL\n- **Failure Type:** test_failure\n\nThe work passed, but git did not accept the commit:\n\n%s\n' \
                    "$task_id" "$(tail -40 <<< "$COMMIT_OUTPUT")" > "${LOGS_DIR}/task-${task_id}-verify.md"
            fi
        fi

        if [[ "${RESULT^^}" == "PASS" ]]; then
            # ── PASS (verifier, checks and commit) ──
            # The record comes first; the checkpoint and the tick follow from it
            if ! record_verified "$task_id" "$CHECKED_DIGEST"; then
                reject_candidate "$task_id"
                write_checkpoint
                signal_stuck "Task ${task_id} passed, but ${SIGNALS_DIR}/VERIFIED could not be written."
            fi
            echo "    Task ${task_id} PASSED (iteration ${iteration})"
            TASK_STATUS[$idx]="complete"

            # Update plan.md checkbox
            task_line="${TASK_LINES[$idx]}"
            if [[ "$task_line" -gt 0 ]]; then
                structured_plan_set_status "${TASK_IDS[$idx]}" "complete"
            fi

            # Update pass history
            if [[ "$iteration" -eq 1 ]]; then
                PASS_HISTORY="${PASS_HISTORY:+${PASS_HISTORY}, }Task ${task_id}: PASS"
            else
                PASS_HISTORY="${PASS_HISTORY:+${PASS_HISTORY}, }Task ${task_id}: FAIL->PASS"
            fi

            write_checkpoint
            [[ "$CANDIDATE_OPEN" == false ]] || candidate_accept "$task_id"

            generate_task_summary "${task_id}" "${task_title}" "PASS" "${iteration}"

            # Record metric (Phase F)
            record_task_metric "${task_id}" "PASS" "${iteration}" "" \
                "${BATCH_ELAPSED:-0}" "${VERIFY_ELAPSED:-0}" 2>/dev/null || true
        else
            # ── FAIL ──
            reject_candidate "$task_id"

            # Use oracle to classify if verifier didn't provide type
            if [[ -z "$FAILURE_TYPE" ]] || [[ "$FAILURE_TYPE" == "UNKNOWN" ]]; then
                echo "    Oracle classifying failure for Task ${task_id}..."
                FAILURE_TYPE=$(oracle_classify "$task_id")
            fi

            echo "    Task ${task_id} FAILED (iteration ${iteration}, type: ${FAILURE_TYPE:-unknown})"
            FAILURE_TYPES[$idx]="$FAILURE_TYPE"

            # Track failure history for compound failure detection
            if [[ -n "$FAILURE_TYPE" ]]; then
                if [[ -n "${TASK_FAILURE_HISTORY[$idx]}" ]]; then
                    TASK_FAILURE_HISTORY[$idx]="${TASK_FAILURE_HISTORY[$idx]},${FAILURE_TYPE}"
                else
                    TASK_FAILURE_HISTORY[$idx]="$FAILURE_TYPE"
                fi
            fi

            # Compound failure check: 2 different failure types = STUCK
            if [[ -n "${TASK_FAILURE_HISTORY[$idx]}" ]]; then
                unique_count=0
                unique_count=$(echo "${TASK_FAILURE_HISTORY[$idx]}" | tr ',' '\n' | sort -u | wc -l)
                if [[ "$unique_count" -ge 2 ]]; then
                    # Party Mode: try recovery before marking as stuck
                    compound_reason="Compound failure on Task ${task_id}: ${TASK_FAILURE_HISTORY[$idx]}. Two different failure types = plan is wrong, not code."
                    echo "$compound_reason" > "${SIGNALS_DIR}/STUCK"
                    if ! handle_stuck "${task_id}"; then
                        # Recovery failed — now mark as stuck
                        task_line="${TASK_LINES[$idx]}"
                        if [[ "$task_line" -gt 0 ]]; then
                            structured_plan_set_status "${TASK_IDS[$idx]}" "stuck"
                        fi
                        TASK_STATUS[$idx]="stuck"
                        write_checkpoint
                        signal_stuck "$compound_reason" "yes"
                    else
                        # Recovery succeeded — clear STUCK, keep task retryable
                        echo "  Recovery plan generated for compound failure. Retrying..."
                        rm -f "${SIGNALS_DIR}/STUCK"
                        TASK_FAILURE_HISTORY[$idx]=""
                        # Skip retry-budget checks — recovered task gets a fresh attempt
                        RETRY_COUNTS[$idx]=1
                        continue
                    fi
                fi
            fi

            # Phase F: Adaptive retry — fast escalate if same failure repeats
            if should_fast_escalate "${task_id}" "${FAILURE_TYPE}" "${TASK_FAILURE_HISTORY[$idx]:-}" 2>/dev/null; then
                task_line="${TASK_LINES[$idx]}"
                if [[ "$task_line" -gt 0 ]]; then
                    structured_plan_set_status "${TASK_IDS[$idx]}" "stuck"
                fi
                TASK_STATUS[$idx]="stuck"
                record_task_metric "${task_id}" "STUCK" "${iteration}" "${FAILURE_TYPE}" \
                    "${BATCH_ELAPSED:-0}" "${VERIFY_ELAPSED:-0}" 2>/dev/null || true
                write_checkpoint
                signal_stuck "Adaptive escalation: Task ${task_id} repeated ${FAILURE_TYPE} failure ${iteration} times."
            fi

            # Check if failure type allows retry
            allowed_retries=0
            allowed_retries=$(max_retries_for "${FAILURE_TYPE}")
            if [[ "$allowed_retries" -eq 0 ]]; then
                task_line="${TASK_LINES[$idx]}"
                if [[ "$task_line" -gt 0 ]]; then
                    structured_plan_set_status "${TASK_IDS[$idx]}" "stuck"
                fi
                TASK_STATUS[$idx]="stuck"
                record_task_metric "${task_id}" "STUCK" "${iteration}" "${FAILURE_TYPE}" \
                    "${BATCH_ELAPSED:-0}" "${VERIFY_ELAPSED:-0}" 2>/dev/null || true
                write_checkpoint
                signal_stuck "Non-retryable failure on Task ${task_id}: ${FAILURE_TYPE}"
            elif [[ "$iteration" -ge "$allowed_retries" ]]; then
                # Type-specific retry budget exhausted
                task_line="${TASK_LINES[$idx]}"
                if [[ "$task_line" -gt 0 ]]; then
                    structured_plan_set_status "${TASK_IDS[$idx]}" "stuck"
                fi
                TASK_STATUS[$idx]="stuck"
                record_task_metric "${task_id}" "STUCK" "${iteration}" "${FAILURE_TYPE}" \
                    "${BATCH_ELAPSED:-0}" "${VERIFY_ELAPSED:-0}" 2>/dev/null || true
                write_checkpoint
                signal_stuck "Task ${task_id} exhausted ${FAILURE_TYPE} retry budget (${allowed_retries} attempts)."
            fi

            # Check if max iterations exceeded
            if [[ "$iteration" -ge "${TASK_MAX_ITER[$idx]}" ]]; then
                task_line="${TASK_LINES[$idx]}"
                if [[ "$task_line" -gt 0 ]]; then
                    structured_plan_set_status "${TASK_IDS[$idx]}" "stuck"
                fi
                TASK_STATUS[$idx]="stuck"
                record_task_metric "${task_id}" "STUCK" "${iteration}" "${FAILURE_TYPE:-exhausted}" \
                    "${BATCH_ELAPSED:-0}" "${VERIFY_ELAPSED:-0}" 2>/dev/null || true
                write_checkpoint
                signal_stuck "Task ${task_id} exhausted all ${max_iter} iterations without passing."
            fi

            # Increment retry count for next attempt
            RETRY_COUNTS[$idx]=$((iteration + 1))

            # Write fail context
            cat > "${LOGS_DIR}/task-${task_id}-fail.md" <<FAILEOF
## Fail Context — Task ${task_id}, Iteration ${iteration}
- Failure Type: ${FAILURE_TYPE}
- Remaining Iterations: $((${TASK_MAX_ITER[$idx]} - iteration))
- Verifier Report: See .spectra/logs/task-${task_id}-verify.md
- Timestamp: $(date -u +%Y-%m-%dT%H:%M:%SZ)
FAILEOF

            # Write structured lesson via JSONL (Phase 9)
            verifier_summary=""
            if [[ -f "${LOGS_DIR}/task-${task_id}-verify.md" ]]; then
                verifier_summary=$(grep -m1 -iP '(FAIL|ERROR|Assert)' "${LOGS_DIR}/task-${task_id}-verify.md" 2>/dev/null | head -c 200 || echo "")
            fi
            lesson_write \
                "$(basename "$(pwd)")" \
                "${FAILURE_TYPE:-unknown}" \
                "${FAILURE_TYPE:-unknown}" \
                "task-${task_id}" \
                "" \
                "Task ${task_id} failed verification, pending retry (iteration $((iteration + 1)))" \
                "medium" \
                "${SPECTRA_RUN_ID}" \
                "${task_id}" \
                "${verifier_summary}" \
                "${FAILURE_TYPE:-unknown}" \
                2>/dev/null || true

            propagate_signs
        fi
    done

    # ── Checkpoint after each batch (skip in dry-run) ──
    if [[ "$DRY_RUN" == false ]]; then
        write_checkpoint
        write_progress
        refresh_context
    fi

    read TOTAL DONE REMAINING STUCK_COUNT <<< "$(count_tasks)"
    echo ""
    echo "  Progress: ${DONE}/${TOTAL} tasks complete (${REMAINING} remaining)"

    # NEGOTIATE signal handling
    if [[ -f "${SIGNALS_DIR}/NEGOTIATE" ]]; then
        echo "  Negotiate signal detected — routing to reviewer..."
        last_task_id="${TASK_IDS[${BATCH[-1]}]}"
        "${SPECTRA_HOME}/bin/spectra-agent-run.sh" spectra-reviewer -p --permission-mode plan --fallback-model haiku \
            --append-system-prompt "${VERDICT_SYSTEM_PROMPT}" \
            "A builder has raised a spec negotiation for Task ${last_task_id}. Read .spectra/signals/NEGOTIATE for the proposed adaptation. Evaluate against goals.md, constitution.md, and non-goals.md. Output your verdict with a 'Verdict:' line." \
            2>&1 | tee "${LOGS_DIR}/negotiate-review.log" "${SIGNALS_DIR}/NEGOTIATE_REVIEW" | tail -5 || true

        if [[ -f "${SIGNALS_DIR}/NEGOTIATE_REVIEW" ]]; then
            neg_verdict=$(extract_verdict "${SIGNALS_DIR}/NEGOTIATE_REVIEW" "verdict" APPROVED ESCALATE)
            [[ -z "$neg_verdict" ]] && neg_verdict="UNKNOWN"
            echo "  Negotiate verdict: ${neg_verdict}"

            case "$neg_verdict" in
                APPROVED)
                    echo "  Spec adaptation approved"
                    constraint=""
                    constraint=$(sed -n '/### Constraint to Append/,/^$/p' "${SIGNALS_DIR}/NEGOTIATE_REVIEW" 2>/dev/null | grep '^>' | head -3 || echo "")
                    if [[ -n "$constraint" ]]; then
                        reviewed_plan=$(plan_review_state)
                        echo "$constraint" >> "${SPECTRA_DIR}/plan.md"
                        # The reviewer approved this addition, so the plan's approval still stands
                        [[ "$reviewed_plan" != "approved" ]] || record_plan_review
                        # RATIONALE: PLAN_CHECKSUM is used by verify_plan_checksum() in sourced lib/loop-checkpoint.sh
                        # shellcheck disable=SC2034
                        PLAN_CHECKSUM=$(compute_plan_structure_checksum)
                    fi
                    ;;
                ESCALATE)
                    signal_stuck "Spec negotiation escalated. See .spectra/signals/NEGOTIATE_REVIEW"
                    ;;
                *)
                    echo "  Unknown negotiate verdict: ${neg_verdict}. Continuing."
                    ;;
            esac
        fi

        rm -f "${SIGNALS_DIR}/NEGOTIATE" "${SIGNALS_DIR}/NEGOTIATE_REVIEW"

        # Always recompute plan checksum after negotiate — the plan may have
        # been modified by constraint append or by structured_plan_set_status.
        # Without this, the next iteration's verify_plan_checksum triggers a
        # false PLAN_LOCK_FAIL on the loop's own sanctioned modification.
        # RATIONALE: PLAN_CHECKSUM is used by verify_plan_checksum() in sourced lib/loop-checkpoint.sh
        # shellcheck disable=SC2034
        PLAN_CHECKSUM=$(compute_plan_structure_checksum)
    fi

done

# ══════════════════════════════════════════════════════════════
# PHASE 5: COMPLETION
# ══════════════════════════════════════════════════════════════

# A later task can break an earlier one: all must hold on the final code
if [[ "$DRY_RUN" == false ]] && [[ " ${TASK_STATUS[*]} " != *" pending "* ]] && [[ " ${TASK_STATUS[*]} " != *" stuck "* ]]; then
    recheck_completed final || signal_stuck "The results of earlier tasks could not be confirmed on the final code."
fi

read TOTAL DONE REMAINING STUCK_COUNT <<< "$(count_tasks)"

UNFINISHED=""
for ((i=0; i<${#TASK_IDS[@]}; i++)); do
    [[ "${TASK_STATUS[$i]}" == complete ]] || UNFINISHED="${UNFINISHED:+${UNFINISHED}, }${TASK_IDS[$i]} (${TASK_STATUS[$i]})"
done

# What is reviewed and reported must be the commits that were verified
require_run_tip() { # when
    if ! verify_plan_checksum; then
        write_checkpoint
        signal_stuck "plan.md changed $1. Delete STUCK and use --resume to check the tasks again."
    fi
    [[ "$ISOLATE_BUILDS" == true ]] || return 0
    if [[ "$(inputs_fingerprint)" != "$INPUTS_FINGERPRINT" ]]; then
        write_checkpoint
        signal_stuck "The installed dependencies or local settings in your folder changed during the run. Delete STUCK and use --resume to check the tasks again."
    fi
    # RATIONALE: candidate_intact() in lib/loop-worktree.sh reads it
    # shellcheck disable=SC2034
    CANDIDATE_SHA="$RUN_TIP"
    local why
    why=$(candidate_intact) && return 0
    write_checkpoint
    signal_stuck "The project changed $1. ${why} Commit or undo the change, delete STUCK and use --resume to check the tasks again."
}

if [[ -z "$UNFINISHED" ]] && [[ $TOTAL -gt 0 ]] && { [[ "$DRY_RUN" == true ]] || [[ $DONE -eq $TOTAL ]]; }; then
    echo ""
    echo "  Phase 5: Final Review"
    echo "  ────────────────────────────────────"

    FINAL_VERDICT=""
    if [[ "$DRY_RUN" == false ]]; then
        require_run_tip "after its last task was verified"
        write_final_report  # the reviewer reads it
        echo "  Spawning spectra-reviewer (Sonnet) for final PR review..."
        for review_try in 1 2; do
            set +e
            "${SPECTRA_HOME}/bin/spectra-agent-run.sh" spectra-reviewer -p --permission-mode plan --fallback-model haiku \
                --append-system-prompt "${VERDICT_SYSTEM_PROMPT}" \
                "Perform a final PR review. Read .spectra/logs/ for all task reports. Review the git diff. Check the JSONL lessons in ~/.spectra/lessons/projects/ for patterns worth promoting. Output your review with a 'Verdict:' line (APPROVED, APPROVED_WITH_WARNINGS, or REJECTED)." \
                2>&1 | tee "${LOGS_DIR}/pr-review-session.log" "${LOGS_DIR}/pr-review.md"
            REVIEW_EXIT=${PIPESTATUS[0]}
            set -e
            FINAL_VERDICT=$(extract_verdict "${LOGS_DIR}/pr-review.md" "verdict" \
                APPROVED APPROVED_WITH_WARNINGS APPROVE REJECTED REJECT REQUEST_CHANGES)
            if [[ "$FINAL_VERDICT" == APPROVE* ]] && [[ $REVIEW_EXIT -ne 0 ]]; then
                FINAL_VERDICT=""
            fi
            [[ -z "$FINAL_VERDICT" ]] || break
            echo "  No clear verdict from the final review (attempt ${review_try} of 2, exit ${REVIEW_EXIT})"
        done
        echo "  Final review verdict: ${FINAL_VERDICT:-none}"
    fi

    # Phase 9: Post-run lesson compaction + promotion check
    if [[ "$DRY_RUN" == false ]]; then
        PROJECT_NAME_P9=$(basename "$(pwd)")
        echo "  Compacting lesson snapshot for ${PROJECT_NAME_P9}..."
        compact_snapshot "${PROJECT_NAME_P9}" 2>/dev/null || true

        # Check all fingerprints in this project for promotion eligibility
        PROJECT_JSONL_P9="${LESSONS_HOME}/projects/${PROJECT_NAME_P9}/lessons.jsonl"
        if [[ -f "${PROJECT_JSONL_P9}" ]]; then
            while IFS= read -r fp; do
                [[ -z "${fp}" ]] && continue
                ELIGIBLE_P9=$(lesson_check_promotion "${fp}")
                if [[ "${ELIGIBLE_P9}" == "CONFIRMED" ]]; then
                    # Check if already promoted
                    if ! grep -q "\"fingerprint\":\"${fp}\".*\"to\":\"CONFIRMED\"" "${PROJECT_JSONL_P9}" 2>/dev/null; then
                        echo "  Promoting lesson ${fp} → CONFIRMED (cross-project recurrence)"
                        lesson_promote "${fp}" "TEMP" "CONFIRMED" "auto_cross_project" "${PROJECT_NAME_P9}"
                    fi
                fi
            done < <(grep -oP '"fingerprint":"\K[^"]+' "${PROJECT_JSONL_P9}" 2>/dev/null | sort -u || true)
        fi
    fi

    # Phase F: Generate run retrospective from metrics
    if [[ "$DRY_RUN" == false ]]; then
        echo "  Generating run retrospective..."
        generate_retrospective "${SPECTRA_RUN_ID}" > "${LOGS_DIR}/retrospective.md" 2>/dev/null || true
    fi

    if [[ "$DRY_RUN" == false ]]; then
        if [[ "$FINAL_VERDICT" != APPROVE* ]]; then
            write_checkpoint
            signal_stuck "All tasks passed, but the final review did not approve the branch (verdict: ${FINAL_VERDICT:-none}). See ${LOGS_DIR}/pr-review.md"
        fi
        require_run_tip "during the final review"
        signal_complete
        write_final_report
        write_checkpoint
    fi

    echo ""
    echo "  Final: ${DONE}/${TOTAL} tasks complete"
    echo "  Elapsed: $(elapsed)"
    echo "  Branch: ${BRANCH_NAME}"
    echo ""
    if [[ "$ISOLATE_BUILDS" == true ]] && deps_changed; then
        echo "  This run installed dependencies that your folder does not have yet:"
        echo "  run your package manager's install command after you switch to the branch."
        echo ""
    fi
    [[ "$ISOLATE_BUILDS" == false ]] || [[ "$DRY_RUN" == true ]] || inputs_discard
    echo "  Next: Review the branch and merge when ready."
    echo "    git diff main...${BRANCH_NAME}"
    echo "    git merge ${BRANCH_NAME}"
else
    echo ""
    echo "  Loop ended with ${REMAINING} tasks remaining."
    if [[ "$DRY_RUN" == false ]]; then
        write_checkpoint
        signal_stuck "The run ended with unfinished tasks: ${UNFINISHED:-the plan marks ${DONE} of ${TOTAL} as done}. Fix the cause, delete ${SIGNALS_DIR}/STUCK and use --resume."
    fi
fi
