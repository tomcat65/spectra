#!/usr/bin/env bash
# SPECTRA lib/loop-worktree.sh — One git worktree per builder
#
# Every builder in a git project works in its own detached worktree, so nothing
# unfinished reaches the user's checkout. When a builder exits, its changes are
# saved as a patch and the worktree is removed. A builder that failed stops
# there. Otherwise the patch becomes a candidate: one commit on the run branch,
# which is verified and then either kept or taken back off the branch.
#
# Files in .spectra/logs/:
#   task-N-attempt.patch     the attempt being handled now
#   task-N-unmerged.patch    the last attempt that failed; the retry starts from it
#   task-N-unmerged-K.patch  older failed attempts
#
# Contract:
#   Globals required: SPECTRA_DIR, LOGS_DIR, SIGNALS_DIR, BRANCH_NAME
#   Globals optional: USE_WORKTREES (default true), SPECTRA_WORKTREE_ROOT
#   Functions required: state_paths(), changed_files(), on_run_branch()
#
# Exports:
#   worktree_usable(), worktree_create(), worktree_workdir(), worktree_harvest(),
#   candidate_commit(), candidate_intact(), candidate_accept(),
#   candidate_reject(), candidate_recover(), attempt_failed(),
#   attempt_failure_report()

# Installed dependencies and local config that git ignores. A fresh worktree
# lacks them, so they are linked from the main checkout rather than copied.
_WORKTREE_LINKS='^(node_modules|\.venv|venv|vendor|\.env(\..+)?|settings\.local\.json)$'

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

