#!/usr/bin/env bash
# SPECTRA lib/loop-checkpoint.sh — Checkpoint save/restore and plan checksum
#
# Contract:
#   Globals required: CHECKPOINT_FILE, TASK_IDS[], TASK_STATUS[], RETRY_COUNTS[],
#                     FAILURE_TYPES[], PASS_HISTORY, BRANCH_NAME, SPECTRA_DIR,
#                     SIGNALS_DIR, ELAPSED_OFFSET, PLAN_CHECKSUM
#   Functions required: elapsed_seconds(), write_signal(), extract_verdict() — must be defined before sourcing
#
# Exports:
#   write_checkpoint(), restore_checkpoint(),
#   compute_plan_structure_checksum(), compute_review_checksum(),
#   task_digest(), verified_commit(), record_verified(), forget_verified(),
#   task_accepted(), recheck_completed(), verify_plan_checksum(),
#   record_plan_review(), plan_review_state()

write_checkpoint() {
    local -a completed=() stuck_list=()
    local retry_json="{}" failure_json="{}"

    for ((i=0; i<${#TASK_IDS[@]}; i++)); do
        case "${TASK_STATUS[$i]}" in
            complete) completed+=("\"${TASK_IDS[$i]}\"") ;;
            stuck)    stuck_list+=("\"${TASK_IDS[$i]}\"") ;;
        esac
    done

    # Build retry counts JSON
    local retry_pairs=()
    for ((i=0; i<${#TASK_IDS[@]}; i++)); do
        local rc="${RETRY_COUNTS[$i]:-0}"
        if [[ "$rc" -gt 0 ]]; then
            retry_pairs+=("\"${TASK_IDS[$i]}\": ${rc}")
        fi
    done
    if [[ ${#retry_pairs[@]} -gt 0 ]]; then
        retry_json="{ $(IFS=', '; echo "${retry_pairs[*]}") }"
    fi

    # Build failure types JSON
    local fail_pairs=()
    for ((i=0; i<${#TASK_IDS[@]}; i++)); do
        local ft="${FAILURE_TYPES[$i]:-}"
        if [[ -n "$ft" ]]; then
            fail_pairs+=("\"${TASK_IDS[$i]}\": \"${ft}\"")
        fi
    done
    if [[ ${#fail_pairs[@]} -gt 0 ]]; then
        failure_json="{ $(IFS=', '; echo "${fail_pairs[*]}") }"
    fi

    local completed_json
    completed_json="[$(IFS=', '; echo "${completed[*]+"${completed[*]}"}")]"
    local stuck_json
    stuck_json="[$(IFS=', '; echo "${stuck_list[*]+"${stuck_list[*]}"}")]"

    cat > "${CHECKPOINT_FILE}.new" <<EOF
{
  "version": "5.0",
  "completed": ${completed_json},
  "stuck": ${stuck_json},
  "in_progress": [],
  "retry_counts": ${retry_json},
  "pass_history": "${PASS_HISTORY}",
  "failure_types": ${failure_json},
  "elapsed_seconds": $(elapsed_seconds),
  "branch": "${BRANCH_NAME}",
  "updated": "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
}
EOF
    mv "${CHECKPOINT_FILE}.new" "${CHECKPOINT_FILE}"
}

restore_checkpoint() {
    if [[ ! -f "${CHECKPOINT_FILE}" ]]; then
        echo "  No checkpoint found. Starting fresh."
        return 1
    fi

    echo "  Restoring from checkpoint..."

    local checkpoint
    checkpoint=$(cat "${CHECKPOINT_FILE}")

    # Checkpoint is the source of truth for task state on resume.
    for ((i=0; i<${#TASK_IDS[@]}; i++)); do
        TASK_STATUS[$i]="pending"
    done

    # Extract completed tasks
    local completed_str=""
    local stuck_str=""
    if command -v jq &>/dev/null; then
        completed_str=$(echo "$checkpoint" | jq -r '.completed[]' 2>/dev/null || echo "")
        stuck_str=$(echo "$checkpoint" | jq -r '.stuck[]' 2>/dev/null || echo "")
        PASS_HISTORY=$(echo "$checkpoint" | jq -r '.pass_history // ""' 2>/dev/null || echo "")
        ELAPSED_OFFSET=$(echo "$checkpoint" | jq -r '.elapsed_seconds // 0' 2>/dev/null || echo "0")

        # Restore retry counts
        local retry_keys
        retry_keys=$(echo "$checkpoint" | jq -r '.retry_counts | keys[]' 2>/dev/null || echo "")
        for key in $retry_keys; do
            local val
            val=$(echo "$checkpoint" | jq -r ".retry_counts[\"${key}\"]" 2>/dev/null || echo "0")
            for ((i=0; i<${#TASK_IDS[@]}; i++)); do
                if [[ "${TASK_IDS[$i]}" == "$key" ]]; then
                    RETRY_COUNTS[$i]="$val"
                    break
                fi
            done
        done

        # Restore failure types
        local fail_keys
        fail_keys=$(echo "$checkpoint" | jq -r '.failure_types | keys[]' 2>/dev/null || echo "")
        for key in $fail_keys; do
            local val
            val=$(echo "$checkpoint" | jq -r ".failure_types[\"${key}\"]" 2>/dev/null || echo "")
            for ((i=0; i<${#TASK_IDS[@]}; i++)); do
                if [[ "${TASK_IDS[$i]}" == "$key" ]]; then
                    FAILURE_TYPES[$i]="$val"
                    break
                fi
            done
        done
    else
        # Fallback: grep-based parsing
        completed_str=$(echo "$checkpoint" | awk '/"completed"[[:space:]]*:/,/\]/' | grep -oP '"\K[0-9]{3}(?=")' || echo "")
        stuck_str=$(echo "$checkpoint" | awk '/"stuck"[[:space:]]*:/,/\]/' | grep -oP '"\K[0-9]{3}(?=")' || echo "")
        PASS_HISTORY=$(echo "$checkpoint" | grep -oP '"pass_history":\s*"\K[^"]*' || echo "")
        ELAPSED_OFFSET=$(echo "$checkpoint" | grep -oP '"elapsed_seconds":\s*\K[0-9]+' || echo "0")

        # Restore retry counts from retry_counts object.
        local retry_block retry_pair retry_key retry_val
        retry_block=$(echo "$checkpoint" | awk '/"retry_counts"[[:space:]]*:/,/\}/')
        while IFS= read -r retry_pair; do
            retry_key=$(echo "$retry_pair" | grep -oP '"\K[0-9]{3}(?=")' || echo "")
            retry_val=$(echo "$retry_pair" | grep -oP ':\s*\K[0-9]+' || echo "")
            if [[ -z "$retry_key" ]] || [[ -z "$retry_val" ]]; then
                continue
            fi
            for ((i=0; i<${#TASK_IDS[@]}; i++)); do
                if [[ "${TASK_IDS[$i]}" == "$retry_key" ]]; then
                    RETRY_COUNTS[$i]="$retry_val"
                    break
                fi
            done
        done < <(echo "$retry_block" | grep -oP '"[0-9]{3}"\s*:\s*[0-9]+' || true)

        # Restore failure types from failure_types object.
        local failure_block failure_pair failure_key failure_val
        failure_block=$(echo "$checkpoint" | awk '/"failure_types"[[:space:]]*:/,/\}/')
        while IFS= read -r failure_pair; do
            failure_key=$(echo "$failure_pair" | grep -oP '"\K[0-9]{3}(?=")' || echo "")
            failure_val=$(echo "$failure_pair" | grep -oP ':\s*"\K[^"]+' || echo "")
            if [[ -z "$failure_key" ]] || [[ -z "$failure_val" ]]; then
                continue
            fi
            for ((i=0; i<${#TASK_IDS[@]}; i++)); do
                if [[ "${TASK_IDS[$i]}" == "$failure_key" ]]; then
                    FAILURE_TYPES[$i]="$failure_val"
                    break
                fi
            done
        done < <(echo "$failure_block" | grep -oP '"[0-9]{3}"\s*:\s*"[^"]+"' || true)
    fi

    # Update TASK_STATUS from checkpoint completed list
    for task_id in $completed_str; do
        for ((i=0; i<${#TASK_IDS[@]}; i++)); do
            if [[ "${TASK_IDS[$i]}" == "$task_id" ]]; then
                TASK_STATUS[$i]="complete"
                break
            fi
        done
    done

    # Also restore stuck tasks
    for task_id in $stuck_str; do
        for ((i=0; i<${#TASK_IDS[@]}; i++)); do
            if [[ "${TASK_IDS[$i]}" == "$task_id" ]]; then
                TASK_STATUS[$i]="stuck"
                break
            fi
        done
    done

    local completed_count=0 stuck_count=0
    for ((i=0; i<${#TASK_IDS[@]}; i++)); do
        case "${TASK_STATUS[$i]}" in
            complete) completed_count=$((completed_count + 1)) ;;
            stuck)    stuck_count=$((stuck_count + 1)) ;;
        esac
    done

    echo "  Checkpoint restored: ${completed_count} complete, ${stuck_count} stuck"
    echo "  Pass history: ${PASS_HISTORY:-none}"
    echo "  Elapsed offset: ${ELAPSED_OFFSET}s"
    echo "  Branch: ${BRANCH_NAME}"

    return 0
}

compute_plan_structure_checksum() {
    # Everything counts except the mark in a task's checkbox, which the loop updates,
    # and a missing newline at the end, which it adds
    sed -E 's/^- \[[ xX!]\] ([0-9]{3}:)/- [ ] \1/' "${SPECTRA_DIR}/plan.md" 2>/dev/null \
        | awk 1 | sha256sum | cut -d' ' -f1
}

# What a plan review covers: the plan and the documents it was judged against.
compute_review_checksum() {
    local doc
    {
        compute_plan_structure_checksum
        for doc in constitution prd architecture goals non-goals; do
            [[ ! -f "${SPECTRA_DIR}/${doc}.md" ]] || (cd "${SPECTRA_DIR}" && sha256sum "${doc}.md")
        done
    } | sha256sum | cut -d' ' -f1
}

# ── What was verified ──
# signals/VERIFIED has one line per task: ID, digest of its definition, commit,
# fingerprint of the inputs outside git. A task counts as done only while all hold.

# A task is everything up to the next task header, as in spectra-verify.sh.
task_digest() { # task id, plan file
    sed -E 's/^- \[[ xX!]\] ([0-9]{3}:)/- [ ] \1/' "${2:-${SPECTRA_DIR}/plan.md}" 2>/dev/null \
        | awk -v id="$1" '/^## Task [0-9][0-9][0-9]:/{on = ($0 ~ "^## Task " id ":")} on' | sha256sum | cut -d' ' -f1
}

verified_commit() {
    awk -v id="$1" '$1 == id {print $3}' "${SIGNALS_DIR}/VERIFIED" 2>/dev/null || true
}

_current_commit() {
    git rev-parse -q --verify HEAD 2>/dev/null || echo none
}

forget_verified() {
    local file="${SIGNALS_DIR}/VERIFIED"
    [[ -f "$file" ]] || return 0
    awk -v id="$1" '$1 != id' "$file" > "${file}.new" && mv "${file}.new" "$file"
}

record_verified() { # task id, digest of the definition that was checked
    local file="${SIGNALS_DIR}/VERIFIED" inputs
    inputs=$(inputs_current "$1") || return 1
    {
        awk -v id="$1" '$1 != id' "$file" 2>/dev/null || true
        echo "$1 $2 $(_current_commit) ${inputs}"
    } > "${file}.new" || return 1
    mv "${file}.new" "$file"
}

# Did the user accept this task, as it is now, on a line "NNN: reason"?
#   signals/ACCEPTED remembers the definition each line was first seen with. When
#   the task changes, the line no longer counts until the user edits it.
task_accepted() {
    local file="${SIGNALS_DIR}/ACCEPTED" line digest seen_line="" seen_digest=""
    line=$(grep -E "^$1:[[:space:]]*[^[:space:]]" "${SPECTRA_DIR}/accepted-tasks" 2>/dev/null) || return 1
    line=$(sha256sum <<< "$line" | cut -d' ' -f1)
    digest=$(task_digest "$1")
    read -r _ seen_line seen_digest < <(grep "^$1 " "$file" 2>/dev/null) || true
    if [[ "$seen_line" == "$line" ]]; then
        [[ "$seen_digest" == "$digest" ]]
        return
    fi
    {
        awk -v id="$1" '$1 != id' "$file" 2>/dev/null || true
        echo "$1 ${line} ${digest}"
    } > "${file}.new" || return 1
    mv "${file}.new" "$file"
}

# apply_acceptances — the tasks the user accepted are done. ACCEPTED_NOW holds
#   their IDs for the rest of the run, so later edits to the file wait for the next.
apply_acceptances() {
    local i
    ACCEPTED_NOW=""
    for ((i=0; i<${#TASK_IDS[@]}; i++)); do
        task_accepted "${TASK_IDS[$i]}" || continue
        ACCEPTED_NOW+=" ${TASK_IDS[$i]} "
        TASK_STATUS[$i]="complete"
        structured_plan_set_status "${TASK_IDS[$i]}" "complete"
    done
}

# append_constraint — add approved text to the end of the plan. It becomes part
#   of the last task. What is on record about that task and about the plan's
#   review still stands, because the reviewer approved this very change.
append_constraint() { # text
    local last="${TASK_IDS[-1]}" before after state file
    before=$(task_digest "$last")
    state=$(plan_review_state)
    [[ -z "$(tail -c 1 "${SPECTRA_DIR}/plan.md")" ]] || echo >> "${SPECTRA_DIR}/plan.md"
    echo "$1" >> "${SPECTRA_DIR}/plan.md"
    after=$(task_digest "$last")
    for file in "${SIGNALS_DIR}/VERIFIED" "${SIGNALS_DIR}/ACCEPTED"; do
        [[ ! -f "$file" ]] || sed -i "/^${last} /s/ ${before}\\b/ ${after}/" "$file"
    done
    [[ "$state" != approved ]] || record_plan_review "$(compute_review_checksum)"
}

# recheck_completed — keep only the completed tasks that still hold.
#   A task whose definition changed, whose commit is not on this branch, or
#   whose checks fail on the code and local inputs as they are now goes back to
#   pending. The test suite runs only if no task passed it on this code yet.
#   Pass "final" at the end of a run, when the last task has just passed.
#   Returns 1 when a task is ticked that nobody vouched for.
recheck_completed() {
    local mode="${1:-}" i id digest commit made_with inputs why head last unknown="" suite=""
    local -a passed=()
    head=$(_current_commit)
    inputs=$(inputs_current) || return 1
    last=$(tail -1 "${SIGNALS_DIR}/VERIFIED" 2>/dev/null | cut -d' ' -f1)
    if [[ "$mode$head" == finalnone ]] \
        || { [[ "$head" != none ]] && awk -v c="$head" -v f="$inputs" '$3 == c && $4 == f {ok = 1} END {exit !ok}' "${SIGNALS_DIR}/VERIFIED" 2>/dev/null; }; then
        suite="--no-regression"
    fi
    for ((i=0; i<${#TASK_IDS[@]}; i++)); do
        id="${TASK_IDS[$i]}"
        digest="" commit="" made_with=""
        read -r _ digest commit made_with < <(grep "^${id} " "${SIGNALS_DIR}/VERIFIED" 2>/dev/null) || true
        if [[ "${RESUME:-false}" == true ]] && [[ -n "$commit" ]] && [[ "${TASK_STATUS[$i]}" == pending ]]; then
            TASK_STATUS[$i]="complete"  # recorded just before the run was killed
            structured_plan_set_status "$id" "complete"
        fi
        [[ "${TASK_STATUS[$i]}" == complete ]] || continue
        [[ "${ACCEPTED_NOW:-}" != *" ${id} "* ]] || continue
        if [[ -z "$commit" ]]; then
            unknown="${unknown:+${unknown}, }${id}"
            continue
        fi
        why=""
        if [[ "$digest" != "$(task_digest "$id")" ]]; then
            why="its definition changed"
        elif [[ "$commit" != "$head" ]] && ! git merge-base --is-ancestor "$commit" HEAD 2>/dev/null; then
            why="its commit is not on this branch"
        elif [[ "$mode$head" == finalnone ]] && [[ "$id" == "$last" ]]; then
            continue
        # Outside git nothing shows whether the code changed
        elif [[ "$commit" != "$head" ]] || [[ "$made_with" != "$inputs" ]] || [[ "$head" == none ]]; then
            echo "  The code or local dependencies may have changed since Task ${id} was verified. Running its checks again..."
            # RATIONALE: $suite is one option or nothing
            # shellcheck disable=SC2086
            if ! run_task_checks "$id" $suite; then
                why="its checks fail on the current code"
            elif [[ "$CHECKED_DIGEST" != "$digest" ]]; then
                why="its definition changed"
            else
                passed+=("$id $digest")
                suite="--no-regression"
            fi
        fi
        [[ -n "$why" ]] || continue
        echo "  Task ${id} must be built again: ${why}."
        forget_verified "$id" || return 1
        TASK_STATUS[$i]="pending"
        structured_plan_set_status "$id" "pending"
    done
    # Recorded together, so a run killed halfway checks all of them again
    for id in ${passed[@]+"${passed[@]}"}; do
        record_verified "${id% *}" "${id#* }" || return 1
    done
    [[ -n "$unknown" ]] || return 0
    echo ""
    echo "  Not started: the plan marks these tasks as done, but the loop has no record of verifying them: ${unknown}"
    echo "  Change [x] back to [ ] to have them built, or accept them yourself with a line"
    echo "  'NNN: reason' in ${SPECTRA_DIR}/accepted-tasks. If a task changed after you accepted"
    echo "  it, its line no longer counts: edit the reason to confirm it again."
    return 1
}

verify_plan_checksum() {
    if [[ -z "${PLAN_CHECKSUM}" ]]; then
        return 0  # No checksum to verify (e.g., dry-run without plan file)
    fi
    local current
    current=$(compute_plan_structure_checksum)
    if [[ "${current}" != "${PLAN_CHECKSUM}" ]]; then
        echo ""
        echo "  PLAN LOCK VIOLATION: plan.md structure was modified during execution!"
        echo "  Expected: ${PLAN_CHECKSUM:0:16}..."
        echo "  Got:      ${current:0:16}..."
        echo "  Halting to prevent stale-plan execution."
        echo ""
        write_signal "PLAN_LOCK_FAIL" "plan.md structural checksum mismatch at $(date -u +%Y-%m-%dT%H:%M:%SZ)"
        return 1
    fi
    return 0
}

# Remember which plan the review in plan-review.md was about.
#   Args: checksum taken before the review started
record_plan_review() {
    write_signal "PLAN_REVIEW_CHECKSUM" "$1"
}

# What the stored review says about the plan on disk:
#   none      no plan or no review yet
#   approved  this exact plan was approved
#   rejected  this exact plan was rejected
#   unknown   the plan changed since its review, or the review has no clear verdict
plan_review_state() {
    local review="${SIGNALS_DIR}/plan-review.md"
    local reviewed=""

    if [[ ! -f "$review" ]] || [[ ! -f "${SPECTRA_DIR}/plan.md" ]]; then
        echo "none"
        return 0
    fi
    reviewed=$(cat "${SIGNALS_DIR}/PLAN_REVIEW_CHECKSUM" 2>/dev/null || true)
    if [[ "$reviewed" != "$(compute_review_checksum)" ]]; then
        echo "unknown"
        return 0
    fi
    case "$(extract_verdict "$review" "verdict" APPROVED APPROVED_WITH_WARNINGS REJECTED)" in
        APPROVED|APPROVED_WITH_WARNINGS) echo "approved" ;;
        REJECTED)                        echo "rejected" ;;
        *)                               echo "unknown" ;;
    esac
}
