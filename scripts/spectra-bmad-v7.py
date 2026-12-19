#!/usr/bin/env python3
"""Read a BMad Method V7 ticket tree for spectra-plan --from-bmad.

V7 writes nested containers (program-*/initiative-*/epic-*) whose breakdown
lives in tickets/, ordered by tickets/tickets.toml. Live status lives in the
build plan beside each story, not in the story itself.

Commands:
  locate        Print the V7 output directory for the current project.
                Exit 3 when the project has none.
  collect DIR   Print tab-separated records for the open, refined tickets:
                  STORY path | CONTEXT path | PRD path | ARCH path | UX path
                  ORDER text | WARN text
                Exit 3 when DIR is not a V7 tree, 2 when it is one but no plan
                can be made from it (reason on stderr).
"""

import re
import sys
from pathlib import Path

try:
    import tomllib
except ImportError:  # Python < 3.11
    tomllib = None

CONTAINER = re.compile(r"^(program|initiative|epic)-.+")
LEAF = re.compile(r"^(story|bug|spike)-.+\.md$")
FINISHED = {"done", "dropped", "built", "in-review"}


class TreeError(Exception):
    """The tree is V7, but cannot be planned from as it stands."""


def load_toml(path):
    if not path.is_file():
        return {}
    if tomllib is None:
        raise TreeError("reading BMad V7 projects needs Python 3.11 or newer")
    try:
        return tomllib.loads(path.read_text(encoding="utf-8-sig"))
    except (tomllib.TOMLDecodeError, UnicodeDecodeError) as error:
        raise TreeError(f"cannot parse {path}: {error}") from error


def frontmatter(path):
    """Top-level scalar frontmatter keys; nested YAML is ignored."""
    lines = path.read_text(encoding="utf-8-sig").splitlines()
    if not lines or lines[0].strip() != "---":
        return {}
    data = {}
    for line in lines[1:]:
        if line.strip() == "---":
            break
        match = re.match(r"^([A-Za-z_][\w-]*):\s*(.*)$", line)
        if match:
            value = re.sub(r"\s+#.*$", "", match.group(2)).strip()
            data[match.group(1)] = value.strip("\"'")
    return data


def locate():
    core = {}
    for name in ("config.toml", "custom/config.toml", "custom/config.user.toml"):
        core.update(load_toml(Path("_bmad") / name).get("core", {}))
    folder = str(core.get("output_folder") or "_bmad-output")
    folder = folder.replace("{project-root}/", "")
    root = Path(folder)
    if core.get("active_initiative"):
        root = root / str(core["active_initiative"])
        if not root.is_dir():
            raise TreeError(f"active_initiative points at {root}, which does not exist")
    return root if root.is_dir() else None


def containers(folder):
    if not folder.is_dir():
        return []
    return sorted(p for p in folder.iterdir() if p.is_dir() and CONTAINER.match(p.name))


def plan_for(leaf, meta):
    candidates = [leaf.with_name(f"{leaf.stem}-plan.md")]
    if meta.get("id"):
        candidates.insert(0, leaf.with_name(f"{leaf.stem}-{meta['id']}-plan.md"))
    return next((p for p in candidates if p.is_file()), None)


