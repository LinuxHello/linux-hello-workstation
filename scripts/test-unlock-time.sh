#!/usr/bin/env bash
# The sums and refusals of scripts/unlock-time.py, without a desktop, a reader or Linux Hello.
# scripts/vm-test-debs-lock.sh runs the whole of it in the desktop VM.
set -euo pipefail
cd "$(dirname "$0")"
python3 - <<'PY'
import importlib.util, json
spec = importlib.util.spec_from_file_location("unlock_time", "unlock-time.py")
tool = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tool)

def line(interface, member, data):
    return json.dumps({"type": "signal", "timestamp-realtime": 5000000, "interface": interface, "member": member, "payload": {"data": data}})
changed = "org.freedesktop.DBus.Properties"
value = lambda v: {"type": "b", "data": v}
assert tool.event(line(changed, "PropertiesChanged", [tool.READER, {"finger-present": value(True)}, []])) == (5.0, "touch")
assert tool.event(line(changed, "PropertiesChanged", [tool.READER, {"finger-present": value(False)}, []])) is None
assert tool.event(line(tool.READER, "VerifyStatus", ["verify-match", True])) == (5.0, "match")
assert tool.event(line(changed, "PropertiesChanged", [tool.SESSION, {"LockedHint": value(False)}, []])) == (5.0, "open")
assert tool.event(line(changed, "PropertiesChanged", [tool.SESSION, {"IdleHint": value(False)}, []])) is None
assert tool.event("not json") is None

# Only the touch that matched counts, not the one before it that did not.
one, why = tool.place([(1, "locked"), (2, "touch"), (2.5, "no-match"), (4, "touch"), (4.4, "match"), (4.6, "open")])
assert one == (4, 4.4, 4.6) and why is None, one
lines, within = tool.judge([one], 1000)
assert within and "together: median 600 ms" in lines[2], lines
assert tool.judge([one], 599)[1] is False
# A PIN instead of a finger, or a screen that stays locked, is refused and not left out of the figures.
assert "without a finger" in tool.place([(1, "locked"), (4, "open")])[1]
assert "did not open" in tool.place([(1, "locked"), (2, "touch"), (3, "match")])[1]
# A reader that never reports a touch gives no verdict.
silent, _ = tool.place([(4.4, "match"), (4.6, "open")])
lines, within = tool.judge([one, silent], 1000)
assert within is None and "not judged" in lines[-1] and "touch to match" not in "".join(lines), lines
PY
echo "unlock-time: all passed"
