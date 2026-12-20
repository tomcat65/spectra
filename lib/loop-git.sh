#!/usr/bin/env bash
# SPECTRA lib/loop-git.sh — Git branch, commit, and hook management
#
# Contract:
#   Globals required: BRANCH_NAME, DRY_RUN, RESUME, FRESH_BRANCH,
#                     SPECTRA_HOME, SPECTRA_DIR, CHECKPOINT_FILE
#   Functions required: (none)
#
# Exports:
#   state_paths(), changed_files(), require_clean_checkout(), on_run_branch(),
#   in_the_way(), setup_branch(), commit_task(), install_precommit_hook()

# Generated context and agent memory; never part of a task's changes.
# Prints paths relative to the top of the repository.
state_paths() {
    local prefix
    prefix=$(git rev-parse --show-prefix)
    printf '%s\n' "${prefix}.spectra" "${prefix}.claude/agent-memory"
}

# Everything git reports as changed, apart from SPECTRA's own state. Anything
# staged counts, wherever it is, because it would end up in the next commit.
#   Args: extra git status options
# RATIONALE: the arguments are optional; loop-worktree passes one, this module none
# shellcheck disable=SC2120
changed_files() {
    local path
    local -a spec=(':(top)')
    while IFS= read -r path; do
        spec+=(":(top,exclude,literal)${path}")
    done < <(state_paths)
    git status --porcelain --untracked-files=normal "$@" -- "${spec[@]}"
    git diff --cached --name-only -- "$(state_paths | head -1 | sed 's/^/:(top,literal)/')"
}

# A run needs a clean checkout: builders would not see uncommitted work, and
# SPECTRA must not commit it.
require_clean_checkout() {
    git rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 0
    local changes
    changes=$(changed_files)
    [[ -n "$changes" ]] || return 0
    echo "  Not started: the checkout has uncommitted changes."
    head -20 <<< "$changes" | sed 's/^/    /'
    echo "  Commit, stash or ignore them, then run again."
    return 1
}

on_run_branch() {
    [[ -z "${BRANCH_NAME:-}" ]] || [[ "$(git symbolic-ref --short -q HEAD)" == "$BRANCH_NAME" ]]
}

