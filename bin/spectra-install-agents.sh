#!/usr/bin/env bash
set -euo pipefail

# Copy SPECTRA's agent definitions to where Claude Code looks for them.
# `claude --agent spectra-builder` only finds files in its own agents directory.

SCRIPT_DIR="$(cd -- "${BASH_SOURCE[0]%/*}" && pwd)"
SPECTRA_HOME="${SPECTRA_HOME:-${SCRIPT_DIR%/*}}"
TARGET_DIR="${CLAUDE_CONFIG_DIR:-${HOME}/.claude}/agents"

usage() {
    cat <<'USAGE'
Usage: spectra-install-agents.sh [--check]

Copies agents/spectra-*.md into ~/.claude/agents (or $CLAUDE_CONFIG_DIR/agents).
An installed file with different content is kept next to it as *.bak-<time>.

  --check   Change nothing. Exit 0 if all are installed and current,
            1 if any is missing, 3 if all are there but some differ.
USAGE
}

CHECK_ONLY=false
case "${1:-}" in
    "") ;;
    --check) CHECK_ONLY=true ;;
    -h|--help) usage; exit 0 ;;
    *) echo "ERROR: unknown option: $1" >&2; usage >&2; exit 2 ;;
esac

# Only shell builtins up to here: spectra-doctor runs --check without a PATH.
missing=()
outdated=()
for source_file in "${SPECTRA_HOME}"/agents/spectra-*.md; do
    if [[ ! -f "${source_file}" ]]; then
        echo "ERROR: no agent definitions in ${SPECTRA_HOME}/agents" >&2
        exit 2
    fi
    name="${source_file##*/}"
    if [[ ! -f "${TARGET_DIR}/${name}" ]]; then
        missing+=("${name%.md}")
    elif [[ "$(<"${source_file}")" != "$(<"${TARGET_DIR}/${name}")" ]]; then
        outdated+=("${name%.md}")
    fi
done

if [[ "${CHECK_ONLY}" == true ]]; then
    [[ ${#missing[@]} -eq 0 ]] || echo "not installed in ${TARGET_DIR}: ${missing[*]}"
    [[ ${#outdated[@]} -eq 0 ]] || echo "different from SPECTRA's copy in ${TARGET_DIR}: ${outdated[*]}"
    [[ ${#missing[@]} -eq 0 ]] || exit 1
    [[ ${#outdated[@]} -eq 0 ]] || exit 3
    echo "installed in ${TARGET_DIR}"
    exit 0
fi

mkdir -p "${TARGET_DIR}"
stamp=$(date +%Y%m%d-%H%M%S)
for agent in "${outdated[@]}"; do
    cp -p "${TARGET_DIR}/${agent}.md" "${TARGET_DIR}/${agent}.md.bak-${stamp}"
    echo "Kept the previous ${agent}.md as ${agent}.md.bak-${stamp}"
done
for agent in "${missing[@]}" "${outdated[@]}"; do
    cp "${SPECTRA_HOME}/agents/${agent}.md" "${TARGET_DIR}/${agent}.md"
done
echo "Agents: ${#missing[@]} added, ${#outdated[@]} updated in ${TARGET_DIR}"
