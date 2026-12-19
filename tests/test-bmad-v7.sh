#!/usr/bin/env bash
set -euo pipefail

# SPECTRA Test: BMad Method V7 ticket trees in spectra-plan --from-bmad

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export SPECTRA_HOME
SPECTRA_HOME="$(dirname "${SCRIPT_DIR}")"
PLAN="${SPECTRA_HOME}/bin/spectra-plan.sh"

PASS=0
FAIL=0
SKIP=0
pass() { echo "  PASS  $1"; PASS=$((PASS + 1)); }
fail() { echo "  FAIL  $1"; FAIL=$((FAIL + 1)); }
has() { if grep -qF -- "$2" <<< "$OUT"; then pass "$1"; else fail "$1 (missing: $2)"; fi; }
hasnt() { if grep -qF -- "$2" <<< "$OUT"; then fail "$1 (unexpected: $2)"; else pass "$1"; fi; }
succeeded() { if [[ $RC -eq 0 ]]; then pass "$1"; else fail "$1 (rc=$RC): $OUT"; fi; }
refused() { if [[ $RC -ne 0 ]]; then pass "$1"; else fail "$1 (rc=0)"; fi; }

tmp_root=$(mktemp -d)
trap 'rm -rf "${tmp_root}"' EXIT

run_plan() { # project dir, extra args
    local dir="$1"; shift
    set +e
    OUT=$(cd "$dir" && "$PLAN" --from-bmad --skip-discovery --show-prompt "$@" 2>&1 < /dev/null)
    RC=$?
    set -e
}

story() { # path id title refined [extra frontmatter line]
    mkdir -p "$(dirname "$1")"
    printf -- '---\nid: %s\ntype: story\ntitle: "%s"\nrefined: %s\n%s\n---\n# %s\n\n## Requirements\n- REQ-01: WHEN asked, the app shall respond.\n' \
        "$2" "$3" "$4" "${5:-}" "$3" > "$1"
}

# ── A nested initiative whose build order differs from alphabetical order ──
P="${tmp_root}/shop"
I="${P}/_bmad-output/initiative-shop"
PAY="${I}/tickets/epic-pay"
CART="${I}/tickets/epic-cart"
mkdir -p "${P}/.spectra" "${I}/prd-shop" "${I}/arch-spine-shop" "${PAY}/tickets" "${CART}/tickets"
echo '# Shop' > "${I}/initiative-shop.md"
echo '# PRD' > "${I}/prd-shop/prd-shop.md"
echo '# Arch' > "${I}/arch-spine-shop/arch-spine-shop.md"
echo '- INV-1: never charge twice' > "${PAY}/epic-pay.md"
echo '# Cart' > "${CART}/epic-cart.md"
printf '[[epic]]\nid = 1\nslug = "epic-pay"\n[[epic]]\nid = 2\nslug = "epic-cart"\n' > "${I}/tickets/tickets.toml"
cat > "${PAY}/tickets/tickets.toml" <<'TOML'
[[entry]]
id = 2
title = "Zero total"
[[entry]]
id = 1
title = "Apple Pay"
after = [2]
[[entry]]
id = 3
title = "Refunds"
TOML
story "${PAY}/tickets/story-zero-total.md" 2 "Zero total" true
story "${PAY}/tickets/story-apple-pay.md" 1 "Apple Pay" true
story "${CART}/tickets/story-guest-cart.md" 1 "Guest cart" true
story "${CART}/tickets/story-old-cart.md" 2 "Old cart" true
story "${CART}/tickets/story-draft.md" 3 "Draft" false
printf -- '---\nticket: 2\nstatus: built\n---\n# plan\n' > "${CART}/tickets/story-old-cart-plan.md"

run_plan "$P"
succeeded "V7 tree imports"
has "counts only open, refined stories" "Stories: 3"
has "reads the epic file (invariants live there)" "epic-pay/epic-pay.md"
has "reads the PRD" "prd-shop/prd-shop.md"
has "reads the architecture" "arch-spine-shop/arch-spine-shop.md"
has "keeps dependencies" "[after: 2]"
has "reports the entry with no story file" "Refunds"
has "reports the unrefined story" "story-draft.md: not refined"
hasnt "leaves out built stories" "story-old-cart.md"
hasnt "never treats a build plan as a story" "story-old-cart-plan.md"
ORDER=$(grep -oE '^- epic-[a-z]+ ticket [0-9]+' <<< "$OUT" | tr '\n' ';')
if [[ "$ORDER" == "- epic-pay ticket 2;- epic-pay ticket 1;- epic-cart ticket 1;" ]]; then
    pass "follows tickets.toml build order"
else
    fail "build order: ${ORDER}"
fi

# ── Two open efforts: ask, unless configured or named ──
story "${P}/_bmad-output/epic-blog/tickets/story-post.md" 1 "Post" true
run_plan "$P"
refused "refuses to guess between two efforts"
has "lists the choices" "--bmad-dir _bmad-output/epic-blog"
run_plan "$P" --bmad-dir _bmad-output/epic-blog
has "--bmad-dir picks one" "Stories: 1"
mkdir -p "${P}/_bmad/custom"
printf '[core]\noutput_folder = "{project-root}/_bmad-output"\nactive_initiative = "wrong"\n' > "${P}/_bmad/config.toml"
printf '[core]\nactive_initiative = "epic-blog"\n' > "${P}/_bmad/custom/config.user.toml"
run_plan "$P"
has "active_initiative picks one, personal config wins" "Source:  BMAD (_bmad-output/epic-blog/)"

# ── Nothing left to plan ──
D="${tmp_root}/finished"
mkdir -p "${D}/.spectra"
story "${D}/_bmad-output/epic-a/tickets/story-a.md" 1 "A" true "status: done"
run_plan "$D"
refused "stops when every story is finished"
has "says why" "no open, refined BMad tickets"

# ── Older layout still works ──
L="${tmp_root}/legacy"
mkdir -p "${L}/.spectra" "${L}/bmad/stories"
printf '# Story 1\n## Acceptance Criteria\n- works\n' > "${L}/bmad/stories/001.md"
run_plan "$L"
has "pre-V7 bmad/ directory still imports" "Stories: 1"
hasnt "pre-V7 prompt has no V7 rules" "BMad V7 tickets"

# ── spectra-assess notices V7 projects ──
OUT=$(cd "$D" && "${SPECTRA_HOME}/bin/spectra-assess.sh" --non-interactive --track bmad_method 2>&1 < /dev/null || true)
has "spectra-assess detects _bmad-output" "BMAD directory detected"

echo ""
echo "  bmad-v7: ${PASS} passed, ${FAIL} failed, ${SKIP} skipped"
echo "SPECTRA_TEST_RESULT suite=bmad-v7 pass=${PASS} fail=${FAIL} skip=${SKIP} total=$((PASS + FAIL + SKIP))"
[[ ${FAIL} -eq 0 ]]