# worktree_usable — can builders work in worktrees here?
#   Returns 1 when they can't, with the reason on stdout if this is a git project.
worktree_usable() {
    git rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 1
    local reason=""
    if [[ "${USE_WORKTREES:-true}" != true ]]; then
        reason="--no-worktrees was given"
    elif ! git rev-parse --verify -q HEAD >/dev/null; then
        reason="the repository has no commits yet"
    elif [[ -f "$(git rev-parse --show-toplevel)/.gitmodules" ]]; then
        reason="the repository uses submodules"
    fi
    [[ -z "$reason" ]] && return 0
    echo "  Building one task at a time in the checkout: ${reason}."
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
#   Args: task_id, "reuse" to start from the last failed attempt
#   Returns non-zero if it could not be set up.
worktree_create() {
    local task_id="$1" reuse="${2:-}" wt work top path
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
    state_paths > "${wt}.excludes"
    git worktree add --quiet --detach "$wt" HEAD || return 1

    work=$(worktree_workdir "$task_id")
    mkdir -p "${work}/.spectra" "${work}/.claude"
    cp -a "${SPECTRA_DIR}/." "${work}/.spectra/" || return 1
    if [[ -f CLAUDE.md ]] && [[ ! -e "${work}/CLAUDE.md" ]]; then
        cp -a CLAUDE.md "${work}/CLAUDE.md"
        echo "$(git rev-parse --show-prefix)CLAUDE.md" >> "${wt}.excludes"
    fi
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

    if [[ "$reuse" == reuse ]]; then
        # An attempt whose run was stopped before it was verified
        [[ ! -s "${LOGS_DIR}/task-${task_id}-attempt.patch" ]] || _keep_failed_patch "$task_id"
        path="$(cd "$LOGS_DIR" && pwd)/task-${task_id}-unmerged.patch"
        if [[ -s "$path" ]]; then
            if git -C "$wt" apply --whitespace=nowarn "$path" 2>/dev/null; then
                echo "  Task ${task_id}: starting from the previous attempt's work"
            else
                echo "  Task ${task_id}: the previous attempt no longer fits; see ${path}"
            fi
        fi
    fi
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

# The attempt failed: keep its patch for the retry, and older ones beside it.
_keep_failed_patch() {
    local attempt="${LOGS_DIR}/task-$1-attempt.patch" kept="${LOGS_DIR}/task-$1-unmerged.patch" n=1
    if [[ ! -s "$attempt" ]]; then
        rm -f "$attempt"
        return 0
    fi
    if [[ -s "$kept" ]] && ! cmp -s "$attempt" "$kept"; then
        while [[ -e "${kept%.patch}-${n}.patch" ]]; do n=$((n + 1)); done
        mv "$kept" "${kept%.patch}-${n}.patch"
    fi
    mv "$attempt" "$kept"
}

# attempt_failed — fail this attempt without asking the verifier.
#   Args: task_id, reason
attempt_failed() {
    echo "$2" >> "${SIGNALS_DIR}/ATTEMPT_FAILED_$1"
    _keep_failed_patch "$1"
}

# worktree_harvest — save a builder's work and remove its worktree.
#   Args: task_id.  Returns 1 when the work could not be read.
worktree_harvest() {
    local task_id="$1" wt work patch
    wt=$(_worktree_path "$task_id")
    work=$(worktree_workdir "$task_id")
    patch="$(cd "$LOGS_DIR" && pwd)/task-${task_id}-attempt.patch"

    # A report copied in from an earlier attempt says nothing about this one
    find "${work}/.spectra/logs" -name "task-${task_id}-build.md" ! -newer "${wt}.started" -delete 2>/dev/null || true
    rm -f "${LOGS_DIR}/task-${task_id}-build.md"
    _worktree_collect_state "$wt" "$work"
    if ! _worktree_diff "$wt" "$patch" 2> "${LOGS_DIR}/task-${task_id}-integrate.log"; then
        rm -f "$patch"
        attempt_failed "$task_id" "The changes in ${wt} could not be read. See ${LOGS_DIR}/task-${task_id}-integrate.log."
        return 1
    fi
    git -C "$wt" rev-list "$(cat "${wt}.base")..HEAD" > "${LOGS_DIR}/task-${task_id}-attempt.commits" 2>/dev/null || true
    _worktree_remove "$wt"
}

# Make the build report name the commit the verifier will find at HEAD. The
# builder's own commits were made in its worktree and are not on the branch.
_report_commit() {
    local task_id="$1" sha="$2" old
    local report="${LOGS_DIR}/task-${task_id}-build.md" commits="${LOGS_DIR}/task-${task_id}-attempt.commits"
    touch "$report"
    while IFS= read -r old; do
        sed -i -E "s/\b${old:0:7}[0-9a-f]{0,33}\b/${sha}/g" "$report"
    done < <(cat "$commits" 2>/dev/null)
    rm -f "$commits"
    printf '\n## Commit under review\n- Commit: %s\n' "$sha" >> "$report"
}

# candidate_commit — put one attempt on the run branch, to be verified.
#   Args: task_id, title
#   Returns 1 when the attempt failed (see ATTEMPT_FAILED_<id>), and 2 when the
#   checkout is not as the loop left it. The branch is unchanged in both cases.
candidate_commit() {
    local task_id="$1" title="$2" top patch log base
    top=$(git rev-parse --show-toplevel)
    patch="$(cd "$LOGS_DIR" && pwd)/task-${task_id}-attempt.patch"
    log="$(cd "$LOGS_DIR" && pwd)/task-${task_id}-integrate.log"
    if ! on_run_branch || ! git diff --cached --quiet; then
        return 2
    fi
    base=$(git rev-parse HEAD)
    CANDIDATE_BASE="$base"
    CANDIDATE_SHA="$base"
    if [[ -s "$patch" ]]; then
        # git apply is all-or-nothing: a patch that does not fit changes nothing.
        if ! git -C "$top" apply --index --whitespace=nowarn "$patch" 2> "$log"; then
            attempt_failed "$task_id" "Its changes do not fit the current code. Another task built at the same time probably changed the same lines."$'\n'"$(tail -20 "$log")"
            return 1
        fi
        printf '%s %s %s\n' "$task_id" "$base" "$BRANCH_NAME" > "${SIGNALS_DIR}/CANDIDATE"
        if ! git commit -q -m "feat(task-${task_id}): ${title}" > "$log" 2>&1; then
            # The index was clean, so every staged path is this patch's. A hook
            # may have edited the files, so restore them instead of reversing.
            git diff --cached --name-only -z --no-renames HEAD \
                | GIT_LITERAL_PATHSPECS=1 git -C "$top" restore --source=HEAD --staged --worktree \
                    --pathspec-from-file=- --pathspec-file-nul 2>> "$log" || return 2
            rm -f "${SIGNALS_DIR}/CANDIDATE"
            attempt_failed "$task_id" "git refused the commit (pre-commit hook or git configuration)."$'\n'"$(tail -20 "$log")"
            return 1
        fi
        CANDIDATE_SHA=$(git rev-parse HEAD)
        # The last field tells a restart which commit to take back
        printf '%s %s %s %s\n' "$task_id" "$base" "$BRANCH_NAME" "$CANDIDATE_SHA" > "${SIGNALS_DIR}/CANDIDATE"
    fi
    rm -f "$log"
    _report_commit "$task_id" "$CANDIDATE_SHA"
}

# candidate_intact — is what was verified still exactly what is on the branch?
#   Prints what changed and returns 1 when it isn't.
candidate_intact() {
    local changes
    if ! on_run_branch; then
        echo "The checkout moved from ${BRANCH_NAME} to $(git symbolic-ref --short -q HEAD || echo "a detached commit")."
        return 1
    elif [[ "$(git rev-parse HEAD)" != "$CANDIDATE_SHA" ]]; then
        echo "${BRANCH_NAME} moved from ${CANDIDATE_SHA:0:12} to $(git rev-parse --short=12 HEAD)."
        return 1
    fi
    changes=$(changed_files --untracked-files=no)
    [[ -n "$changes" ]] || return 0
    echo "Files changed while the task was being verified:"
    echo "$changes"
    return 1
}

# Called once the task is recorded as complete.
candidate_accept() {
    rm -f "${SIGNALS_DIR}/CANDIDATE" "${LOGS_DIR}/task-$1-attempt.patch"
}

# candidate_reject — take the candidate back off the branch, keeping its patch.
#   Nothing of the user's is overwritten: returns 1, having changed nothing,
#   when the checkout is not as the loop left it.
candidate_reject() {
    local task_id="$1"
    if [[ "$CANDIDATE_SHA" != "$CANDIDATE_BASE" ]]; then
        candidate_intact && git reset -q --keep "$CANDIDATE_BASE" || return 1
    fi
    rm -f "${SIGNALS_DIR}/CANDIDATE"
    _keep_failed_patch "$task_id"
}

# candidate_recover — a run was killed while a task was being verified.
#   Returns 1 when the branch holds something else now.
candidate_recover() {
    local journal="${SIGNALS_DIR}/CANDIDATE" task_id branch head
    [[ -f "$journal" ]] || return 0
    read -r task_id CANDIDATE_BASE branch CANDIDATE_SHA < "$journal" || true
    [[ "$(git symbolic-ref --short -q HEAD)" == "$branch" ]] || return 0
    head=$(git rev-parse HEAD)
    if [[ "$head" == "$CANDIDATE_BASE" ]] \
        || grep -qE "^- \[[xX]\] ${task_id}:" "${SPECTRA_DIR}/plan.md"; then
        rm -f "$journal"
        return 0
    fi
    # Killed between the commit and the second journal entry
    if [[ -z "$CANDIDATE_SHA" ]] && [[ "$(git rev-parse -q --verify 'HEAD^')" == "$CANDIDATE_BASE" ]]; then
        CANDIDATE_SHA="$head"
    fi
    if [[ "$head" != "$CANDIDATE_SHA" ]] || ! candidate_reject "$task_id"; then
        echo "  Not started: an earlier run stopped while verifying Task ${task_id}, and ${branch} has changed since."
        echo "  Decide whether commit ${CANDIDATE_SHA:-after ${CANDIDATE_BASE}} should stay, then delete ${journal}."
        return 1
    fi
    echo "  Took back Task ${task_id}'s unverified commit from the earlier run; its work will be reused."
}

# attempt_failure_report — stand-in verifier report for an attempt that was
# never verified.   Args: task_id
attempt_failure_report() {
    cat <<EOF
## Verification Report — Task $1
Not verified: this attempt failed before verification.

$(cat "${SIGNALS_DIR}/ATTEMPT_FAILED_$1")

Work from the attempt, if any, is in ${LOGS_DIR}/task-$1-unmerged.patch.
The retry starts from it when it still fits the current code.

\`\`\`json
{"result": "FAIL", "failure_type": "test_failure"}
\`\`\`
EOF
}
