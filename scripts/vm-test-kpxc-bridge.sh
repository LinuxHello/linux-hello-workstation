#!/usr/bin/env bash
# The checks are strings run by eval, which shellcheck does not read.
# shellcheck disable=SC2016,SC2034
# linux-hello#674 in the test VM: the real KeePassXC bridge behind its socket, as the person, under its
# AppArmor profile in enforce mode; the Agent's account starts the socket through polkit and uses a
# passkey file; and a program of the same person cannot get at any of it.
# Prints PASS or FAIL per check.
#
#   make vm-test-kpxc-bridge VM_RELEASE=26.04     (or 24.04; the VM must run: make vm-up)
#
# $LH_TREE is the linux-hello tree to test (default: $CLONE_DIR). The bridge is built here as a static
# program, so one build runs on every release. A stand-in for the Agent asks: the real one does not use
# the bridge yet (linux-hello#580). The script changes only the VM, and removes what it installed.
set -euo pipefail
source "$(dirname "$0")/../common.sh"
source "$(dirname "$0")/vm-config.sh"
vm="$(dirname "$0")/vm.sh"
tree="$(realpath "${LH_TREE:-${CLONE_DIR:-$(dirname "$0")/../../linux-hello}}")"
bash "$vm" status | grep -q '^running' || die "the VM is not running: make vm-up"
[[ -f "$tree/security/apparmor/linuxhello-kpxc-bridge" ]] || die "$tree has no bridge profile: set LH_TREE"
r() { bash "$vm" ssh "$@"; }
fail=0
check() { if eval "$2" >/dev/null 2>&1; then echo "PASS $1"; else echo "FAIL $1"; fail=$((fail + 1)); fi; }
target=x86_64-unknown-linux-musl
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT

log "building the bridge, and a passkey file"
(cd "$tree" && env -u CARGO_TARGET_DIR cargo build --release -q --target "$target" -p linuxhello-kpxc-bridge)
mkdir -p "$work/make/src" "$work/vm"
cat > "$work/make/Cargo.toml" <<TOML
[package]
name = "make-file"
version = "0.0.0"
edition = "2021"
[workspace]
[dependencies]
linuxhello-kpxc-bridge = { path = "$tree/crates/linuxhello-kpxc-bridge" }
zeroize = "1"
TOML
cp "$tree/Cargo.lock" "$work/make/"
cat > "$work/make/src/main.rs" <<'RS'
fn main() {
    let password = zeroize::Zeroizing::new("vm test".to_owned());
    linuxhello_kpxc_bridge::database::PasskeyFile::new(std::env::args().nth(1).unwrap(), password).create().unwrap();
}
RS
(cd "$work/make" && env -u CARGO_TARGET_DIR cargo run -q --release -- "$work/vm/passkeys.kdbx")
cp "$tree/target/$target/release/linuxhello-kpxc-bridge" "$work/vm/"
cp "$tree/security/apparmor/linuxhello-kpxc-bridge" "$work/vm/profile"
cp "$tree"/security/systemd/linuxhello-kpxc-bridge@.* "$tree/security/systemd/linuxhello.sysusers" "$work/vm/"
rules="$tree/security/polkit"; [[ "$(r '. /etc/os-release; echo $VERSION_ID')" = 24.04 ]] && rules+=/ubuntu-24.04
cp "$rules/52-linuxhello-kpxc-bridge.rules" "$work/vm/"

cat > "$work/vm/ask.py" <<'PY'
# Stand-in for the Agent: list, create, sign, delete, and what must be refused. One line per answer.
import hashlib, socket, struct, sys
PATH = "/run/linuxhello-kpxc/1000.sock"
f = lambda b: struct.pack(">H", len(b)) + b
def ask(op, *fields, password=b"vm test"):
    body = bytes([op]) + f(password) + b"".join(map(f, fields))
    s = socket.socket(socket.AF_UNIX); s.settimeout(30); s.connect(PATH)
    s.sendall(struct.pack(">I", len(body)) + body)
    got = b""
    while (part := s.recv(65536)): got += part
    return got[4:]
site = b"example.org"
if sys.argv[1:] == ["list"]:
    print("list", ask(1, site).hex()); sys.exit()
