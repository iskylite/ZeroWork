"""Validate flattened docs/UI_V4/ SVGs and Markdown rules per AGENTS.md."""
from argparse import ArgumentParser
from pathlib import Path
import html
import json
import re
import subprocess
import tempfile
import xml.etree.ElementTree as ET

REPO = Path(__file__).resolve().parents[2]
BASE = REPO / "docs/UI_V4"
CHROME = Path("/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")
EXPECTED_SVGS = [
    "ai.svg",
    "builtin-commands.svg",
    "connection-wizard.svg",
    "kvm.svg",
    "notes.svg",
    "overlays.svg",
    "settings.svg",
    "transfers-notifications.svg",
    "web-connection.svg",
    "workspace.svg",
]
EXPECTED_WORKSPACE_PANELS = [
    "panel_v091_workspace_wide",
    "panel_v091_workspace_single_tab_split",
    "panel_v091_workspace_immersive",
    "panel_v091_workspace_compact_collapsed",
    "panel_v091_workspace_compact_expanded",
    "panel_v091_workspace_popovers",
]
FORBIDDEN_ANNOTATION_RE = re.compile(
    r"设计说明|尺寸标注|逻辑像素|最终定稿|评审标注|实现提示|状态解释|·\s*终稿"
)
SVG_NS = {"s": "http://www.w3.org/2000/svg"}


def parse_dim(raw: str | None) -> float:
    if not raw:
        return 0.0
    m = re.match(r"^\s*([0-9]+(?:\.[0-9]+)?)(?:px)?\s*$", raw)
    return float(m.group(1)) if m else 0.0


def audit_directory() -> None:
    root_design = REPO / "design"
    if root_design.exists():
        raise AssertionError(f"Root design/ directory must not exist: {root_design}")
    subdirs = sorted(p for p in BASE.iterdir() if p.is_dir())
    if subdirs:
        raise AssertionError(f"docs/UI_V4/ must stay flat (found subdirs): {subdirs}")
    forbidden = sorted(
        p for p in BASE.rglob("*") if p.is_file() and p.suffix.lower() not in {".svg", ".md"}
    )
    if forbidden:
        raise AssertionError(f"docs/UI_V4/ only accepts .svg and .md: {forbidden}")
    missing = [name for name in EXPECTED_SVGS if not (BASE / name).is_file()]
    if missing:
        raise AssertionError(f"Missing canonical SVGs in docs/UI_V4/: {missing}")


def audit_svg(path: Path) -> dict:
    raw = path.read_text(encoding="utf-8")
    root = ET.fromstring(raw)

    width = parse_dim(root.get("width"))
    height = parse_dim(root.get("height"))
    if width <= 0 or height <= 0:
        raise AssertionError(f"{path.name}: invalid dimensions width={root.get('width')} height={root.get('height')}")

    view_box = root.get("viewBox")
    if not view_box:
        raise AssertionError(f"{path.name}: missing viewBox")
    vb_parts = [float(x) for x in view_box.replace(",", " ").split()]
    if len(vb_parts) != 4 or vb_parts[2] <= 0 or vb_parts[3] <= 0:
        raise AssertionError(f"{path.name}: invalid viewBox={view_box!r}")

    ids = [e.get("id") for e in root.iter() if e.get("id")]
    if len(ids) != len(set(ids)):
        seen: set[str] = set()
        dups = sorted({ident for ident in ids if ident in seen or seen.add(ident)})
        raise AssertionError(f"{path.name}: duplicate IDs ({len(dups)}): {dups[:10]}")

    for tag in ("script", "foreignObject"):
        found = root.findall(f".//s:{tag}", SVG_NS)
        if found:
            raise AssertionError(f"{path.name}: forbidden <{tag}> count={len(found)}")

    external_images = []
    for img in root.findall(".//s:image", SVG_NS):
        href = img.get("href") or img.get("{http://www.w3.org/1999/xlink}href") or ""
        if not href.startswith("data:image/"):
            external_images.append(href[:80] or "<empty>")
    if external_images:
        raise AssertionError(f"{path.name}: non-embedded <image> refs: {external_images[:5]}")

    desc_hits = []
    for desc in root.findall(".//s:desc", SVG_NS):
        txt = "".join(desc.itertext()).strip()
        if txt and FORBIDDEN_ANNOTATION_RE.search(txt):
            desc_hits.append(txt[:80])
    if desc_hits:
        raise AssertionError(f"{path.name}: forbidden <desc> annotation text: {desc_hits[:5]}")

    text_hits = []
    for text_el in root.findall(".//s:text", SVG_NS):
        txt = "".join(text_el.itertext()).strip()
        if txt and FORBIDDEN_ANNOTATION_RE.search(txt):
            text_hits.append(txt[:80])
    if text_hits:
        raise AssertionError(f"{path.name}: forbidden <text> annotation text: {text_hits[:5]}")

    title_hits = []
    for title_el in root.findall(".//s:title", SVG_NS):
        txt = "".join(title_el.itertext()).strip()
        if txt and FORBIDDEN_ANNOTATION_RE.search(txt):
            title_hits.append(txt[:80])
    if title_hits:
        raise AssertionError(f"{path.name}: forbidden <title> annotation text: {title_hits[:5]}")

    aria_hits = []
    for el in root.iter():
        lbl = el.attrib.get("aria-label", "").strip()
        if lbl and FORBIDDEN_ANNOTATION_RE.search(lbl):
            aria_hits.append(lbl[:80])
    if aria_hits:
        raise AssertionError(f"{path.name}: forbidden aria-label annotation text: {aria_hits[:5]}")

    result = {
        "file": path.name,
        "width": width,
        "height": height,
        "viewBox": vb_parts,
        "id_count": len(ids),
    }

    if path.name == "workspace.svg":
        id_set = set(ids)
        missing_panels = [pid for pid in EXPECTED_WORKSPACE_PANELS if pid not in id_set]
        if missing_panels:
            raise AssertionError(f"workspace.svg: missing V0.9.1 panels: {missing_panels}")
        result["verified_panels"] = EXPECTED_WORKSPACE_PANELS

    return result


