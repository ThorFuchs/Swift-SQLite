#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Fails if a public or open declaration in Sources/ has no `///` doc comment.

DocC warns about broken links but not about missing comments, so this check keeps
the promise that every public symbol is documented. Witnesses whose meaning comes
from the protocol (`description`, `debugDescription`, `==`, `<`, `hash(into:)`)
are exempt; DocC shows the protocol's documentation for them.
"""
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parent.parent
DECLARATION = re.compile(r"^(?:@[\w.]+(?:\([^)]*\))?\s+)*(?:public|open)\s+(?!import\b|extension\b)")
EXEMPT = re.compile(
    r"\b(?:var description\b|var debugDescription\b|static func (?:==|<)\s|func hash\(into)"
)

def undocumented(path: Path) -> list[str]:
    lines = path.read_text().splitlines()
    found = []
    for index, line in enumerate(lines):
        text = line.strip()
        if not DECLARATION.match(text) or EXEMPT.search(text):
            continue
        above = index - 1
        while above >= 0 and lines[above].strip().startswith("@"):
            above -= 1
        if above < 0 or not lines[above].strip().startswith("///"):
            found.append(f"{path.relative_to(ROOT)}:{index + 1}: {text[:100]}")
    return found

def main() -> int:
    sources = sorted(p for p in (ROOT / "Sources").rglob("*.swift") if "CSQLite" not in p.parts[-2])
    problems = [item for path in sources for item in undocumented(path)]
    for problem in problems:
        print(f"error: missing doc comment: {problem}")
    if problems:
        print(f"{len(problems)} public declaration(s) without a doc comment")
        return 1
    print(f"doc comments: every public declaration in {len(sources)} files is documented")
    return 0

if __name__ == "__main__":
    sys.exit(main())
