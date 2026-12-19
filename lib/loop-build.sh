#!/usr/bin/env bash
# SPECTRA lib/loop-build.sh — Build prompt generators and parallel build orchestration
#
# Contract:
#   Globals required:
#     build_prompt():     TASK_IDS[], TASK_TITLES[]
#     preflight_prompt(): (none)
#     parallel_build():   TASK_IDS[], RETRY_COUNTS[], LOGS_DIR, SIGNALS_DIR,
#                         DRY_RUN, BUILDER_TIMEOUT, ISOLATE_BUILDS, RESUME
#   Functions required: worktree_*() and attempt_failed() from loop-worktree.sh,
#                       changed_files() from loop-git.sh
#   Builders use the project checkout unless ISOLATE_BUILDS is true. A failed
#   attempt is reported in ATTEMPT_FAILED_<id>.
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
        prompt+=" Read .spectra/context.md first."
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

# Identifies the state of the checkout; empty outside git.
_checkout_state() {
    git rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 0
    { git rev-parse -q --verify HEAD; changed_files; git diff HEAD; } 2>/dev/null | cksum
}

_changed_nothing() { # task id, in a worktree?, checkout state before
    if [[ "$2" == true ]]; then
        [[ ! -s "${LOGS_DIR}/task-$1-attempt.patch" ]]
    else
        [[ -n "$3" ]] && [[ -z "$(changed_files)" ]] && [[ "$(_checkout_state)" == "$3" ]]
    fi
}

parallel_build() {
    local batch=("$@")
    local -a pids=()
    local -a batch_task_ids=()
    local -a batch_titles=()
    local failed=false

    local isolate="${ISOLATE_BUILDS:-false}" before=""
    [[ "$isolate" == true ]] || before=$(_checkout_state)
    local accepted="${SPECTRA_DIR:-.spectra}/accepted-tasks" accepted_before
    accepted_before=$(cat "$accepted" 2>/dev/null || true)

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

        rm -f "${SIGNALS_DIR}/ATTEMPT_FAILED_${task_id}" "${SIGNALS_DIR}/TIMEOUT_${task_id}"
        local workdir="."
        local -a WORKTREE_ENV=("PATH=${PATH}")
        if [[ "$isolate" == true ]]; then
            local reuse=""
            if [[ "$iteration" -gt 1 ]] || [[ "${RESUME:-false}" == true ]]; then
                reuse=reuse
            fi
            if ! worktree_create "$task_id" "$reuse"; then
                echo "  Task ${task_id}: could not create a worktree, builder not started"
                attempt_failed "$task_id" "No worktree could be created for the builder."
                failed=true
                continue
            fi
            workdir=$(worktree_workdir "$task_id")
            worktree_env "${workdir%/}"
        fi
        batch_task_ids+=("$task_id")
        batch_titles+=("${TASK_TITLES[$idx]}")

        # env -C changes directory for the builder only; the log path stays here.
        timeout "${BUILDER_TIMEOUT}" env -C "$workdir" "${WORKTREE_ENV[@]}" \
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
            echo "TIMEOUT" > "${SIGNALS_DIR}/TIMEOUT_${batch_task_ids[$i]}"
            failed=true
        elif [[ "$_bx" -ne 0 ]]; then
            echo "  Builder for Task ${batch_task_ids[$i]} exited non-zero (${_bx})"
            failed=true
        fi
    done

    # Only the user accepts tasks, and not while a builder could be writing
    if [[ "$(cat "$accepted" 2>/dev/null || true)" != "$accepted_before" ]]; then
        mv "$accepted" "${accepted}.changed" 2>/dev/null || true
        [[ -z "$accepted_before" ]] || echo "$accepted_before" > "$accepted"
        echo "  ${accepted} changed while builders were running, so the change was set aside in ${accepted}.changed"
    fi

    # A builder that failed is never verified, whatever it left behind
    for i in "${!batch_task_ids[@]}"; do
        local _id="${batch_task_ids[$i]}" _exit="${builder_exits[$i]}" raised=false
        if [[ "$isolate" == true ]]; then
            [[ ! -f "$(worktree_workdir "$_id")/.spectra/signals/STUCK" ]] || raised=true
            worktree_harvest "$_id" || { failed=true; continue; }
        elif [[ ${#batch_task_ids[@]} -eq 1 ]] && [[ -f "${SIGNALS_DIR}/STUCK" ]]; then
            raised=true
        fi
        if [[ "$_exit" -eq 124 ]]; then
            attempt_failed "$_id" "The builder was still running after ${BUILDER_TIMEOUT}s and was stopped."
        elif [[ "$_exit" -ne 0 ]]; then
            attempt_failed "$_id" "The builder failed (exit ${_exit}). See ${LOGS_DIR}/task-${_id}-build.log."
        elif [[ "$raised" == true ]]; then
            attempt_failed "$_id" "The builder stopped and raised STUCK: $(head -5 "${SIGNALS_DIR}/STUCK" 2>/dev/null)"
        elif _changed_nothing "$_id" "$isolate" "$before" \
            && ! grep -qiE 'No change needed:[* ]*[^* ]' "${LOGS_DIR}/task-${_id}-build.md" 2>/dev/null; then
            attempt_failed "$_id" "The builder changed nothing. If the task is already satisfied, its build report must say why on a line starting with 'No change needed:'."
        else
            continue
        fi
        failed=true
    done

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