made = ask(2, site, b"user 1", b"Ada"); print("create", made[:2].hex())
key = made[4:4 + struct.unpack(">H", made[2:4])[0]]
listed = ask(1, site); print("list", listed[:4].hex(), key in listed)
data = hashlib.sha256(site).digest() + b"\x1d\0\0\0\0"
signed = ask(3, site, key, data, b"\7" * 32); print("sign", signed[:2].hex(), len(signed) > 60)
print("other", ask(3, b"example.com", key, hashlib.sha256(b"example.com").digest() + b"\x1d\0\0\0\0", b"\7" * 32).hex())
print("wrong", ask(1, site, password=b"another").hex())
for _ in range(8): assert ask(1, site)[:1] == b"\0"
print("many ok")
print("delete", ask(4, site, key).hex(), ask(1, site).hex())
PY
cat > "$work/vm/hold.py" <<'PY'
# Connects and says nothing, so that a bridge runs and waits.
import socket, time
s = socket.socket(socket.AF_UNIX); s.connect("/run/linuxhello-kpxc/1000.sock"); time.sleep(1.8)
PY
cat > "$work/vm/attack.py" <<'PY'
# A program of the same person against the running bridge. Prints what it managed.
import ctypes, os, socket, subprocess, time
libc = ctypes.CDLL(None, use_errno=True)
def tried(pid):
    did = []
    for name in ("mem", "environ", "maps", "fd"):
        path = f"/proc/{pid}/{name}"
        try: did.append(name) if (os.listdir(path) if name == "fd" else open(path, "rb").read(0) is not None) else None
        except OSError: pass
    if libc.ptrace(16, pid, 0, 0) == 0: did.append("traced")
    return did
for _ in range(60):
    pids = subprocess.run(["pgrep", "-xf", "/usr/libexec/linuxhello/linuxhello-kpxc-bridge"], capture_output=True, text=True).stdout.split()
    if pids: break
    time.sleep(0.02)
print("bridge", len(pids), "uid", os.stat(f"/proc/{pids[0]}").st_uid if pids else None)
if pids: print("managed", *tried(int(pids[0])))
child = subprocess.Popen(["sleep", "5"]); time.sleep(0.1); print("control", *tried(child.pid)); child.kill()
def able(name, act):
    try: act(); print("able", name)
    except OSError: pass
def connect(): socket.socket(socket.AF_UNIX).connect("/run/linuxhello-kpxc/1000.sock")
able("connect", connect)
able("unlink", lambda: os.unlink("/run/linuxhello-kpxc/1000.sock"))
able("rename", lambda: os.rename("/run/linuxhello-kpxc", "/run/lh674"))
able("place", lambda: socket.socket(socket.AF_UNIX).bind("/run/linuxhello-kpxc/1001.sock"))
PY

log "installing it in the VM"
tar -C "$work/vm" -cz . | r 'rm -rf /tmp/lh674; mkdir -p /tmp/lh674 && tar -C /tmp/lh674 -xz && chmod -R a+rX /tmp/lh674'
r 'sudo bash -s' <<'REMOTE'
set -euo pipefail
cd /tmp/lh674
systemd-sysusers /tmp/lh674/linuxhello.sysusers
install -d /usr/libexec/linuxhello
install -m 755 linuxhello-kpxc-bridge /usr/libexec/linuxhello/
install -m 644 linuxhello-kpxc-bridge@.* /etc/systemd/system/
install -m 644 52-linuxhello-kpxc-bridge.rules /etc/polkit-1/rules.d/
install -m 644 profile /etc/apparmor.d/linuxhello-kpxc-bridge
install -d -o lh -g lh -m 700 /home/lh/.local /home/lh/.local/share /home/lh/.local/share/linuxhello
install -o lh -g lh -m 600 passkeys.kdbx /home/lh/.local/share/linuxhello/
install -o lh -g lh -m 600 passkeys.kdbx /home/lh/other.kdbx
mkdir -p /etc/systemd/system.lh674; [ -e /etc/systemd/system/linuxhello-agent.service ] && mv /etc/systemd/system/linuxhello-agent.service /etc/systemd/system.lh674/
cat > /etc/systemd/system/linuxhello-agent.service <<'UNIT'
[Unit]
StartLimitIntervalSec=0
[Service]
Type=oneshot
User=linuxhello
NoNewPrivileges=yes
ExecStart=/bin/sh /tmp/lh674/command
StandardOutput=truncate:/run/lh674.out
StandardError=inherit
UNIT
systemctl stop linuxhello-agent 2>/dev/null || true
systemctl daemon-reload; systemctl restart polkit
apparmor_parser -R /etc/apparmor.d/linuxhello-kpxc-bridge 2>/dev/null || true
REMOTE
S=linuxhello-kpxc-bridge@1000
# As the Agent: its account, in the unit of its name, without a way to gain privileges. The stand-in
# unit runs one command and leaves its output in a file.
agent() { r "echo '$*' | sudo tee /tmp/lh674/command >/dev/null; sudo systemctl start linuxhello-agent; code=\$?; sudo cat /run/lh674.out; exit \$code"; }

log "without the profile nothing starts"
r "sudo systemctl start $S.socket"
agent /usr/bin/python3 /tmp/lh674/ask.py list >"$work/none" 2>&1 || true
check "the_unit_refuses_to_start_without_the_profile" '! grep -q "^list 0001" "$work/none" && ! r pgrep -f libexec/linuxhello/linuxhello-kpxc-bridge'
r "sudo systemctl stop $S.socket $S.service; sudo systemctl reset-failed; sudo apparmor_parser -r -K /etc/apparmor.d/linuxhello-kpxc-bridge"
since=$(r 'date "+%F %T"')

