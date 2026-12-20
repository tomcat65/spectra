#!/usr/bin/env bash
# SPECTRA lib/loop-worktree.sh — One git worktree per builder
#
# Every builder in a git project works in its own detached worktree, so nothing
# unfinished reaches the user's checkout. When a builder exits, its changes are
# saved as a patch and the worktree is removed. A builder that failed stops
# there. Otherwise the patch becomes a candidate: one commit, made in a separate
# worktree so that hooks never see the user's files. Its exact ID is written to
# the CANDIDATE signal before the run branch moves to it. It is then verified,
# and either kept or taken back off the branch.
#
# Nothing an agent, a hook or a check does in a worktree reaches the user's
# folder. Installed dependencies and local settings are copied in, never linked.
# Dependencies a task installs itself are kept in deps/ beside the worktrees for
# the tasks after it, and only once that task has passed.
#
# Files in .spectra/logs/:
#   task-N-attempt.patch     the attempt being handled now
#   task-N-unmerged.patch    the last attempt that failed; the retry starts from it
#   task-N-unmerged-K.patch  older failed attempts
#   Each has a .meta file beside it: the task's definition and the base commit.
#
# Contract:
#   Globals required: SPECTRA_DIR, LOGS_DIR, SIGNALS_DIR, BRANCH_NAME
#   Globals optional: USE_WORKTREES (default true), SPECTRA_WORKTREE_ROOT,
#                     RUN_TIP (the commit the run branch must be at)
#   Functions required: state_paths(), changed_files(), on_run_branch(),
#                       task_digest(), verified_commit(), structured_plan_set_status()
#
# Exports:
#   worktree_usable(), worktree_create(), worktree_workdir(), worktree_harvest(),
#   worktree_env(), worktree_discard(), worktree_collect_memory(),
#   inputs_prepare(), inputs_fingerprint(),
#   inputs_current(), inputs_discard(), deps_changed(),
#   candidate_commit(), candidate_intact(), candidate_accept(),
#   candidate_reject(), candidate_recover(), attempt_failed(),
#   attempt_failure_report()

# Installed dependencies and local settings that git ignores. A fresh worktree
# lacks them.
_LOCAL_DEPS='^(node_modules|\.venv|venv|vendor)$'
_LOCAL_FILES='^(\.env(\..+)?|settings\.local\.json)$'
INPUTS_FINGERPRINT=""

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
#   Returns 1 to build in the checkout (not a git project, or --no-worktrees),
#   and 2, with the reason on stdout, when the run should not start.
worktree_usable() {
    git rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 1
    if [[ "${USE_WORKTREES:-true}" != true ]]; then
        echo "  --no-worktrees: building in the checkout, one task at a time. Failed work stays"
        echo "  in your files, and commits a builder makes itself stay on the run branch."
        return 1
    fi
    local reason=""
    if ! git rev-parse --verify -q HEAD >/dev/null; then
        reason="the repository has no commits yet. Make a first commit"
    elif [[ -f "$(git rev-parse --show-toplevel)/.gitmodules" ]]; then
        reason="the repository uses submodules, which worktrees don't support"
    fi
    [[ -n "$reason" ]] || return 0
    echo "  Not started: ${reason}."
    echo "  Or use --no-worktrees to build in the checkout, where failed work is not kept apart."
    return 2
}

# ── Local inputs: dependencies and settings that are not in git ──

# Ignored dependency folders ("deps") or settings files ("files"), NUL-separated
# and relative to the given top folder.
_local_inputs() {
    local top="$1" kind="$2" path
    while IFS= read -r -d '' path; do
        path="${path%/}"
        case "$kind" in
            deps)  [[ "$(basename "$path")" =~ $_LOCAL_DEPS ]] && [[ -d "${top}/${path}" ]] || continue ;;
            files) [[ "$(basename "$path")" =~ $_LOCAL_FILES ]] && [[ -f "${top}/${path}" ]] || continue ;;
        esac
        printf '%s\0' "$path"
    done < <(git -C "$top" ls-files -z --others --ignored --exclude-standard --directory)
}