def chrome_check(path: Path) -> dict:
    raw = path.read_text(encoding="utf-8")
    js = (
        "const r=document.documentElement.getBoundingClientRect();"
        "const err=document.querySelector('parsererror');"
        "document.documentElement.setAttribute('data-audit',JSON.stringify("
        "{w:r.width,h:r.height,parsererror:err?err.textContent:null}));"
    )
    with tempfile.TemporaryDirectory(prefix="zerowork-uiv4-audit-") as d:
        svg_file = Path(d) / path.name
        svg_file.write_text(
            raw.replace("</svg>", f"<script><![CDATA[{js}]]></script></svg>", 1),
            encoding="utf-8",
        )
        out = subprocess.run(
            [
                str(CHROME),
                "--headless",
                "--no-sandbox",
                "--disable-gpu",
                "--no-first-run",
                "--allow-file-access-from-files",
                f"--user-data-dir={d}/profile",
                "--virtual-time-budget=2000",
                "--dump-dom",
                svg_file.as_uri(),
            ],
            capture_output=True,
            text=True,
            timeout=30,
        )
    m = re.search(r'data-audit="([^"]+)"', out.stdout)
    if not m:
        raise AssertionError(f"{path.name}: no Chrome audit payload (exit={out.returncode})")
    data = json.loads(html.unescape(m.group(1)))
    if data.get("parsererror"):
        raise AssertionError(f"{path.name}: Chrome parsererror: {data['parsererror']}")
    if data.get("w", 0) <= 0 or data.get("h", 0) <= 0:
        raise AssertionError(f"{path.name}: Chrome rendered empty bounds: {data}")
    return data


def main() -> None:
    parser = ArgumentParser(description=__doc__)
    parser.add_argument("--report", type=Path)
    parser.add_argument("--chrome", action="store_true", help="Force Chrome parse check on all 10 SVGs")
    parser.add_argument("--no-chrome", action="store_true", help="Skip headless Chrome parse check")
    args = parser.parse_args()

    audit_directory()
    svg_paths = sorted(BASE.glob("*.svg"))
    report: dict = {"svgs": {}, "chrome": {}}
    for path in svg_paths:
        info = audit_svg(path)
        report["svgs"][path.name] = info
        print(f"{path.name}: XML/structure/clean-copy audit passed ({int(info['width'])}x{int(info['height'])}, ids={info['id_count']})")

    if not args.no_chrome and CHROME.is_file():
        targets = svg_paths if args.chrome else [BASE / "workspace.svg", BASE / "notes.svg"]
        for path in targets:
            res = chrome_check(path)
            report["chrome"][path.name] = res
            print(f"{path.name}: Chrome parse check passed ({res['w']}x{res['h']})")

    if args.report:
        args.report.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
