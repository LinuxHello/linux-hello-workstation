#!/usr/bin/env bash
# The checks are strings run by eval, which shellcheck does not read.
# shellcheck disable=SC2016,SC2034,SC2329
# Runs scripts/sign-in-time.py (linux-hello#210) in the desktop VM, where this script types the PIN in
# place of a person. It proves that the program works before anyone runs it on a real computer. The
# figures are those of a software TPM and say nothing about the 700 ms budget. Prints PASS or FAIL.
#
#   export LH_VM_NAME=linux-hello-vm-2604-desktop LH_VM_RELEASE=26.04 LH_VM_SSH_PORT=2224
#   scripts/vm.sh up && scripts/vm-test-sign-in-time.sh
#
# Like vm-test-passkey-window.sh it needs a desktop VM (scripts/vm-desktop.sh), builds $LH_TREE, and
# changes only the VM.
set -euo pipefail
source "$(dirname "$0")/../common.sh"
source "$(dirname "$0")/vm-config.sh"
: "${LH_VM_DIR:=$LH_VM_ROOT/${LH_VM_NAME:-linux-hello-vm}}"
vm="$(dirname "$0")/vm.sh"
scripts="$(cd "$(dirname "$0")" && pwd)"
tree="${LH_TREE:-${CLONE_DIR:-$(dirname "$0")/../../linux-hello}}"
bash "$vm" status | grep -q '^running' || die "the VM is not running: scripts/vm.sh up"
[[ -f "$tree/security/apparmor/linuxhello-prompt" ]] || die "$tree has no prompt profile: set LH_TREE"
r() { bash "$vm" ssh "$@"; }
source "$(dirname "$0")/vm-build.sh"
fail=0
check() { if eval "$2" >/dev/null 2>&1; then echo "PASS $1"; else echo "FAIL $1"; fail=$((fail + 1)); fi; }

source "$scripts/vm-passkey-common.sh"
passkey_build
cp "$scripts/sign-in-time.py" "$work/"
passkey_install
r 'python3 -c "import gi" 2>/dev/null || sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y -q python3-gi >/dev/null'
passkey_session
passkey_wake
r 'printf "246810\n246810\n" | linuxhello-ctl pin set' | grep -q "Done" || die "no PIN could be set"

# Runs the program for $1 sign-ins and types the keys that follow into each window it asks for.
timed() {
  local rounds=$1 line; shift
  code=0
  while IFS= read -r line; do
    echo "$line"
    case "$line" in *"press Enter."*) sleep 2; keys "$@" </dev/null ;; esac
  done < <(r "export XDG_RUNTIME_DIR=/run/user/1000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus; HARDWARE=yes ROUNDS=$rounds BUDGET_MS=${LH_SIGN_IN_LIMIT_MS:-1100} python3 -u /tmp/lh649/sign-in-time.py 2>&1; echo exit \$?" </dev/null) > "$work/run"
  sed 's/^/INFO /' "$work/run"
}
left() { r 'pgrep -f "[E]VIOCSMASK"'; }

timed 5 2 4 6 8 1 0 ret
check "five_sign_ins_are_timed_within_the_software_tpm_limit" 'grep -q "^together: .* 5 sign-ins" "$work/run" && grep -qx "exit 0" "$work/run"'
check "nothing_reads_the_keyboard_afterwards" '! left'
timed 5 9 9 9 9 9 9 ret
check "a_wrong_pin_ends_the_run_at_once" 'grep -q "^refused" "$work/run" && [ "$(grep -c "press Enter" "$work/run")" = 1 ] && grep -qx "exit 1" "$work/run"'
check "nothing_reads_the_keyboard_after_a_refusal" '! left'

# The PIN stays out of the program's reach: the same watcher, asked for everything it is given.
python3 - "$scripts/sign-in-time.py" > "$work/watch.py" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("tool", sys.argv[1])
tool = importlib.util.module_from_spec(spec); spec.loader.exec_module(tool)
wanted = "            if kind == EV_KEY and code not in ENTERS: sys.exit(\"the kernel passed on another key\")\n"
assert wanted in tool.WATCH_ENTER
print(tool.WATCH_ENTER.replace(wanted, "            print('got', kind, code, flush=True)\n"))
PY
r 'cat > /tmp/lh649/watch.py' < "$work/watch.py"
r 'sudo timeout 8 python3 /tmp/lh649/watch.py' </dev/null > "$work/got" & watching=$!
sleep 3; keys 2 4 6 8 1 0 ret; wait "$watching" || true
sort "$work/got" | uniq -c | grep got | sed 's/^/INFO /' || true
check "the_kernel_passes_on_enter_and_no_digit" 'grep -q "^got 1 28$" "$work/got" && ! grep "^got" "$work/got" | grep -qvE "^got (1 28|0 [0-9]+)$"'

log "put the VM back"
passkey_put_back
[ "$fail" -eq 0 ] && echo "ALL PASSED" || echo "$fail FAILED"
exit "$fail"