# Print a file that git doesn't track and that going from one commit to another
# would replace. git itself protects only files that are not ignored.
#   Args: commit now, commit next.  Returns non-zero when git could not tell.
in_the_way() {
    local top list path dir
    top=$(git rev-parse --show-toplevel)
    list=$(mktemp) || return 2
    git -C "$top" diff -z --name-only --no-relative --no-renames --no-ext-diff --diff-filter=A "$1" "$2" > "$list" || { rm -f "$list"; return 2; }
    while IFS= read -r -d '' path; do
        if [[ -d "${top}/${path}" ]] && [[ ! -L "${top}/${path}" ]]; then
            # A folder in git until now? Then only what git doesn't know is in the way
            git -C "$top" ls-files --others -- ":(top,literal)${path}" | head -1
            # nor should an empty folder disappear
            [[ -n "$(find "${top}/${path}" ! -type d -print -quit)" ]] || echo "$path"
        elif [[ -e "${top}/${path}" ]] || [[ -L "${top}/${path}" ]]; then
            echo "$path"
        fi
        # A file where the commit needs a folder
        dir="$path"
        while [[ "$dir" == */* ]]; do
            dir="${dir%/*}"
            if [[ -L "${top}/${dir}" ]] || { [[ -e "${top}/${dir}" ]] && [[ ! -d "${top}/${dir}" ]]; }; then
                git -C "$top" ls-files --error-unmatch -- ":(top,literal)${dir}" > /dev/null 2>&1 || echo "$dir"
            fi
        done
    done < "$list" | head -1
    rm -f "$list"
}

_switch_branch() { # branch, "new" to create it here
    local out path
    local -a args=("$1" --)
    if [[ "${2:-}" == new ]]; then
        args=(-b "$1")
    elif ! path=$(in_the_way HEAD "$1"); then
        echo "  Not started: git could not compare the checkout with $1."
        return 1
    elif [[ -n "$path" ]]; then
        echo "  Not started: ${path} is in the checkout but not in git, and $1 has its own version of it."
        echo "  Move or rename yours, then run again."
        return 1
    fi
    if ! out=$(git checkout --no-overwrite-ignore "${args[@]}" 2>&1) || ! on_run_branch; then
        echo "  Not started: git could not switch to ${BRANCH_NAME}."
        sed 's/^/    /' <<< "$out"
        return 1
    fi
}

_new_branch() {
    local base n=2
    base="spectra/run-$(date +%Y%m%d-%H%M%S)"
    BRANCH_NAME="$base"
    while git show-ref --verify -q "refs/heads/${BRANCH_NAME}"; do
        BRANCH_NAME="${base}-${n}"
        n=$((n + 1))
    done
    [[ "$DRY_RUN" == false ]] || return 0
    _switch_branch "$BRANCH_NAME" new || return 1
    echo "  Branch: ${BRANCH_NAME}${1:+ ($1)}"
}

# setup_branch — be on the run branch, or return 1 with the reason printed.
setup_branch() {
    # Skip branch management if not in a git repo
    if ! git rev-parse --is-inside-work-tree > /dev/null 2>&1; then
        [[ -z "$BRANCH_NAME" ]] && BRANCH_NAME="spectra/run-$(date +%Y%m%d-%H%M%S)"
        return 0
    fi

    if [[ "${FRESH_BRANCH:-false}" == true ]]; then
        _new_branch fresh
        return
    fi

    # The checkpoint names the branch its tasks were committed to. This also
    # covers --skip-planning without --resume (the common restart case).
    if [[ -f "${CHECKPOINT_FILE:-}" ]]; then
        BRANCH_NAME=$(grep -oP '"branch":\s*"\K[^"]*' "${CHECKPOINT_FILE}" 2>/dev/null || true)
    fi
    if [[ -n "$BRANCH_NAME" ]] && [[ "$BRANCH_NAME" != spectra/run-* ]]; then
        echo "  Not started: the checkpoint names ${BRANCH_NAME}, which is not a run branch (spectra/run-...)."
        echo "  Use --fresh to start a new one."
        return 1
    fi
    if [[ -n "$BRANCH_NAME" ]] && ! git show-ref --verify -q "refs/heads/${BRANCH_NAME}"; then
        if [[ "$RESUME" == true ]]; then
            echo "  Not started: the checkpoint's branch ${BRANCH_NAME} no longer exists."
            echo "  Restore it, or start over with --fresh."
            return 1
        fi
        BRANCH_NAME=""
    fi

    if [[ -z "$BRANCH_NAME" ]] && [[ "$RESUME" == true ]]; then
        local existing
        existing=$(git for-each-ref --format='%(refname:short)' 'refs/heads/spectra/run-*')
        if [[ $(grep -c . <<< "$existing") -gt 1 ]]; then
            echo "  Not started: there is no checkpoint, and more than one run branch to resume:"
            sed 's/^/    /' <<< "$existing"
            echo "  Check out the right one and use --skip-planning, or start over with --fresh."
            return 1
        fi
        BRANCH_NAME="$existing"
    fi

    if [[ -z "$BRANCH_NAME" ]]; then
        # On a run branch already: the user chose it
        BRANCH_NAME=$(git symbolic-ref --short -q HEAD || true)
        if [[ "$BRANCH_NAME" != spectra/run-* ]]; then
            _new_branch
            return
        fi
    fi
    echo "  Reusing run branch: ${BRANCH_NAME}"
    echo "  (pass --fresh to force a new branch)"
    [[ "$DRY_RUN" == true ]] || on_run_branch || _switch_branch "$BRANCH_NAME"
}

# commit_task — commit work done directly in the checkout (no worktree).
#   Returns non-zero, with git's output, when the work was not committed.
commit_task() {
    local task_id="$1" task_title="$2"
    git rev-parse --is-inside-work-tree > /dev/null 2>&1 || return 0
    if ! on_run_branch; then
        echo "The checkout is no longer on ${BRANCH_NAME}."
        return 1
    fi
    git add -A || return 1
    ! git diff --cached --quiet || return 0
    if ! git commit -q -m "feat(task-${task_id}): ${task_title}" 2>&1; then
        git reset -q
        return 1
    fi
}

install_precommit_hook() {
    if [[ "$DRY_RUN" == false ]] && git rev-parse --is-inside-work-tree > /dev/null 2>&1; then
        local hook_src="${SPECTRA_HOME}/hooks/pre-commit"
        local hook_dst
        # A linked checkout has no .git folder; a custom hooks folder is the user's
        [[ -z "$(git config core.hooksPath || true)" ]] || return 0
        hook_dst="$(git rev-parse --git-path hooks)/pre-commit"
        if [[ -f "$hook_src" ]] && [[ ! -e "$hook_dst" ]]; then
            mkdir -p "$(dirname "$hook_dst")"
            ln -s "$hook_src" "$hook_dst" 2>/dev/null || true
            echo "  Installed pre-commit hook: ${hook_dst} -> ${hook_src}"
        fi
    fi
}