class Collector:
    def __init__(self):
        self.stories, self.context, self.order, self.warnings = [], [], [], []

    def add_leaves(self, folder, label, entries):
        """Select the open tickets of one tickets/ or backlog/ folder."""
        leaves = []
        if folder.is_dir():
            for path in sorted(folder.iterdir()):
                if LEAF.match(path.name) and not path.name.endswith("-plan.md"):
                    leaves.append((path, frontmatter(path)))
        rank = {str(entry.get("id")): n for n, entry in enumerate(entries)}
        by_id = {str(entry.get("id")): entry for entry in entries}
        leaves.sort(key=lambda item: rank.get(item[1].get("id"), len(rank)))

        found = False
        for path, meta in leaves:
            plan = plan_for(path, meta)
            status = (frontmatter(plan).get("status") if plan else "") or meta.get("status", "")
            if status in FINISHED:
                continue
            if status == "blocked":
                self.warnings.append(f"Skipped {path}: blocked in BMad.")
                continue
            if meta.get("refined", "").lower() == "false":
                self.warnings.append(f"Skipped {path}: not refined yet.")
                continue
            found = True
            self.stories.append(path)
            entry = by_id.get(meta.get("id"), {})
            after = entry.get("after", meta.get("after", ""))
            if isinstance(after, list):
                after = ", ".join(str(item) for item in after)
            title = meta.get("title") or entry.get("title") or path.stem
            line = f"{label} ticket {meta.get('id', '?')} ({path.name}): {title}"
            after = str(after).strip("[] ")
            self.order.append(line + (f" [after: {after}]" if after else ""))

        known = {meta.get("id") for _, meta in leaves}
        for entry in entries:
            if str(entry.get("id")) not in known:
                self.warnings.append(
                    f"Skipped {label} ticket {entry.get('id')} "
                    f"({entry.get('title', 'untitled')}): no story file yet."
                )
        return found

    def walk(self, container):
        """Collect a container; returns whether it holds open tickets."""
        tickets = container / "tickets"
        table = load_toml(tickets / "tickets.toml")
        position = len(self.context)
        found = self.add_leaves(tickets, container.name, table.get("entry", []))

        listed = [c.get("slug") for key in ("initiative", "epic") for c in table.get(key, [])]
        children = containers(tickets)
        children.sort(key=lambda p: listed.index(p.name) if p.name in listed else len(listed))
        for child in children:
            found = self.walk(child) or found

        if found:
            own = []
            spec = container / f"{container.name}.md"
            if spec.is_file():
                own.append(("CONTEXT", spec))
            for kind, prefix in (("PRD", "prd-"), ("ARCH", "arch-"), ("UX", "ux-")):
                for run in sorted(container.glob(f"{prefix}*/")):
                    main = run / f"{run.name}.md"
                    docs = [main] if main.is_file() else sorted(run.glob("[!.]*.md"))
                    own.extend((kind, doc) for doc in docs)
            self.context[position:position] = own
        return found


def collect(root):
    if CONTAINER.match(root.resolve().name):
        tops = [root]
    else:
        tops = containers(root)
    backlog = root / "backlog"
    if not tops and not backlog.is_dir():
        return None

    active = []
    result = Collector()
    for top in tops:
        one = Collector()
        if one.walk(top):
            active.append((top, one))
        else:
            result.warnings.extend(one.warnings)
    if len(active) > 1:
        names = "\n".join(f"  --bmad-dir {top}" for top, _ in active)
        raise TreeError(f"several BMad efforts have open tickets. Pick one:\n{names}")
    if active:
        active[0][1].warnings[:0] = result.warnings
        result = active[0][1]
    else:
        result.add_leaves(backlog, "backlog", [])
    if not result.stories:
        detail = "".join(f"\n  {warning}" for warning in result.warnings)
        raise TreeError(f"no open, refined BMad tickets in {root}.{detail}")
    return result


def main(argv):
    try:
        if argv[1:] == ["locate"]:
            root = locate()
            if root is None:
                return 3
            print(root)
            return 0
        if len(argv) == 3 and argv[1] == "collect":
            result = collect(Path(argv[2]))
            if result is None:
                return 3
            rows = [("STORY", p) for p in result.stories] + result.context
            rows += [("ORDER", text) for text in result.order]
            rows += [("WARN", text) for text in result.warnings]
            for kind, value in rows:
                print(f"{kind}\t{value}")
            return 0
    except TreeError as error:
        print(f"Error: {error}", file=sys.stderr)
        return 2
    print(__doc__, file=sys.stderr)
    return 64


if __name__ == "__main__":
    sys.exit(main(sys.argv))
