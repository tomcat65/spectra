#!/usr/bin/env bash
# SPECTRA lib/loop-verify.sh — Verify prompt generator and oracle failure classifier
#
# Contract:
#   Globals required:
#     verify_prompt():  TASK_IDS[]
#     oracle_classify(): DRY_RUN, LOGS_DIR
#     run_task_checks(): LOGS_DIR, SPECTRA_HOME, CHECKS_TIMEOUT, ISOLATE_BUILDS
#       Sets CHECKED_DIGEST, the definition of the task that was checked.
#
# Exports:
#   verify_prompt(), run_task_checks(), oracle_classify()

verify_prompt() {
    local idx="$1"
    local verify_depth="${2:-full}"
    local task_id="${TASK_IDS[$idx]}"

    local prompt="Verify Task ${task_id}."

    # Centralized context loading (lib/loop-context.sh)
    if declare -f context_files_for_verify >/dev/null 2>&1; then
        prompt+=" $(context_files_for_verify "$task_id" "$verify_depth")"
    else
        # Fallback: inline context if loop-context.sh not sourced
        prompt+=" Read .spectra/context.md and .spectra/plan.md section '## Task ${task_id}' for context. Depth: ${verify_depth}."
    fi

    prompt+=" Output your verification report with 'Result: PASS' or 'Result: FAIL' and 'Failure Type:' if applicable."

    # Enforce prompt budget (<500 bytes)
    if [[ ${#prompt} -gt 480 ]]; then
        prompt="${prompt:0:477}..."
    fi
    echo "$prompt"
}

# Run the task's own Verify command and the project's test suite.
# On failure the verify report is replaced with what failed, because that is the
# file the builder's retry reads. The verifier's text stays in the .log file.
run_task_checks() { # task id, then optional spectra-verify options
    local task_id="$1"; shift
    local log="${LOGS_DIR}/task-${task_id}-checks.log"
    local report="${LOGS_DIR}/task-${task_id}-verify-script.md"
    local rc=0 dir="." name="${task_id}-checks"
    local -a WORKTREE_ENV=("PATH=${PATH}")

    rm -f "$report"
    # A clean copy of the commit: files that exist only in the checkout don't
    # count, apart from copies of installed dependencies and local settings
    if [[ "${ISOLATE_BUILDS:-false}" == true ]]; then
        { worktree_discard "$name" && worktree_create "$name" checks; } > "$log" 2>&1 || rc=1
        dir=$(worktree_workdir "$name")
        dir="${dir%/}"
        worktree_env "$dir"
    fi
    # RATIONALE: read by the caller, which records it as verified
    # shellcheck disable=SC2034
    CHECKED_DIGEST=$(task_digest "$task_id" "${dir}/${SPECTRA_DIR:-.spectra}/plan.md")
    [[ $rc -ne 0 ]] || timeout -k 10 "${CHECKS_TIMEOUT:-1800}" env -C "$dir" "${WORKTREE_ENV[@]}" \
        "${SPECTRA_HOME}/bin/spectra-verify.sh" --task "$task_id" --no-wiring-proof "$@" \
        > "$log" 2>&1 < /dev/null || rc=$?
    if [[ "$dir" != "." ]]; then
        cp "${dir}/${report}" "$report" 2>/dev/null || true
        worktree_discard "$name" || true
    fi
    [[ $rc -eq 0 ]] && return 0

    {
        if [[ -f "$report" ]]; then
            cat "$report"
        else
            echo "## Verification Report (Script) — Task ${task_id}"
            echo "- **Result:** FAIL"
            echo "- **Failure Type:** test_failure"
            echo ""
            if [[ $rc -eq 124 || $rc -eq 137 ]]; then
                echo "The checks were still running after ${CHECKS_TIMEOUT:-1800}s and were stopped."
            else
                echo "The checks could not finish (exit ${rc})."
            fi
            echo '```'
            tail -40 "$log"
            echo '```'
        fi
        echo ""
        echo "The verifier agent had reported PASS; these commands were run afterwards and overrule it."
    } > "${LOGS_DIR}/task-${task_id}-verify.md"
    return 1
}

oracle_classify() {
    local task_id="$1"

    if [[ "$DRY_RUN" == true ]]; then
        echo "test_failure"
        return
    fi

    local classification
    classification=$("${SPECTRA_HOME}/bin/spectra-agent-run.sh" spectra-oracle -p --permission-mode plan \
        --fallback-model sonnet \
        "Read .spectra/logs/task-${task_id}-verify.md. Classify the failure as EXACTLY one of: test_failure, missing_dependency, wiring_gap, architecture_mismatch, ambiguous_spec, external_blocker. Respond with ONLY the classification word, nothing else." \
        2>&1 | tail -1 | tr -d '[:space:]' || echo "")

    # Validate classification is one of the known types
    case "$classification" in
        test_failure|missing_dependency|wiring_gap|architecture_mismatch|ambiguous_spec|external_blocker)
            echo "$classification"
            ;;
        *)
            # If oracle returned garbage, fall back to verifier's reported type
            local verifier_type=""
            if [[ -f "${LOGS_DIR}/task-${task_id}-verify.md" ]]; then
                verifier_type=$(extract_verdict "${LOGS_DIR}/task-${task_id}-verify.md" "failure_type" \
                    test_failure missing_dependency wiring_gap architecture_mismatch ambiguous_spec external_blocker)
            fi
            echo "${verifier_type:-test_failure}"
            ;;
    esac
}
