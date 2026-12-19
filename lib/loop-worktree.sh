#!/usr/bin/env bash
# SPECTRA lib/loop-worktree.sh — One git worktree per parallel builder
#
# Builders in a batch used to share the project checkout, so whichever one
# committed first could sweep up the others' half-finished files. Each builder
# in a multi-task batch now works in its own detached worktree. When all of them
# have exited, their changes are applied to the run branch one task at a time,
# one commit per task.
#
# Contract:
#   Globals required: SPECTRA_DIR, LOGS_DIR, SIGNALS_DIR
#   Globals optional: USE_WORKTREES (default true), SPECTRA_WORKTREE_ROOT
#   Functions required: (none)
#
# Exports:
#   worktree_batch_ready(), worktree_create(), worktree_workdir(),
#   worktree_integrate(), worktree_failure_report()

# Installed dependencies and local config that git ignores. A fresh worktree
# lacks them, so they are linked from the main checkout rather than copied.
_WORKTREE_LINKS='^(node_modules|\.venv|venv|vendor|\.env(\..+)?|settings\.local\.json)$'

# Paths the orchestrator and agents use for their own state. They are copied
# into the worktree and never taken back as part of a task's code changes.
_worktree_state_paths() {
    local prefix
    prefix=$(git rev-parse --show-prefix)
    printf '%s\n' "${prefix}.spectra" "${prefix}CLAUDE.md" "${prefix}.claude/agent-memory"
}

_worktree_root() {
    local top
    top=$(git rev-parse --show-toplevel)
    echo "${SPECTRA_WORKTREE_ROOT:-${XDG_CACHE_HOME:-${HOME}/.cache}/spectra/worktrees}/$(basename "$top")-$(cksum <<< "$top" | cut -d' ' -f1)"
}

_worktree_path() {
    echo "$(_worktree_root)/task-$1"
}

# The project directory inside the worktree (differs from its root when the
# project is a subdirectory of the repository).
worktree_workdir() {
    local prefix
    prefix=$(git rev-parse --show-prefix)
    echo "$(_worktree_path "$1")/${prefix%/}"
}

# worktree_batch_ready — can this batch build in parallel?
#   Returns 1, with the reason on stdout, when it must be built one at a time.
worktree_batch_ready() {
    [[ "${USE_WORKTREES:-true}" == true ]] || return 0
    git rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 0

    local top reason="" path
    top=$(git rev-parse --show-toplevel)
    local -a excludes=()
    while IFS= read -r path; do
        excludes+=(":(top,exclude)${path}")
    done < <(_worktree_state_paths)

    if ! git rev-parse --verify -q HEAD >/dev/null; then
        reason="the repository has no commits yet"
    elif [[ -f "${top}/.gitmodules" ]]; then
        reason="the repository uses submodules"
    elif [[ -n "$(git status --porcelain -- ':(top)' "${excludes[@]}")" ]]; then
        reason="the checkout has uncommitted changes a worktree would not see"
    fi
    [[ -z "$reason" ]] && return 0
    echo "  Building one task at a time: ${reason}."
    return 1
}

# _worktree_diff — write everything a builder changed, committed or not.
#   Args: worktree path, output file
_worktree_diff() {
    local wt="$1" out="$2" path
    local -a spec=(':(top)')
    while IFS= read -r path; do
        spec+=(":(top,exclude,literal)${path}")
    done < "${wt}.excludes"
    # Filter in the diff, not the add: git add rejects excludes it also ignores.
    git -C "$wt" add -A \
        && git -C "$wt" diff --cached --binary --no-color --no-ext-diff --no-renames \
            "$(cat "${wt}.base")" -- "${spec[@]}" > "$out"
}

_worktree_remove() {
    local wt="$1"
    git worktree remove --force "$wt" 2>/dev/null || true
    rm -f "${wt}.excludes" "${wt}.base" "${wt}.started"
    git worktree prune
}