# The files of a dependency folder, as one value. Caches don't count.
_deps_state() { # folder, "T" to go by modification time or "C" by change time
    find "$1/" \( -name __pycache__ -o -name '.cache' -o -name '.vite*' \) -prune \
        -o \( -type f -o -type l \) -printf "%P %s %$2@ %l\\n" | LC_ALL=C sort | sha256sum | cut -d' ' -f1
}

# One value for all local inputs in the checkout, and for the probe settings in
# verify.yaml, which the checks also obey
inputs_fingerprint() {
    local top path config="${SPECTRA_DIR:-.spectra}/verify.yaml"
    top=$(git rev-parse --show-toplevel 2>/dev/null) || { echo "-"; return 0; }
    {
        while IFS= read -r -d '' path; do
            echo "$(_deps_state "${top}/${path}" T) ${path}"
        done < <(_local_inputs "$top" deps)
        while IFS= read -r -d '' path; do
            printf '%s\n' "$path"
            sha256sum < "${top}/${path}"
        done < <(_local_inputs "$top" files)
        [[ ! -f "$config" ]] || sha256sum < "$config"
    } | sha256sum | cut -d' ' -f1
}

# What results depend on now: the checkout's local inputs and, once a task has
# installed something, the run's own dependencies. With a task ID, as they will
# be when that task is accepted.
inputs_current() { # optional task id
    local root path from own
    if [[ -z "$INPUTS_FINGERPRINT" ]]; then
        inputs_fingerprint
        return
    fi
    root=$(_worktree_root)
    own="${root}/deps-${1:-none}"
    if [[ ! -e "${root}/deps.changed" ]] && [[ ! -d "$own" ]]; then
        echo "$INPUTS_FINGERPRINT"
        return
    fi
    {
        echo "$INPUTS_FINGERPRINT"
        for from in "$own" "${root}/deps"; do
            while IFS= read -r -d '' path; do
                [[ "$from" == "$own" ]] || [[ ! -d "${own}/${path}" ]] || continue
                echo "$(_deps_state "${from}/${path}" T) ${path}"
            done < <(_deps_in "$from")
        done
    } | LC_ALL=C sort | sha256sum | cut -d' ' -f1
}

