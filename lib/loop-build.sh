#!/usr/bin/env bash
# SPECTRA lib/loop-build.sh — Build prompt generators and parallel build orchestration
#
# Contract:
#   Globals required:
#     build_prompt():     TASK_IDS[], TASK_TITLES[]
#     preflight_prompt(): (none)
#     parallel_build():   TASK_IDS[], RETRY_COUNTS[], LOGS_DIR, SIGNALS_DIR,
#                         DRY_RUN, BUILDER_TIMEOUT
#   Functions optional: worktree_*() from loop-worktree.sh. Without them, or
#                       for a single task, builders use the project checkout.
#
# Exports:
#   build_prompt(), preflight_prompt(), parallel_build()

build_prompt() {
    local idx="$1"
    local iteration="${2:-1}"
    local task_id="${TASK_IDS[$idx]}"
    local title="${TASK_TITLES[$idx]}"
    local preflight_advisory="${3:-}"

    local prompt="Implement Task ${task_id}: ${title}."

    # Centralized context loading (lib/loop-context.sh)
    if declare -f context_files_for_build >/dev/null 2>&1; then
        prompt+=" $(context_files_for_build "$task_id" "$iteration" "$preflight_advisory")"
    else
        # Fallback: inline context if loop-context.sh not sourced
        prompt+=" Read CLAUDE.md for project context."
        prompt+=" Read .spectra/plan.md section '## Task ${task_id}' for full acceptance criteria and file ownership."
        prompt+=" Read .spectra/guardrails.md for active Signs."
        if [[ "$iteration" -gt 1 ]]; then
            prompt+=" This is retry ${iteration}. Read .spectra/logs/task-${task_id}-verify.md for the failure report. Fix the specific issues."
        fi
        if [[ -n "$preflight_advisory" ]]; then
            prompt+=" Pre-flight advisory: ${preflight_advisory}"
        fi
    fi

    # Enforce prompt budget (<500 bytes)
    if [[ ${#prompt} -gt 480 ]]; then
        prompt="${prompt:0:477}..."
    fi
    echo "$prompt"
}

preflight_prompt() {
    local task_id="$1"

    local prompt="Scan codebase for active Sign violations before Task ${task_id} build. Output your report with an 'Advisory for Builder' section if violations found."

    # Enforce prompt budget (<500 bytes)
    if [[ ${#prompt} -gt 480 ]]; then
        prompt="${prompt:0:477}..."
    fi
    echo "$prompt"
}

parallel_build() {
    local batch=("$@")
    local -a pids=()
    local -a batch_task_ids=()
    local -a batch_titles=()
    local failed=false

    # More than one builder at once: give each its own worktree.
    local isolate=false
    if [[ ${#batch[@]} -gt 1 ]] && [[ "${USE_WORKTREES:-true}" == true ]] \
        && declare -f worktree_create >/dev/null 2>&1 \
        && git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        isolate=true
    fi

    for idx in "${batch[@]}"; do
        local task_id="${TASK_IDS[$idx]}"
        local iteration="${RETRY_COUNTS[$idx]:-1}"

        # Calculate diminishing budget
        local budget=50
        case $iteration in
            1) budget=50 ;;
            2) budget=35 ;;
            3) budget=25 ;;
            *) budget=20 ;;
        esac

        # Read preflight advisory if exists
        local advisory=""
        if [[ -f "${LOGS_DIR}/task-${task_id}-preflight.md" ]]; then
            advisory=$(grep -A5 "Advisory for Builder" "${LOGS_DIR}/task-${task_id}-preflight.md" 2>/dev/null | head -3 || echo "")
        fi

        local prompt_text
        prompt_text=$(build_prompt "$idx" "$iteration" "$advisory")

        echo "  Spawning builder for Task ${task_id} (iter ${iteration}, budget ${budget})..."

        if [[ "$DRY_RUN" == true ]]; then
            echo "    [DRY RUN] Prompt (${#prompt_text} bytes): ${prompt_text:0:120}..."
            continue
        fi

        local workdir="."
        if [[ "$isolate" == true ]]; then
            if ! worktree_create "$task_id"; then
                echo "  Task ${task_id}: could not create a worktree, builder not started"
                echo "No worktree could be created for the builder." > "${SIGNALS_DIR}/INTEGRATION_FAIL_${task_id}"
                failed=true
                continue
            fi
            workdir=$(worktree_workdir "$task_id")
        fi
        batch_task_ids+=("$task_id")
        batch_titles+=("${TASK_TITLES[$idx]}")

        # env -C changes directory for the builder only; the log path stays here.
        timeout "${BUILDER_TIMEOUT}" env -C "$workdir" \
            "${SPECTRA_HOME}/bin/spectra-agent-run.sh" spectra-builder -p --permission-mode bypassPermissions \
            --fallback-model sonnet \
            "${prompt_text}" > "${LOGS_DIR}/task-${task_id}-build.log" 2>&1 &
        pids+=($!)
    done

    if [[ "$DRY_RUN" == true ]]; then
        return 0
    fi

    # Wait for all builders and track exit statuses
    local -a builder_exits=()
    for i in "${!pids[@]}"; do
        local _bx=0
        wait "${pids[$i]}" || _bx=$?
        builder_exits+=("$_bx")
        if [[ "$_bx" -eq 124 ]]; then
            echo "  TIMEOUT: Builder for Task ${batch_task_ids[$i]} killed after ${BUILDER_TIMEOUT}s"
            # Auto-commit salvage: if builder left modified/staged files, commit them
            # before declaring failure. The work is done, just didn't finish in time.
            # Only runs on spectra/run-* branches (not during tests or on main).
            # Only stages tracked modified files (git add -u, not -A).
            # A builder in its own worktree is merged below instead.
            if [[ "$isolate" == false ]] && git rev-parse --is-inside-work-tree &>/dev/null; then
                local _current_branch
                _current_branch=$(git branch --show-current 2>/dev/null || echo "")
                if [[ "$_current_branch" == spectra/run-* ]]; then
                    local _changed
                    _changed=$(git diff --name-only 2>/dev/null | wc -l)
                    _changed=$(( _changed + $(git diff --cached --name-only 2>/dev/null | wc -l) ))
                    if [[ "$_changed" -gt 0 ]]; then
                        echo "  SALVAGE: Builder left ${_changed} modified files — auto-committing"
                        git add -u 2>/dev/null || true
                        git commit -m "feat(task-${batch_task_ids[$i]}): auto-salvage — builder timeout after ${BUILDER_TIMEOUT}s" 2>/dev/null || true
                    fi
                fi
            fi
            echo "TIMEOUT" > "${SIGNALS_DIR}/TIMEOUT_${batch_task_ids[$i]}"
            failed=true
        elif [[ "$_bx" -ne 0 ]]; then
            echo "  Builder for Task ${batch_task_ids[$i]} exited non-zero (${_bx})"
            failed=true
        fi
    done

    # Merge only once every builder has exited, so no worktree sees a moving branch
    if [[ "$isolate" == true ]]; then
        for i in "${!batch_task_ids[@]}"; do
            worktree_integrate "${batch_task_ids[$i]}" "${batch_titles[$i]}" "${builder_exits[$i]}" || failed=true
        done
    fi

    # Check for STUCK signal from any builder
    if [[ -f "${SIGNALS_DIR}/STUCK" ]]; then
        return 1
    fi

    # Detect infra failures (bad CLI flags, missing commands, etc.)
    for i in "${!batch_task_ids[@]}"; do
        local _tid="${batch_task_ids[$i]}"
        local _exit="${builder_exits[$i]:-0}"
        local _log="${LOGS_DIR}/task-${_tid}-build.log"
        if [[ "$_exit" -ne 0 ]] && [[ -f "$_log" ]]; then
            if grep -qiE 'error: unknown option|unknown flag|unrecognized option|command not found' "$_log" 2>/dev/null; then
                echo "  INFRA_FAILURE: Task ${_tid} builder hit CLI/infra error (exit ${_exit})"
                echo "INFRA_FAILURE" > "${SIGNALS_DIR}/INFRA_FAIL_${_tid}"
            fi
        fi
    done

    $failed && return 1
    return 0
}
