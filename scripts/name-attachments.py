"""Renames exported XCTest screenshot attachments to `<theme>-<screen>.png`.

usage: python3 name-attachments.py <xcresulttool export dir> <output dir>
"""
import json
import re
import shutil
import sys
from pathlib import Path

source, target = Path(sys.argv[1]), Path(sys.argv[2])
target.mkdir(parents=True, exist_ok=True)
for test in json.loads((source / "manifest.json").read_text()):
    for attachment in test.get("attachments", []):
        # Suggested names look like "light-inbox_0_<UUID>.png".
        name = attachment["suggestedHumanReadableName"].split("_")[0]
        # Skip XCTest's own failure attachments (UI hierarchy, recordings…).
        if not re.fullmatch(r"(light|dark)-[A-Za-z]+", name):
            continue
        shutil.copy(source / attachment["exportedFileName"], target / f"{name}.png")
        print(name)