# Rewrite absolute paths inside a copied dependency folder: links, and the
# scripts and path files of a virtualenv.
_relocate() { # folder, old top, new top
    local link target from to
    while IFS= read -r -d '' link && IFS= read -r -d '' target; do
        [[ "$target" == "$2"/* ]] || continue
        ln -sfn "$3${target#"$2"}" "$link" || return 1
    done < <(find "$1" -type l -printf '%p\0%l\0')
    from=$(sed 's/[][\.*^$|]/\\&/g' <<< "$2/")
    to=$(sed 's/[\&|]/\\&/g' <<< "$3/")
    find "$1" -type f \( -path '*/bin/*' -o -name '*.pth' -o -name '*.egg-link' \
        -o -name '__editable__*' -o -name direct_url.json \) -print0 \
        | { xargs -0 -r grep -lIZF -- "$2/" || true; } \
        | xargs -0 -r sed -i "s|${from}|${to}|g"
}

_copy_folder() { # from, to
    mkdir -p "$2" || return 1
    cp -a --reflink=auto "$1/." "$2/" 2>/dev/null || cp -a "$1/." "$2/"
}

# Copy a folder with links replaced by what they point to, so that writing to
# the copy can't change a file elsewhere.
_copy_unlinked() { # from, to
    local link rel
    [[ ! -L "$2" ]] || rm "$2" || return 1
    mkdir -p "$2" && cp -a "$1/." "$2/" || return 1
    while IFS= read -r -d '' link; do
        rel="${link#"$2"/}"
        rm "$link" || return 1
        [[ ! -e "$1/${rel}" ]] || cp -RpL "$1/${rel}" "$link" || return 1
    done < <(find "$2" -type l -print0)
}

_deps_in() { # folder under which dependency folders are kept
    [[ -d "$1" ]] || return 0
    find "$1" -regextype posix-extended -type d -regex '.*/(node_modules|\.venv|venv|vendor)' -prune -printf '%P\0'
}

# inputs_prepare — take the copy of the checkout's dependencies that this run
# uses. A copy from an earlier start of the same run is kept, with what its
# tasks installed, unless the checkout's own dependencies changed.
inputs_prepare() {
    local root top path key
    root=$(_worktree_root)
    top=$(git rev-parse --show-toplevel)
    mkdir -p "$root" && chmod 700 "$root" || return 1  # settings can hold secrets
    INPUTS_FINGERPRINT=$(inputs_fingerprint) || return 1
    # Left by attempts that were never accepted
    rm -rf "${root}"/deps-[0-9]* || return 1
    key="${INPUTS_FINGERPRINT} ${BRANCH_NAME}"
    [[ "$(cat "${root}/deps.key" 2>/dev/null || true)" != "$key" ]] || return 0
    rm -rf "${root}/deps" "${root}/deps.key" "${root}/deps.changed" || return 1
    while IFS= read -r -d '' path; do
        echo "  Copying ${path} for the builders..."
        _copy_folder "${top}/${path}" "${root}/deps/${path}" || return 1
    done < <(_local_inputs "$top" deps)
    echo "$key" > "${root}/deps.key"
}

# The project folder inside a worktree, without a trailing slash
_project_in() { # worktree
    local dir
    dir="$1/$(git rev-parse --show-prefix)"
    echo "${dir%/}"
}

# Would git run a hook for a commit?
_commit_hooks() {
    local dir hook
    dir=$(git rev-parse --git-path hooks)
    for hook in pre-commit prepare-commit-msg commit-msg post-commit; do
        [[ ! -x "${dir}/${hook}" ]] || return 0
    done
    return 1
}

# A relative core.hooksPath can name files that git ignores (husky's .husky/_).
# git silently runs no hooks when they are missing, so copy them too.
_provide_hooks() { # worktree
    local top hooks path
    hooks=$(git config --type=path core.hooksPath) || return 0
    [[ -n "$hooks" && "$hooks" != /* ]] || return 0
    top=$(git rev-parse --show-toplevel)
    while IFS= read -r -d '' path; do
        [[ ! -e "$1/${path}" ]] && [[ -f "${top}/${path}" ]] || continue
        mkdir -p "$(dirname "$1/${path}")" && cp -pL "${top}/${path}" "$1/${path}" || return 1
        echo "$path" >> "$1.excludes"
    done < <(cd "$top" && git ls-files -z --others -- ":(literal)${hooks}" 2>/dev/null)
}

# The hooks folder, when a relative core.hooksPath leads out of the repository
# and so does not exist beside a worktree. Prints nothing otherwise.
_outside_hooks() { # worktree
    local top hooks
    hooks=$(git config --type=path core.hooksPath) || return 0
    top=$(git rev-parse --show-toplevel)
    [[ -n "$hooks" && "$hooks" != /* && -d "${top}/${hooks}" && ! -d "$1/${hooks}" ]] || return 0
    (cd "${top}/${hooks}" && pwd -P)
}

# Put private copies of the local inputs into a worktree.
_provide_inputs() { # task id, worktree
    local root top path from
    root=$(_worktree_root)
    top=$(git rev-parse --show-toplevel)
    for from in "${root}/deps-$1" "${root}/deps"; do
        while IFS= read -r -d '' path; do
            [[ ! -e "$2/${path}" ]] || continue
            _copy_folder "${from}/${path}" "$2/${path}" && _relocate "$2/${path}" "$top" "$2" || return 1
            echo "$path" >> "$2.excludes"
            echo "$(_deps_state "$2/${path}" C) ${path}" >> "$2.deps"
        done < <(_deps_in "$from")
    done
    while IFS= read -r -d '' path; do
        [[ ! -e "$2/${path}" ]] || continue
        mkdir -p "$(dirname "$2/${path}")" && cp -pL "${top}/${path}" "$2/${path}" || return 1
        echo "$path" >> "$2.excludes"
    done < <(_local_inputs "$top" files)
}

# Keep the dependency folders a builder changed, for this task's checks.
_keep_changed_deps() { # task id, worktree
    local kept path top
    kept="$(_worktree_root)/deps-$1"
    top=$(git rev-parse --show-toplevel)
    while IFS= read -r -d '' path; do
        ! grep -qxF "$(_deps_state "$2/${path}" C) ${path}" "$2.deps" 2>/dev/null || continue
        mkdir -p "$(dirname "${kept}/${path}")" && mv "$2/${path}" "${kept}/${path}" \
            && _relocate "${kept}/${path}" "$2" "$top" || return 1
    done < <(_local_inputs "$2" deps)
    # A folder the builder deleted is kept as an empty one
    [[ -f "$2.deps" ]] || return 0
    while read -r _ path; do
        [[ -e "$2/${path}" ]] || [[ -e "${kept}/${path}" ]] || mkdir -p "${kept}/${path}" || return 1
    done < "$2.deps"
}

# The task passed: its dependencies are now the run's.
_accept_deps() { # task id
    local root path key
    root=$(_worktree_root)
    [[ -d "${root}/deps-$1" ]] || return 0
    key=$(cat "${root}/deps.key" 2>/dev/null || true)
    rm -f "${root}/deps.key"  # a half-done change is copied again from the checkout
    while IFS= read -r -d '' path; do
        mkdir -p "$(dirname "${root}/deps/${path}")"
        rm -rf "${root}/deps/${path}"
        mv "${root}/deps-$1/${path}" "${root}/deps/${path}"
    done < <(_deps_in "${root}/deps-$1")
    rm -rf "${root}/deps-$1"
    touch "${root}/deps.changed"
    echo "$key" > "${root}/deps.key"
}

# The run is finished: its copies are no longer needed.
inputs_discard() {
    local root
    root=$(_worktree_root)
    rm -rf "${root}"/deps "${root}"/deps-[0-9]* "${root}/deps.key" "${root}/deps.changed"
    rmdir "$root" 2>/dev/null || true
}

# Did a task of this run install something the user's folder doesn't have?
deps_changed() {
    [[ -e "$(_worktree_root)/deps.changed" ]]
}

# A colon-separated list of folders, with those in one folder moved to another
_moved_paths() { # list, from, to
    local entry real out=""
    local -a entries=()
    IFS=: read -r -d '' -a entries <<< "$1:" || true
    for entry in "${entries[@]}"; do
        [[ "$entry" != $'\n' ]] || continue
        if [[ "$entry" == /* ]]; then
            real=$(realpath -m -- "$entry")
            case "$entry/" in "$2"/*) real="$entry" ;; esac
            case "$real/" in "$2"/*) entry="$3${real#"$2"}" ;; esac
        fi
        out+=":${entry}"
    done
    echo "${out#:}"
}

# The environment for a command that runs in a worktree. Search paths into the
# checkout lead to the worktree instead, and so does the virtualenv: the active
# one, or else the nearest at or above the project folder. Sets WORKTREE_ENV, the
# arguments for env.
worktree_env() { # project folder in the worktree
    local top prefix wt dir venv="" name path
    top=$(git rev-parse --show-toplevel)
    prefix=$(git rev-parse --show-prefix)
    prefix="${prefix%/}"
    wt="${1%"${prefix:+/${prefix}}"}"
    path=$(_moved_paths "$PATH" "$top" "$wt")
    WORKTREE_ENV=()
    for name in PYTHONPATH NODE_PATH; do
        [[ -z "${!name:-}" ]] || WORKTREE_ENV+=("${name}=$(_moved_paths "${!name}" "$top" "$wt")")
    done
    if [[ -n "${VIRTUAL_ENV:-}" ]]; then
        dir=$(_moved_paths "$VIRTUAL_ENV" "$top" "$wt")
        if [[ "$dir" != "$VIRTUAL_ENV" ]]; then
            WORKTREE_ENV=(-u VIRTUAL_ENV ${WORKTREE_ENV[@]+"${WORKTREE_ENV[@]}"})
            [[ ! -d "${dir}/bin" ]] || venv="$dir"
        fi
    fi
    dir="$1"
    while [[ -z "$venv" ]]; do
        for name in .venv venv; do
            [[ -n "$venv" ]] || [[ ! -d "${dir}/${name}/bin" ]] || venv="${dir}/${name}"
        done
        [[ "$dir" != "$wt" && "$dir" == */* ]] || break
        dir="${dir%/*}"
    done
    if [[ -n "$venv" ]]; then
        path="${venv}/bin:${path}"
        WORKTREE_ENV+=("VIRTUAL_ENV=${venv}")
    fi
    WORKTREE_ENV+=("PATH=${path}")
}

# _worktree_diff — write everything a builder changed, committed or not.
#   Args: worktree path, output file
_worktree_diff() {
    local wt="$1" out="$2" path
    local -a spec=(':(top)')
    [[ -s "${wt}.base" && -s "${wt}.excludes" ]] || return 1
    while IFS= read -r path; do
        spec+=(":(top,exclude,literal)${path}")
    done < "${wt}.excludes"
    # Filter in the diff, not the add: git add rejects excludes it also ignores.
    git -C "$wt" add -A \
        && git -C "$wt" diff --cached --binary --no-color --no-ext-diff --no-renames \
            --no-relative --src-prefix=a/ --dst-prefix=b/ \
            "$(cat "${wt}.base")" -- "${spec[@]}" > "$out"
}

_worktree_remove() {
    local wt="$1" out
    out=$(git worktree remove --force "$wt" 2>&1) || true
    git worktree prune || true
    if [[ -e "$wt" ]]; then
        echo "  Could not remove the worktree ${wt}: ${out}" >&2
        return 1
    fi
    rm -f "${wt}.excludes" "${wt}.base" "${wt}.started" "${wt}.deps"
}

# Remove a worktree nobody needs anything from. Args: name
worktree_discard() {
    local wt
    wt=$(_worktree_path "$1")
    [[ ! -e "$wt" ]] || _worktree_remove "$wt"
}

# worktree_create — fresh worktree at HEAD for one task.
#   Args: task_id (or task_id-something, for other uses), then optionally
#   "reuse" to start from the last failed attempt, or "checks" to leave out all
#   of SPECTRA's state except the files the checks read
#   Returns non-zero if it could not be set up.
worktree_create() {
    local task_id="$1" reuse="${2:-}" wt work path file
    wt=$(_worktree_path "$task_id")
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
        _worktree_remove "$wt" || return 1
    fi
    # A new attempt starts without what a failed one installed
    [[ "$task_id" == *-* ]] || rm -rf "$(_worktree_root)/deps-${task_id}" || return 1
    git worktree prune
    git rev-parse HEAD > "${wt}.base" || return 1
    state_paths > "${wt}.excludes" || return 1
    rm -f "${wt}.deps"
    git worktree add --quiet --detach "$wt" "$(cat "${wt}.base")" || return 1

    work=$(worktree_workdir "$task_id")
    if [[ "$reuse" == checks ]]; then
        mkdir -p "${work}/.spectra/logs" "${work}/.spectra/signals" || return 1
        for file in plan.md project.yaml verify.yaml; do
            [[ ! -f "${SPECTRA_DIR}/${file}" ]] || cp -p "${SPECTRA_DIR}/${file}" "${work}/.spectra/" || return 1
        done
    else
        mkdir -p "${work}/.claude" || return 1
        _copy_unlinked "$SPECTRA_DIR" "${work}/.spectra" || return 1
        if [[ -f CLAUDE.md ]] && [[ ! -e "${work}/CLAUDE.md" ]] && [[ ! -L "${work}/CLAUDE.md" ]]; then
            cp -pL CLAUDE.md "${work}/CLAUDE.md" || return 1
            echo "$(git rev-parse --show-prefix)CLAUDE.md" >> "${wt}.excludes"
        fi
        if [[ -d .claude/agent-memory ]]; then
            _copy_unlinked .claude/agent-memory "${work}/.claude/agent-memory" || return 1
        fi
    fi
    # Copying dependencies takes time, and a commit without hooks needs none
    if [[ "$task_id" != *-commit ]] || _commit_hooks; then
        _provide_inputs "${task_id%%-*}" "$wt" || return 1
    fi
    [[ "$reuse" == checks ]] || _provide_hooks "$wt" || return 1

    if [[ "$reuse" == reuse ]]; then
        # An attempt whose run was stopped before it was verified
        [[ ! -s "${LOGS_DIR}/task-${task_id}-attempt.patch" ]] || _keep_failed_patch "$task_id"
        path="$(cd "$LOGS_DIR" && pwd)/task-${task_id}-unmerged.patch"
        if [[ -s "$path" ]]; then
            local digest="" base=""
            read -r digest base < "${path%.patch}.meta" 2>/dev/null || true
            if [[ "$digest" != "$(task_digest "$task_id")" ]] || ! git merge-base --is-ancestor "${base:-none}" HEAD 2>/dev/null; then
                echo "  Task ${task_id}: the task or the branch changed since the previous attempt, so it is not reused; see ${path}"
            elif git -C "$wt" apply --whitespace=nowarn "$path" 2>/dev/null; then
                echo "  Task ${task_id}: starting from the previous attempt's work"
            else
                echo "  Task ${task_id}: the previous attempt no longer fits; see ${path}"
            fi
        fi
    fi
    touch "${wt}.started"
}

# Bring back what an agent wrote to its memory. A memory file or folder that is
# a link leads out of the project, so it is left as it is.
worktree_collect_memory() { # worktree name
    local wt work file rel home
    wt=$(_worktree_path "$1")
    work=$(worktree_workdir "$1")
    work="${work%/}"
    home="$(pwd -P)/.claude/agent-memory"
    while IFS= read -r -d '' file; do
        rel="${file#"${work}/.claude/agent-memory/"}"
        if [[ "$(realpath -m -- "${home}/${rel}")" != "${home}/${rel}" ]]; then
            echo "  Not updated, because it is a link: .claude/agent-memory/${rel}"
            continue
        fi
        mkdir -p "$(dirname "${home}/${rel}")" && cp -p "$file" "${home}/${rel}" || return 1
    done < <(find "${work}/.claude/agent-memory" -type f -newer "${wt}.started" -print0 2>/dev/null)
}

# Bring back the task's own reports, its two signals and agent memory. Anything
# else in .spectra (plan, reviews, checkpoints, accepted tasks) is not a
# builder's to write.
_worktree_collect_state() {
    local task_id="$1" wt="$2" work="$3" file rel
    while IFS= read -r -d '' file; do
        rel="${file#"${work}/"}"
        case "$rel" in
            .spectra/signals/STUCK|.spectra/signals/NEGOTIATE)
                # Two builders may raise the same signal; keep both messages.
                cat "$file" >> "${SIGNALS_DIR}/$(basename "$rel")" ;;
            .spectra/logs/task-"${task_id}"-*.md)
                mkdir -p "$(dirname "$rel")"
                cp -a "$file" "$rel" ;;
        esac
    done < <(find "${work}/.spectra" -type f -newer "${wt}.started" -print0 2>/dev/null)
    worktree_collect_memory "$task_id" || true
}

