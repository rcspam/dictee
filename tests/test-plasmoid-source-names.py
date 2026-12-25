#!/usr/bin/env python3
"""The plasmoid must reuse a few command names, never count without end.

Every executable DataSource in plasmashell, whatever the widget, keeps each
source name the engine ever dropped, and each new name makes all of them
rebuild their list. A counter in a command froze the panel for 2 s after a few
hours. It was removed in a0a03bef and came back in ffe4a729.

Usage: python3 tests/test-plasmoid-source-names.py
"""
import re
import sys
from pathlib import Path

UI = Path(__file__).resolve().parent.parent / "plasmoid/package/contents/ui"


def endless_names(code):
    """What makes a command new each time: a counter or a clock put in a string."""
    code = re.sub(r"^\s*//.*$", "", code, flags=re.M)
    found = re.findall(r'"\s*\+\s*(Date\.now\(\))', code)
    for counter in set(re.findall(r"(\w+)\+\+", code)) | set(re.findall(r"\+\+(\w+)", code)):
        if re.search(r'"\s*\+\s*\(?\s*(?:\+\+)?(?:\w+\.)*%s\b' % counter, code):
            found.append(counter)
    return found


# The rule itself, on the two shapes that were shipped and on their fix
assert endless_names('return "state " + (stateTick++)') == ["stateTick"]
assert endless_names('p.tick++\nvar cmd = "env _=" + p.tick + " level"') == ["tick"]
assert endless_names('return "state " + (stateTick = (stateTick + 1) % 4)') == []

fails = 0
for qml in sorted(UI.glob("*.qml")):
    names = endless_names(qml.read_text(encoding="utf-8"))
    print(f"{'FAIL' if names else 'PASS'} {qml.name}" + (f": endless names from {names}" if names else ""))
    fails += bool(names)
sys.exit(1 if fails else 0)
