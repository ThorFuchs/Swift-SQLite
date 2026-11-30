#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Writes the DocC diagrams as SVG, each in a light and a dark variant.

DocC can't render Mermaid, so the catalog's diagrams are plain SVG files generated
here; the README shows the same diagrams as Mermaid. Run it after changing a
diagram: python3 Scripts/render-diagrams.py
"""
from pathlib import Path

OUT = Path(__file__).resolve().parent.parent / "Sources/SQLiteSwift/SQLiteSwift.docc/Resources"

THEMES = {
    "": dict(bg="#ffffff", box="#f4f6fa", stroke="#5b6b82", text="#1d2633", muted="#5b6b82",
             accent="#e8f1ff", accentStroke="#2f6fd6", good="#e7f6ec", goodStroke="#2e8a4e",
             warn="#fff4e0", warnStroke="#c27a00", bad="#fdeceb", badStroke="#c2412f"),
    "~dark": dict(bg="#1c1f24", box="#272c34", stroke="#8b98ab", text="#e6eaf0", muted="#9aa6b8",
                  accent="#1e3254", accentStroke="#6ea2ff", good="#183324", goodStroke="#5cc581",
                  warn="#3a2e14", warnStroke="#f0b44c", bad="#3d1f1c", badStroke="#f07a68"),
}
FONT = "-apple-system, BlinkMacSystemFont, 'Helvetica Neue', Helvetica, Arial, sans-serif"


class Diagram:
    def __init__(self, width, height, title):
        self.width, self.height, self.title, self.items = width, height, title, []

    def box(self, x, y, w, h, lines, kind="box", mono=False, radius=8):
        self.items.append(("box", x, y, w, h, lines, kind, mono, radius))

    def cylinder(self, x, y, w, h, lines):
        self.items.append(("cyl", x, y, w, h, lines))

    def arrow(self, points, label=None, label_at=None, dashed=False):
        self.items.append(("arrow", points, label, label_at, dashed))

    def text(self, x, y, value, anchor="middle", muted=False, size=12, bold=False):
        self.items.append(("text", x, y, value, anchor, muted, size, bold))

    def render(self, t):
        fill = {"box": (t["box"], t["stroke"]), "accent": (t["accent"], t["accentStroke"]),
                "good": (t["good"], t["goodStroke"]), "warn": (t["warn"], t["warnStroke"]),
                "bad": (t["bad"], t["badStroke"])}
        out = [f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {self.width} {self.height}" '
               f'width="{self.width}" height="{self.height}" role="img" aria-label="{self.title}">',
               f"<title>{self.title}</title>",
               f'<defs><marker id="arrow" viewBox="0 0 10 10" refX="9" refY="5" markerWidth="7" '
               f'markerHeight="7" orient="auto-start-reverse"><path d="M0,0 L10,5 L0,10 z" '
               f'fill="{t["stroke"]}"/></marker></defs>',
               f'<rect width="100%" height="100%" fill="{t["bg"]}"/>',
               f'<g font-family="{FONT}" font-size="12" fill="{t["text"]}">']
        for item in self.items:
            kind = item[0]
            if kind == "box":
                _, x, y, w, h, lines, style, mono, radius = item
                f, s = fill[style]
                out.append(f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="{radius}" '
                           f'fill="{f}" stroke="{s}" stroke-width="1.5"/>')
                out += self._lines(x + w / 2, y + h / 2, lines, t, mono)
            elif kind == "cyl":
                _, x, y, w, h, lines = item
                e = 9
                out.append(f'<path d="M{x},{y + e} a{w / 2},{e} 0 0 1 {w},0 v{h - 2 * e} '
                           f'a{w / 2},{e} 0 0 1 {-w},0 z" fill="{t["box"]}" stroke="{t["stroke"]}" '
                           f'stroke-width="1.5"/>')
                out.append(f'<path d="M{x},{y + e} a{w / 2},{e} 0 0 0 {w},0" fill="none" '
                           f'stroke="{t["stroke"]}" stroke-width="1.5"/>')
                out += self._lines(x + w / 2, y + h / 2 + 4, lines, t, False)
            elif kind == "arrow":
                _, points, label, label_at, dashed = item
                path = " ".join(("M" if i == 0 else "L") + f"{px},{py}" for i, (px, py) in enumerate(points))
                dash = ' stroke-dasharray="5 4"' if dashed else ""
                out.append(f'<path d="{path}" fill="none" stroke="{t["stroke"]}" stroke-width="1.5"'
                           f'{dash} marker-end="url(#arrow)"/>')
                if label:
                    lx, ly = label_at or points[0]
                    out.append(f'<text x="{lx}" y="{ly}" text-anchor="middle" font-size="11" '
                               f'fill="{t["muted"]}">{label}</text>')
            elif kind == "text":
                _, x, y, value, anchor, muted, size, bold = item
                weight = ' font-weight="600"' if bold else ""
                color = t["muted"] if muted else t["text"]
                out.append(f'<text x="{x}" y="{y}" text-anchor="{anchor}" font-size="{size}"'
                           f'{weight} fill="{color}">{value}</text>')
        out.append("</g></svg>")
        return "\n".join(out) + "\n"

    @staticmethod
    def _lines(cx, cy, lines, t, mono):
        rows = []
        top = cy - (len(lines) - 1) * 8
        for i, line in enumerate(lines):
            bold = i == 0
            family = ' font-family="SFMono-Regular, Menlo, Consolas, monospace"' if mono and not bold else ""
            weight = ' font-weight="600"' if bold else ""
            color = t["text"] if bold else t["muted"]
            size = 12.5 if bold else 11
            rows.append(f'<text x="{cx}" y="{top + i * 16 + 4}" text-anchor="middle" font-size="{size}"'
                        f'{weight}{family} fill="{color}">{line}</text>')
        return rows


def architecture():
    d = Diagram(760, 300, "SQLiteDatabase: one writer and a pool of readers, each on its own thread")
    d.box(20, 60, 150, 70, ["write { tx in … }", "your async tasks"], "accent")
    d.box(20, 170, 150, 70, ["read { tx in … }", "your async tasks"], "accent")
    d.box(210, 30, 170, 240, ["", ""], "box", radius=12)
    d.text(295, 52, "SQLiteDatabase", bold=True, size=13)
    d.box(225, 70, 140, 50, ["writer slot", "1, FIFO waiters"], "box")
    d.box(225, 180, 140, 50, ["reader slots", "4 by default"], "box")
    d.text(295, 255, "waits count against the deadline", muted=True, size=10.5)
    d.box(420, 60, 170, 70, ["writer thread", "BEGIN IMMEDIATE", "synchronous=FULL"], "good")
    for i in range(3):
        d.box(420 + i * 6, 160 + i * 6, 170, 70, ["reader threads", "WAL snapshot reads", ""] if i == 2 else ["", ""], "good")
    d.cylinder(630, 100, 110, 110, ["database", "file + WAL"])
    d.arrow([(170, 95), (225, 95)])
    d.arrow([(170, 205), (225, 205)])
    d.arrow([(365, 95), (420, 95)])
    d.arrow([(365, 205), (420, 205)])
    d.arrow([(590, 95), (612, 95), (612, 130), (630, 130)])
    d.arrow([(602, 210), (612, 210), (612, 180), (630, 180)])
    d.text(380, 290, "No SQLite call runs on the cooperative pool; close() joins every thread.", muted=True, size=11)
    return d


def commit_outcomes():
    d = Diagram(790, 330, "How a write ends: committed, not committed, or unknown until resolved")
    d.box(20, 130, 130, 60, ["write { … }", "body runs"], "accent")
    d.box(200, 30, 170, 60, ["body throws, cancel,", "deadline or budget"], "box")
    d.box(200, 130, 170, 60, ["COMMIT", "issued"], "box")
    d.box(430, 20, 150, 50, ["rolled back", "throws: not committed"], "bad")
    d.box(430, 100, 150, 50, ["committed", "write returns"], "good")
    d.box(430, 180, 150, 50, ["COMMIT failed,", "transaction still open"], "box")
    d.box(430, 260, 150, 50, ["COMMIT failed,", "transaction ended"], "warn")
    d.box(615, 180, 155, 50, ["rolled back", "typed error"], "bad")
    d.box(615, 260, 155, 50, ["outcome unknown", "resolveCommit decides"], "warn")
    d.arrow([(150, 150), (175, 150), (175, 60), (200, 60)])
    d.arrow([(150, 170), (200, 170)])
    d.arrow([(370, 60), (400, 60), (400, 45), (430, 45)])
    d.arrow([(370, 160), (400, 160), (400, 125), (430, 125)])
    d.arrow([(370, 160), (400, 160), (400, 205), (430, 205)])
    d.arrow([(370, 160), (400, 160), (400, 285), (430, 285)])
    d.arrow([(580, 205), (615, 205)])
    d.arrow([(580, 285), (615, 285)])
    d.text(692, 324, "with a fresh read", muted=True, size=10.5)
    return d


def sealing():
    d = Diagram(760, 200, "Sealing a rollback store and reading it as an immutable, confined source")
    steps = [
        (["rollbackStore(path:)", "private staging file"], "accent"),
        (["write", "migrations, data"], "box"),
        (["vacuum(into:)", "rollback mode, synced"], "box"),
        (["SQLiteSource", ".immutable, confined"], "good"),
        (["quickCheck()", "then read { … }"], "good"),
    ]
    w, gap, x = 124, 30, 18
    for i, (lines, kind) in enumerate(steps):
        d.box(x, 50, w, 64, lines, kind)
        if i < len(steps) - 1:
            d.arrow([(x + w, 82), (x + w + gap, 82)])
        x += w + gap
    d.text(380, 150, "Writer side: one connection, journal_mode=DELETE, synchronous=EXTRA.", muted=True, size=11)
    d.text(380, 170, "Reader side: read-only, no locks or sidecar files; only SELECT on declared tables.", muted=True, size=11)
    return d


def main():
    OUT.mkdir(parents=True, exist_ok=True)
    for name, build in [("architecture", architecture), ("commit-outcomes", commit_outcomes), ("sealing", sealing)]:
        diagram = build()
        for suffix, theme in THEMES.items():
            (OUT / f"{name}{suffix}.svg").write_text(diagram.render(theme))
            print(f"wrote {name}{suffix}.svg")


if __name__ == "__main__":
    main()
