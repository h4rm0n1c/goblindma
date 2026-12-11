#!/usr/bin/env python3
"""Check that REUSE.toml gives every file a licence and copyright, and that
every licence it names has its text in LICENSES/. No network access.
(The `reuse lint` tool performs the full REUSE 3.2 check where installed.)"""
from pathlib import Path
import fnmatch, re, sys
ROOT = Path(__file__).resolve().parents[1]
text = (ROOT / "REUSE.toml").read_text()
covered, used, errors = set(), set(), []
for block in text.split("[[annotations]]")[1:]:
    paths = re.findall(r'^\s+"([^"]+)",$', block, re.M)
    lic = re.search(r'SPDX-License-Identifier = "([^"]+)"', block).group(1)
    if not re.search(r"SPDX-FileCopyrightText = \[\"", block): errors.append(f"no copyright for {paths[:1]}")
    covered.update(paths)
    used.update(t for t in re.split(r"[\s()]+", lic) if t and t not in ("AND", "OR", "WITH"))
for p in ROOT.rglob("*"):
    rel = str(p.relative_to(ROOT))
    if not p.is_file() or rel.split("/")[0] in (".git", "build", "LICENSES") or "__pycache__" in rel: continue
    if rel in ("REUSE.toml",): continue
    if rel not in covered: errors.append(f"no licence annotation: {rel}")
for lic in used:
    if not (ROOT / "LICENSES" / f"{lic}.txt").exists(): errors.append(f"missing LICENSES/{lic}.txt")
if errors:
    print("\n".join(errors[:50]), file=sys.stderr); print(f"FAIL: {len(errors)} licensing problems", file=sys.stderr); sys.exit(1)
print(f"PASS: {len(covered)} files annotated; licences: {', '.join(sorted(used))}")