# The attempt failed: keep its patch for the retry, and older ones beside it.
_keep_failed_patch() {
    local attempt="${LOGS_DIR}/task-$1-attempt" kept="${LOGS_DIR}/task-$1-unmerged" n=1
    if [[ ! -s "${attempt}.patch" ]]; then
        rm -f "${attempt}.patch" "${attempt}.meta"
        return 0
    fi
    if [[ -s "${kept}.patch" ]] && ! cmp -s "${attempt}.patch" "${kept}.patch"; then
        while [[ -e "${kept}-${n}.patch" ]]; do n=$((n + 1)); done
        mv "${kept}.patch" "${kept}-${n}.patch"
        mv "${kept}.meta" "${kept}-${n}.meta" 2>/dev/null || true
    fi
    rm -f "${kept}.meta"
    mv "${attempt}.meta" "${kept}.meta" 2>/dev/null || true
    mv "${attempt}.patch" "${kept}.patch"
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
    _worktree_collect_state "$task_id" "$wt" "$work"
    echo "$(task_digest "$task_id") $(cat "${wt}.base")" > "${patch%.patch}.meta"
    if ! _worktree_diff "$wt" "$patch" 2> "${LOGS_DIR}/task-${task_id}-integrate.log"; then
        rm -f "$patch"
        attempt_failed "$task_id" "The changes in ${wt} could not be read. See ${LOGS_DIR}/task-${task_id}-integrate.log."
        return 1
    fi
    git -C "$wt" rev-list "$(cat "${wt}.base")..HEAD" > "${LOGS_DIR}/task-${task_id}-attempt.commits" 2>/dev/null || true
    if ! _keep_changed_deps "$task_id" "$wt"; then
        attempt_failed "$task_id" "The dependencies the builder installed in ${wt} could not be kept."
        return 1
    fi
    _worktree_remove "$wt" || true  # already reported; the next attempt needs it gone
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

# Make the commit for a patch, away from the checkout. Prints its ID.
#   Args: task_id, patch, title, log
_commit_apart() {
    local name="$1-commit" patch="$2" title="$3" log="$4" wt sha="" ignore branch="" base n=1
    wt=$(_worktree_path "$name")
    ignore="${wt}.ignore"
    # The first is left over from a run that was killed
    if ! { worktree_discard "$name" && worktree_create "$name"; } > "$log" 2>&1; then
        echo "No worktree could be created for the commit." >> "$log"
        return 1
    fi
    base=$(cat "${wt}.base")
    # Hooks may look at the branch name. The run branch itself is checked out
    # already, so use a temporary one that starts with the same name. Creating
    # it fails if it exists: it must not be anybody else's.
    while [[ $n -le 20 ]]; do
        branch="${BRANCH_NAME}-task-${name}-$$-${n}"
        git update-ref "refs/heads/${branch}" "$base" "" 2> "$log" && break
        branch=""
        n=$((n + 1))
    done
    if [[ -z "$branch" ]] || ! git -C "$wt" -c core.hooksPath=/dev/null checkout -q "$branch" 2>> "$log"; then
        echo "No temporary branch could be created for the commit." >> "$log"
    elif ! git -C "$wt" apply --index --whitespace=nowarn "$patch" 2> "$log"; then
        echo "The changes do not fit the current code. Another task built at the same time probably changed the same lines." >> "$log"
    else
        # A hook may run git add: keep SPECTRA's state and the copied
        # dependencies out of it, whether git tracks or ignores them or not.
        local -a kept_out=()
        mapfile -t kept_out < <(sed 's|^|:(top,literal)|' "${wt}.excludes")
        git -C "$wt" ls-files -z -- "${kept_out[@]}" \
            | git -C "$wt" update-index -z --skip-worktree --stdin
        {
            cat "$(git config --type=path core.excludesFile || echo "${XDG_CONFIG_HOME:-${HOME}/.config}/git/ignore")" 2>/dev/null || true
            sed 's|^|/|' "${wt}.excludes"
        } > "$ignore"
        worktree_env "$(_project_in "$wt")"
        local -a hooks=()
        mapfile -t hooks < <(_outside_hooks "$wt" | sed 's|^|core.hooksPath=|')
        if ! env "${WORKTREE_ENV[@]}" git -C "$wt" ${hooks[@]+-c "${hooks[@]}"} -c core.excludesFile="$ignore" commit -q -m "$title" > "$log" 2>&1; then
            echo "git refused the commit (pre-commit hook or git configuration)." >> "$log"
        else
            sha=$(git rev-parse "refs/heads/${branch}")
            if [[ "$(git rev-parse -q --verify "${sha}^" || true)" != "$base" ]]; then
                echo "The commit is not a single commit on top of ${base}. It is on ${branch}." >> "$log"
                sha=""
            fi
        fi
    fi
    rm -f "$ignore"
    _worktree_remove "$wt" || true
    # Delete the branch only while it is exactly as this function left it
    if [[ -n "$branch" ]] && ! git update-ref -d "refs/heads/${branch}" "${sha:-$base}" 2>> "$log"; then
        echo "  Kept the temporary branch ${branch}: something else changed it." >&2
    fi
    [[ -n "$sha" ]] && echo "$sha"
}

# candidate_commit — put one attempt on the run branch, to be verified.
#   Args: task_id, title
#   Returns 1 when the attempt failed (see ATTEMPT_FAILED_<id>), and 2, with the
#   reason in CANDIDATE_WHY, when the run must stop.
candidate_commit() {
    local task_id="$1" title="$2" patch log path tip journal="${SIGNALS_DIR}/CANDIDATE"
    patch="$(cd "$LOGS_DIR" && pwd)/task-${task_id}-attempt.patch"
    log="$(cd "$LOGS_DIR" && pwd)/task-${task_id}-integrate.log"
    CANDIDATE_BASE=$(git rev-parse HEAD)
    CANDIDATE_SHA="$CANDIDATE_BASE"
    tip="${RUN_TIP:-$CANDIDATE_BASE}"
    CANDIDATE_WHY="The checkout must be on ${BRANCH_NAME} at commit ${tip:0:12}, without changes to tracked files."
    if [[ "$CANDIDATE_BASE" != "$tip" ]] || ! candidate_intact > /dev/null; then
        return 2
    fi
    if [[ -s "$patch" ]]; then
        if ! CANDIDATE_SHA=$(_commit_apart "$task_id" "$patch" "feat(task-${task_id}): ${title}" "$log"); then
            CANDIDATE_SHA="$CANDIDATE_BASE"
            attempt_failed "$task_id" "$(tail -20 "$log")"
            return 1
        fi
        if ! path=$(in_the_way "$CANDIDATE_BASE" "$CANDIDATE_SHA"); then
            CANDIDATE_WHY="git could not list the files that commit ${CANDIDATE_SHA} adds."
            return 2
        elif [[ -n "$path" ]]; then
            attempt_failed "$task_id" "The task's files need the place of ${path}, which is in the checkout but not in git."
            return 1
        fi

        # Written before the branch moves, so a restart knows exactly what is
        # ours. Without it the branch must not move.
        if ! printf '%s %s %s %s\n' "$task_id" "$CANDIDATE_BASE" "$BRANCH_NAME" "$CANDIDATE_SHA" > "${journal}.new" \
            || ! mv "${journal}.new" "$journal" \
            || [[ "$(cat "$journal")" != "${task_id} ${CANDIDATE_BASE} ${BRANCH_NAME} ${CANDIDATE_SHA}" ]]; then
            CANDIDATE_WHY="${journal} could not be written, so commit ${CANDIDATE_SHA} was not put on the branch."
            return 2
        fi
        # Only a fast-forward, which also refuses to touch files with local
        # changes, and here ignored files too
        if ! on_run_branch || ! git -c core.hooksPath=/dev/null merge -q --ff-only --no-overwrite-ignore "$CANDIDATE_SHA" > "$log" 2>&1; then
            [[ "$(git rev-parse HEAD)" == "$CANDIDATE_SHA" ]] || rm -f "$journal"
            # RATIONALE: the loop reads CANDIDATE_WHY
            # shellcheck disable=SC2034
            CANDIDATE_WHY="${BRANCH_NAME} could not move to commit ${CANDIDATE_SHA}: $(tail -5 "$log" 2>/dev/null)"
            return 2
        fi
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

# Called once the task is recorded as verified.
candidate_accept() {
    # RATIONALE: the loop compares RUN_TIP with HEAD before finishing
    # shellcheck disable=SC2034
    RUN_TIP="$CANDIDATE_SHA"
    _accept_deps "$1"
    rm -f "${SIGNALS_DIR}/CANDIDATE" "${LOGS_DIR}/task-$1-attempt".{patch,meta}
}

# candidate_reject — take the candidate back off the branch, keeping its patch.
#   Nothing of the user's is overwritten: returns 1, having changed nothing,
#   when the checkout is not as the loop left it.
candidate_reject() {
    local task_id="$1" path
    if [[ "$CANDIDATE_SHA" != "$CANDIDATE_BASE" ]]; then
        candidate_intact || return 1
        # Files the commit removed come back: not over the user's
        path=$(in_the_way "$CANDIDATE_SHA" "$CANDIDATE_BASE") || return 1
        if [[ -n "$path" ]]; then
            echo "${path} is in the way: it is in the checkout but not in git."
            return 1
        fi
        git reset -q --keep "$CANDIDATE_BASE" || return 1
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
    if [[ "$head" == "$CANDIDATE_BASE" ]]; then
        rm -f "$journal"
        return 0
    elif [[ -n "$CANDIDATE_SHA" ]] && [[ "$(verified_commit "$task_id")" == "$CANDIDATE_SHA" ]]; then
        # Verified and recorded; only the bookkeeping was cut short
        structured_plan_set_status "$task_id" "complete"
        _accept_deps "$task_id"
        rm -f "$journal"
        return 0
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