# worktree_create — fresh worktree at HEAD for one task.
#   Args: task_id.  Returns non-zero if it could not be set up.
worktree_create() {
    local task_id="$1" wt work top path
    wt=$(_worktree_path "$task_id")
    top=$(git rev-parse --show-toplevel)
    mkdir -p "$(dirname "$wt")" || return 1

    # Left over from a run that was killed: keep its work before replacing it.
    if [[ -e "$wt" ]]; then
        local saved
        saved="${LOGS_DIR}/task-${task_id}-recovered-$(date +%Y%m%d-%H%M%S).patch"
        if ! _worktree_diff "$wt" "$saved"; then
            echo "  Cannot read the earlier worktree at ${wt}; move it away and retry."
            return 1
        fi
        if [[ -s "$saved" ]]; then
            echo "  Saved unfinished work from an earlier run: ${saved}"
        else
            rm -f "$saved"
        fi
        _worktree_remove "$wt"
    fi
    git worktree prune
    git rev-parse HEAD > "${wt}.base"
    _worktree_state_paths > "${wt}.excludes"
    git worktree add --quiet --detach "$wt" HEAD || return 1

    work=$(worktree_workdir "$task_id")
    mkdir -p "${work}/.spectra" "${work}/.claude"
    cp -a "${SPECTRA_DIR}/." "${work}/.spectra/" || return 1
    [[ ! -f CLAUDE.md ]] || cp -a CLAUDE.md "${work}/CLAUDE.md"
    if [[ -d .claude/agent-memory ]]; then
        mkdir -p "${work}/.claude/agent-memory"
        cp -a .claude/agent-memory/. "${work}/.claude/agent-memory/"
    fi

    while IFS= read -r -d '' path; do
        path="${path%/}"
        [[ "$(basename "$path")" =~ $_WORKTREE_LINKS ]] || continue
        [[ ! -e "${wt}/${path}" ]] || continue
        mkdir -p "$(dirname "${wt}/${path}")"
        ln -s "${top}/${path}" "${wt}/${path}"
        echo "$path" >> "${wt}.excludes"
    done < <(git -C "$top" ls-files -z --others --ignored --exclude-standard --directory)

    touch "${wt}.started"
}

# Bring back the reports, signals and agent memory a builder wrote. The plan,
# guardrails and lessons belong to the orchestrator and are left alone.
_worktree_collect_state() {
    local wt="$1" work="$2" file rel
    while IFS= read -r -d '' file; do
        rel="${file#"${work}/"}"
        case "$rel" in
            .spectra/plan.md|.spectra/plan.json|.spectra/guardrails.md|.spectra/lessons*) continue ;;
            .spectra/signals/STUCK|.spectra/signals/NEGOTIATE)
                # Two builders may raise the same signal; keep both messages.
                cat "$file" >> "${SIGNALS_DIR}/$(basename "$rel")" ;;
            *)
                mkdir -p "$(dirname "$rel")"
                cp -a "$file" "$rel" ;;
        esac
    done < <(find "${work}/.spectra" "${work}/.claude/agent-memory" -type f -newer "${wt}.started" -print0 2>/dev/null)
}

# worktree_integrate — commit one task's changes on the run branch.
#   Args: task_id, title, builder exit status
#   On failure the branch is left as it was, the work is saved as a patch, and
#   INTEGRATION_FAIL_<id> tells the loop to fail the task without verifying it.
worktree_integrate() {
    local task_id="$1" title="$2" builder_exit="$3"
    local wt work top patch log problem=""
    wt=$(_worktree_path "$task_id")
    work=$(worktree_workdir "$task_id")
    top=$(git rev-parse --show-toplevel)
    patch="$(cd "$LOGS_DIR" && pwd)/task-${task_id}-unmerged.patch"
    log="$(cd "$LOGS_DIR" && pwd)/task-${task_id}-integrate.log"

    _worktree_collect_state "$wt" "$work"
    if ! _worktree_diff "$wt" "$patch" 2> "$log"; then
        echo "  Task ${task_id}: could not read the worktree; left at ${wt}"
        echo "Could not read the changes in ${wt}. See ${log}." > "${SIGNALS_DIR}/INTEGRATION_FAIL_${task_id}"
        return 1
    fi

    if [[ -s "$patch" ]]; then
        local message="feat(task-${task_id}): ${title}"
        [[ "$builder_exit" -eq 0 ]] || message="wip(task-${task_id}): ${title} (builder exit ${builder_exit})"
        # git apply is all-or-nothing: a patch that does not fit changes nothing.
        if ! git -C "$top" apply --index --whitespace=nowarn "$patch" 2>> "$log"; then
            problem="Its changes overlap with another task built at the same time."
        elif ! git commit -q -m "$message" >> "$log" 2>&1; then
            git -C "$top" apply --reverse --index --whitespace=nowarn "$patch" 2>> "$log" || true
            problem="git refused the commit (pre-commit hook or git configuration)."
        fi
    fi

    _worktree_remove "$wt"
    if [[ -n "$problem" ]]; then
        echo "  Task ${task_id}: not merged. ${problem}"
        printf '%s\nThe work is saved in %s\nDetails: %s\n' "$problem" "$patch" "$log" \
            > "${SIGNALS_DIR}/INTEGRATION_FAIL_${task_id}"
        return 1
    fi
    rm -f "$patch" "$log"
    return 0
}

# worktree_failure_report — stand-in verifier report for an unmerged task.
#   Args: task_id
worktree_failure_report() {
    cat <<EOF
## Verification Report — Task $1
Not verified: the task's changes could not be merged into the run branch.

$(cat "${SIGNALS_DIR}/INTEGRATION_FAIL_$1")

Redo the task on the current code, reusing the saved patch where it still fits.

\`\`\`json
{"result": "FAIL", "failure_type": "test_failure"}
\`\`\`
EOF
}