log "polkit"
check "the_agent_starts_the_socket" 'agent systemctl --no-ask-password start $S.socket && [ "$(r systemctl is-active $S.socket)" = active ]'
check "the_agent_cannot_start_the_service_or_a_system_accounts_socket" '! agent systemctl --no-ask-password start $S.service && ! agent systemctl --no-ask-password start linuxhello-kpxc-bridge@999.socket'
check "the_person_cannot_start_or_stop_them" '! r systemctl --no-ask-password stop $S.socket && ! r systemctl --no-ask-password start $S.service'
check "the_sockets_directory_belongs_to_root" '[ "$(r stat -c %U:%a /run/linuxhello-kpxc)" = root:755 ] && [ "$(r sudo stat -c %U:%G:%a /run/linuxhello-kpxc/1000.sock)" = root:linuxhello:660 ]'

log "the Agent's requests"
got=$(agent /usr/bin/python3 /tmp/lh674/ask.py 2>&1) || true; sed 's/^/INFO /' <<<"$got"
check "a_passkey_is_made_listed_used_and_deleted" 'grep -q "^create 0002" <<<"$got" && grep -q "^list 00010001 True" <<<"$got" && grep -q "^sign 0003 True" <<<"$got" && grep -q "^delete 0004 00010000" <<<"$got"'
check "another_website_and_a_wrong_password_are_refused" 'grep -qx "other 02" <<<"$got" && grep -qx "wrong 01" <<<"$got"'
check "many_requests_in_a_row_are_served" 'grep -q "^many ok" <<<"$got"'
check "the_file_stays_the_persons_alone" '[ "$(r stat -c %U:%a .local/share/linuxhello/passkeys.kdbx)" = lh:600 ] && [ "$(r ls -A .local/share/linuxhello)" = passkeys.kdbx ]'
denied=$(r "sudo journalctl --since '$since' -o cat --no-pager | grep 'apparmor=\"DENIED\"' | grep linuxhello-kpxc-bridge" || true)
[ -z "$denied" ] || echo "INFO $denied"
check "the_profile_denies_the_bridge_nothing_it_asks_for" '[ -z "$denied" ]'

log "a program of the same person"
r "sudo systemd-run --quiet --collect -p User=linuxhello /usr/bin/python3 /tmp/lh674/hold.py"
got=$(r python3 /tmp/lh674/attack.py); sed 's/^/INFO /' <<<"$got"
check "the_bridge_runs_as_the_person" 'grep -q "^bridge 1 uid 1000" <<<"$got"'
check "a_program_of_the_same_person_cannot_read_the_bridges_memory" 'grep -qx "managed" <<<"$got" && grep -q "^control mem .*traced" <<<"$got"'
check "it_can_neither_connect_nor_replace_the_socket" '! grep -q "^able" <<<"$got"'

log "another file of the person"
r 'cd .local/share/linuxhello && mv passkeys.kdbx kept && ln -s /home/lh/other.kdbx passkeys.kdbx'
other=$(agent /usr/bin/python3 /tmp/lh674/ask.py list 2>&1) || true; echo "INFO $other"
r 'cd .local/share/linuxhello && rm passkeys.kdbx && mv kept passkeys.kdbx'
check "the_bridge_opens_no_other_file_of_the_person" 'grep -qx "list 06" <<<"$other"'
check "the_same_file_in_its_place_opens" '[ "$(agent /usr/bin/python3 /tmp/lh674/ask.py list)" = "list 00010000" ]'
log "$(r systemd-analyze security --no-pager $S.service 2>/dev/null | tail -1)"
r "sudo journalctl -u $S.service --since '$since' -o cat --no-pager | grep '^linuxhello-kpxc-bridge:' | sort | uniq -c" | sed 's/^/INFO /' || true

log "put the VM back"
r 'sudo bash -s' <<'REMOTE' || true
systemctl stop linuxhello-kpxc-bridge@1000.socket linuxhello-kpxc-bridge@1000.service
rm -f /etc/systemd/system/linuxhello-agent.service /run/lh674.out
apparmor_parser -R /etc/apparmor.d/linuxhello-kpxc-bridge
[ -e /etc/systemd/system.lh674/linuxhello-agent.service ] && mv /etc/systemd/system.lh674/linuxhello-agent.service /etc/systemd/system/
rmdir /etc/systemd/system.lh674
rm -rf /etc/apparmor.d/linuxhello-kpxc-bridge /etc/systemd/system/linuxhello-kpxc-bridge@.* /etc/polkit-1/rules.d/52-linuxhello-kpxc-bridge.rules /usr/libexec/linuxhello/linuxhello-kpxc-bridge /tmp/lh674 /home/lh/other.kdbx /home/lh/.local/share/linuxhello /run/linuxhello-kpxc
systemctl daemon-reload; systemctl restart polkit
REMOTE
[ "$fail" -eq 0 ] && echo "ALL PASSED" || echo "$fail FAILED"
exit "$fail"
