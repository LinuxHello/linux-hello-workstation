#!/usr/bin/env bash
# The sums and refusals of scripts/sign-in-time.py, without a desktop, a TPM or Linux Hello.
# scripts/vm-test-sign-in-time.sh runs the whole of it in the desktop VM.
set -euo pipefail
cd "$(dirname "$0")"
if out=$(env -u HARDWARE python3 sign-in-time.py 2>&1); then echo "FAIL runs without HARDWARE=yes"; exit 1; fi
grep -q 'HARDWARE=yes' <<<"$out" || { echo "FAIL does not say how to agree"; exit 1; }
python3 - <<'PY'
import importlib.util
spec = importlib.util.spec_from_file_location("sign_in_time", "sign-in-time.py")
tool = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tool)
# The person's three seconds between the window and Enter are not counted.
one, why = tool.place(10.0, [9.0, 10.2, 10.9], [9.5, 11.0, 13.2], 13.6)
assert one == (10.0, 10.2, 13.2, 13.6) and why is None, one
lines, within = tool.judge([one], 700)
assert within and "together: median 600 ms" in lines[2], lines
assert not tool.judge([one], 599)[1]
# A round without a window or without Enter is refused, not left out of the figures.
assert tool.place(10.0, [9.0], [13.2], 13.6)[0] is None
assert "not a finger" in tool.place(10.0, [10.2], [10.1], 13.6)[1]
# The median decides, not one slow round.
assert tool.judge([(0, .1, 1, 1.1), (0, .1, 1, 1.1), (0, .1, 1, 9)], 700)[1]
PY
echo "sign-in-time: all passed"
