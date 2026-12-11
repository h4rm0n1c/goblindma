#!/usr/bin/env python3
"""Repository documentation and content checks. No hardware access.

- every relative Markdown link resolves inside this repository;
- curated pages follow the manual's writing limits (manual/18 or the
  README's writing note): descriptive sentences <= 25 words, numbered
  procedure steps <= 20 words; tables, headings, lists and code are exempt;
- evidence/claims.json (when present): valid labels, sources that exist;
- no credentials, no restricted binary formats, no local absolute paths.
Historical engineering records (docs/, evidence/) keep their original
wording and are checked for links and content only.
"""
from pathlib import Path
import json, re, sys
ROOT = Path(__file__).resolve().parents[1]
errors, links, sentences_checked = [], 0, 0
CURATED = [p for p in [ROOT / n for n in ("README.md", "ARCHITECTURE.md", "BUILD.md", "TESTING.md",
           "HARDWARE_REQUIREMENTS.md", "LIMITATIONS.md", "PROVENANCE.md", "DEPENDENCIES.md")] if p.exists()]
CURATED += sorted((ROOT / "manual").glob("*.md"))
SKIP_DIRS = {".git", "build", "__pycache__"}
def files():
    for p in ROOT.rglob("*"):
        if p.is_file() and not (set(p.relative_to(ROOT).parts) & SKIP_DIRS):
            yield p
def split_sentences(text):
    text = re.sub(r"\[([^\]]+)\]\([^)]*\)", r"\1", text)
    text = re.sub(r"`[^`]+`", "TERM", text)
    return [s for s in re.split(r"(?<=[.!?])\s+(?=[A-Z0-9])", text) if s.strip()]
for md in (p for p in files() if p.suffix == ".md"):
    fenced = False
    for n, line in enumerate(md.read_text(errors="replace").splitlines(), 1):
        if line.startswith("```"):
            fenced = not fenced; continue
        if fenced: continue
        for target in re.findall(r"\[[^\]]*\]\(([^)\s]+)\)", line):
            if re.match(r"[a-zA-Z][a-zA-Z0-9+.-]*:", target) or target.startswith("#"): continue
            t = target.split("#", 1)[0]
            links += 1
            if t and not (md.parent / t).exists():
                errors.append(f"{md.relative_to(ROOT)}:{n}: missing link {target}")
        if md in CURATED and line.strip() and not line.startswith(("#", "|", "- ", "* ", ">", "  ")):
            proc = bool(re.match(r"^\d+\. ", line))
            for s in split_sentences(re.sub(r"^\d+\. ", "", line)):
                sentences_checked += 1
                lim = 20 if proc else 25
                if len(s.split()) > lim:
                    errors.append(f"{md.relative_to(ROOT)}:{n}: {len(s.split())} words, limit {lim}")
claims = ROOT / "evidence" / "claims.json"
if claims.exists():
    labels = {"CONFIRMED", "COMMUNITY-CONFIRMED", "INFERRED", "UNVERIFIED", "UNKNOWN"}
    for c in json.loads(claims.read_text())["claims"]:
        if c.get("label") not in labels: errors.append(f"claim {c.get('id')}: bad label")
        for s in c.get("sources", []):
            if not (ROOT / s).exists() and not re.match(r"[a-z]+:", s):
                errors.append(f"claim {c['id']}: missing source {s}")
BAD_EXT = {".sof", ".rbf", ".jic", ".pof", ".bin", ".dll", ".exe", ".so", ".qdb", ".ddb", ".qar", ".stp", ".pdf"}
SECRET = [rb"gh[pousr]_[A-Za-z0-9]{30,}", rb"github_pat_[A-Za-z0-9_]{30,}", rb"AKIA[0-9A-Z]{16}",
          rb"-----BEGIN (?:OPENSSH |RSA |EC |DSA )?PRIVATE KEY-----", rb"sk-ant-[A-Za-z0-9-]{20,}"]
LOCAL = re.compile(rb"(?<![\w.])(?:/root/|/home/[a-z]|/mnt/)")
for p in files():
    rel = p.relative_to(ROOT)
    if p.suffix.lower() in BAD_EXT: errors.append(f"restricted file type: {rel}")
    data = p.read_bytes()
    if any(re.search(x, data) for x in SECRET): errors.append(f"possible credential: {rel}")
    if rel.name != "check-docs.py" and LOCAL.search(data): errors.append(f"local path: {rel}")
if errors:
    print("\n".join(errors), file=sys.stderr)
    print(f"FAIL: {len(errors)} problems", file=sys.stderr); sys.exit(1)
print(f"PASS: {links} local links, {sentences_checked} curated sentences, no restricted files, credentials or local paths")
