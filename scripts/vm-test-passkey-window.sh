#!/usr/bin/env bash
# The checks are strings run by eval, which shellcheck does not read.
# shellcheck disable=SC2016,SC2034,SC2329
# linux-hello#649 in the desktop VM: the whole path of a passkey. A CTAP2 client of the person asks the
# virtual security key, the real Agent opens the real prompt window, the PIN is typed into it, and the
# TPM provider signs with the VM's software TPM. Everything runs as its unit under its AppArmor
# profile in enforce mode. Prints PASS or FAIL per check.
#
#   export LH_VM_NAME=linux-hello-vm-2604-desktop LH_VM_RELEASE=26.04 LH_VM_SSH_PORT=2224
#   scripts/vm.sh up && scripts/vm-test-passkey-window.sh [DIR]   screenshots go to DIR
#
# Run it directly: `make` points at the VM without a desktop. It needs a desktop VM
# (scripts/vm-desktop.sh), Ubuntu 24.04 or 26.04. The programs are built here, or in the VM when that
# runs another release (scripts/vm-build.sh). $LH_TREE is the linux-hello tree to test (default:
# $CLONE_DIR). It changes only the VM: it installs python3-fido2 and keepassxc from the Ubuntu archive, installs
# Linux Hello, sets a PIN for lh, and removes the PIN, the passkeys and the window again. The client is
# python-fido2, not a browser.
#
# The last part is linux-hello#664: a program of the same person sends the window keystrokes and clicks
# through KWin (scripts/vm-forge-input.py). They arrive, so they may refuse a request or send a PIN the
# program already knows, and nothing else may come of them.
set -euo pipefail
source "$(dirname "$0")/../common.sh"
source "$(dirname "$0")/vm-config.sh"
: "${LH_VM_DIR:=$LH_VM_ROOT/${LH_VM_NAME:-linux-hello-vm}}"
vm="$(dirname "$0")/vm.sh"
scripts="$(cd "$(dirname "$0")" && pwd)"
out="${1:-passkey-shots}"
tree="${LH_TREE:-${CLONE_DIR:-$(dirname "$0")/../../linux-hello}}"
mkdir -p "$out"
bash "$vm" status | grep -q '^running' || die "the VM is not running: scripts/vm.sh up"
[[ -f "$tree/security/apparmor/linuxhello-prompt" ]] || die "$tree has no prompt profile: set LH_TREE"
r() { bash "$vm" ssh "$@"; }
source "$(dirname "$0")/vm-build.sh"
fail=0
check() { if eval "$2" >/dev/null 2>&1; then echo "PASS $1"; else echo "FAIL $1"; fail=$((fail + 1)); fi; }

source "$scripts/vm-passkey-common.sh"
passkey_build
cp "$scripts/vm-forge-input.py" "$work/forge.py"
cat > "$work/client.py" <<'PY'
# One request to the virtual key, as a browser sends it: client.py info | make | get | time (get, and
# when it started and ended). Prints one line.
import os, pickle, sys, time
from fido2.ctap import CtapError
from fido2.ctap2 import Ctap2
from fido2.hid import CtapHidDevice
from fido2.ctap2.base import Info
# python3-fido2 1.1.2, on Ubuntu 24.04, wants a list of extensions, which CTAP lets a key leave out.
parse = Info.from_dict.__func__
Info.from_dict = classmethod(lambda cls, data: parse(cls, {2: [], **data}))
kept, rp = "/tmp/lh649-credential", "example.org"
try:
    key = Ctap2(next(CtapHidDevice.list_devices()))
    if sys.argv[1] == "info":
        print("info", key.info.options)
    elif sys.argv[1] == "make":
        made = key.make_credential(os.urandom(32), {"id": rp, "name": rp}, {"id": b"lh", "name": "lh"},
                                   [{"type": "public-key", "alg": -7}], options={"uv": True})
        data = made.auth_data.credential_data
        pickle.dump((data.credential_id, dict(data.public_key)), open(kept, "wb"))
        print("made", "uv" if made.auth_data.is_user_verified() else "no-uv")
    elif sys.argv[1] in ("alice", "bob"):  # a resident passkey for this account at a website of its own
        name = sys.argv[1]
        made = key.make_credential(os.urandom(32), {"id": "two.example", "name": "two"},
                                   {"id": name.encode(), "name": name + "@two.example", "displayName": name.title()},
                                   [{"type": "public-key", "alg": -7}], options={"uv": True, "rk": True})
        data = made.auth_data.credential_data
        pickle.dump(dict(data.public_key), open("/tmp/lh649-" + name, "wb"))
        print("made", name)
    elif sys.argv[1] == "any":  # names no passkey
        from fido2.cose import CoseKey
        digest = os.urandom(32)
        got = key.get_assertion("two.example", digest, options={"uv": True})
        name = got.user["id"].decode()
        got.verify(digest, CoseKey.parse(pickle.load(open("/tmp/lh649-" + name, "rb"))))
        print("signed", name)
    else:
        from fido2.cose import CoseKey
        credential, public = pickle.load(open(kept, "rb"))
        digest = os.urandom(32)
        start = time.time()
        got = key.get_assertion(rp, digest, [{"type": "public-key", "id": credential}], options={"uv": True})
        end = time.time()
        got.verify(digest, CoseKey.parse(public))  # raises when the signature is wrong
        print("signed", "uv" if got.auth_data.is_user_verified() else "no-uv", *([start, end] if sys.argv[1] == "time" else []))
except CtapError as error:
    print("refused", hex(int(error.code)))
except StopIteration:
    print("no key")
PY

passkey_install
passkey_session
U=linuxhello-prompt@1000.service
since=$(r 'date "+%F %T"')
passkey_wake

# Sends a request, waits for the window, takes a screenshot unless its name is -, types the keys, and leaves the client's line in $answer and
# whether the window ran in $window.
answer='' window='' send=keys
ask() { # make|get, screenshot name, keys...
  local what=$1 shot=$2; shift 2
  r "rm -f /tmp/lh649-answer; nohup sh -c 'python3 /tmp/lh649/client.py $what > /tmp/lh649-answer 2>&1; echo end >> /tmp/lh649-answer' >/dev/null 2>&1 &"
  window=$(r "for _ in \$(seq 30); do systemctl is-active --quiet $U && break; sleep 0.2; done; systemctl is-active $U; sleep 2" || true)
  [ "$shot" = - ] || bash "$vm" screenshot "$out/$shot.png" >/dev/null
  "$send" "$@"
  answer=$(r 'for _ in $(seq 50); do grep -q "^end$" /tmp/lh649-answer 2>/dev/null && break; sleep 0.2; done; for _ in $(seq 20); do systemctl is-active --quiet '$U' || break; sleep 0.1; done; cat /tmp/lh649-answer' | grep -v '^end$' || true)
  echo "INFO $what: window $window, answer: $answer"
}
# The same keys as Linux input codes, sent by a program of the person inside the session, on $route.
route='' said=''
forged() {
  said=$(r "XDG_RUNTIME_DIR=/run/user/1000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus /tmp/lh649/forge-python /tmp/lh649/forge.py $route $*")
}
gone() { ! r "systemctl is-active --quiet $U"; }

log "before a PIN is set"
check "every_unit_runs" 'r systemctl is-active linuxhello-agent linuxhello-ctap linuxhello-tpm-provider'
info=$(r 'python3 /tmp/lh649/client.py info'); echo "INFO $info"
check "without_a_pin_the_key_offers_no_verification" 'grep -q "^info" <<<"$info" && ! grep -q "'"'uv'"': True" <<<"$info"'
check "a_pin_is_set" 'r "printf \"246810\n246810\n\" | linuxhello-ctl pin set" | grep -q "Done"'

log "requests through the window"
info=$(r 'python3 /tmp/lh649/client.py info'); echo "INFO $info"
check "with_a_pin_the_key_offers_verification" 'grep -q "'"'uv'"': True" <<<"$info"'
ask make 01-create 2 4 6 8 1 0 ret
check "the_right_pin_in_the_window_makes_a_passkey" '[ "$window" = active ] && [ "$answer" = "made uv" ]'
check "the_window_is_gone_after_the_answer" gone
ask get 02-sign-in 2 4 6 8 1 0 ret
check "the_right_pin_in_the_window_signs_and_the_signature_verifies" '[ "$window" = active ] && [ "$answer" = "signed uv" ]'
check "the_window_is_gone_after_the_sign_in" gone
ask get 03-wrong-pin 9 9 9 9 9 9 ret
check "a_wrong_pin_signs_nothing" '[ "$window" = active ] && grep -q "^refused" <<<"$answer"'
ask get 04-escape esc
check "escape_signs_nothing" '[ "$window" = active ] && grep -q "^refused" <<<"$answer"'
# linux-hello#668: the window dies without an answer. The client must hear of it long before the 120 s limit.
kill_window() { r "sudo systemctl kill --kill-whom=main --signal=KILL $U"; died=$SECONDS; }
send=kill_window died=0
ask get -
took=$((SECONDS - died)); echo "INFO refused after $took s"
check "a_window_that_dies_refuses_the_request_at_once" '[ "$window" = active ] && grep -q "^refused" <<<"$answer" && [ "$took" -le 4 ]'
send=keys
ask get - 2 4 6 8 1 0 ret
check "the_next_request_after_that_works" '[ "$window" = active ] && [ "$answer" = "signed uv" ]'
# linux-hello#735: another program opens a window just after this one, as Chromium does, and the desktop
# gives it the keyboard. The PIN must reach the passkey window all the same.
with_a_newcomer() {
  r 'export XDG_RUNTIME_DIR=/run/user/1000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus; systemd-run --user --quiet --collect --unit=lh735-newcomer -E WAYLAND_DISPLAY=wayland-0 -E QT_QPA_PLATFORM=wayland konsole --nofork; sleep 3; systemctl --user is-active --quiet lh735-newcomer' || return 0
  bash "$vm" screenshot "$out/13-newcomer.png" >/dev/null
  keys "$@"
  r 'XDG_RUNTIME_DIR=/run/user/1000 systemctl --user stop lh735-newcomer'
}
send=with_a_newcomer; ask get - 2 4 6 8 1 0 ret; send=keys
check "a_window_that_opens_later_does_not_get_the_pin" '[ "$window" = active ] && [ "$answer" = "signed uv" ]'
# linux-hello#679: two accounts at one website. The newest, bob, comes first in the list.
ask alice - 2 4 6 8 1 0 ret; sleep 1
ask any 07-one-account 2 4 6 8 1 0 ret
check "one_account_asks_for_no_choice" '[ "$answer" = "signed alice" ]'
ask bob - 2 4 6 8 1 0 ret
ask any 08-choice down ret shift shift shift shift shift shift shift shift 2 4 6 8 1 0 ret
check "the_older_account_can_be_picked_and_signs" '[ "$window" = active ] && [ "$answer" = "signed alice" ]'
ask any - ret shift shift shift shift shift shift shift shift 2 4 6 8 1 0 ret
check "the_newest_account_can_be_picked_and_signs" '[ "$answer" = "signed bob" ]'
ask any - down ret shift shift shift shift shift shift shift shift esc
check "after_the_choice_the_person_can_still_refuse" 'grep -q "^refused" <<<"$answer"'
pick_and_look() { keys down ret; sleep 2; bash "$vm" screenshot "$out/09-picked.png" >/dev/null; keys esc; }
send=pick_and_look; ask any -; send=keys
ask any - 2 4 6 8 1 0 esc
check "a_pin_typed_before_the_choice_signs_nothing" 'grep -q "^refused" <<<"$answer"'

log "how long a sign-in takes, without the person's time (linux-hello#210)"
# A software TPM: this finds a regression and says nothing about the 700 ms budget on a hardware TPM.
# Measured 2026-12-23 with linux-hello#694: a median of 0.75 s on Ubuntu 26.04 and 0.90 s on 24.04. Before it, when the
# window loaded OpenGL, 1.0 s and 1.15 s; before linux-hello#688, 2.0 s and 2.2 s.
check_time() {
  (cd "$LH_VM_DIR" && python3 "$scripts/vm-passkey-budget.py" 10 "${LH_SIGN_IN_LIMIT_MS:-1100}") > "$work/times"
}
check "ten_sign_ins_are_signed_and_stay_within_the_software_tpm_limit" check_time
sed 's/^/INFO /' "$work/times"

# linux-hello#157: the policy asks for a second passkey, so the window reminds of one and stops nothing.
r 'sudo bash -s' <<'REMOTE'
install -d -m 755 /etc/linuxhello/policy.d
printf '[rp_class.two]\nmatch = ["two.example"]\nrequire_second_credential = true\n' > /etc/linuxhello/policy.d/99-lh157.toml
chmod 644 /etc/linuxhello/policy.d/99-lh157.toml
REMOTE
ask alice 10-reminder 2 4 6 8 1 0 ret
check "with_the_reminder_a_passkey_is_made_as_usual" '[ "$window" = active ] && [ "$answer" = "made alice" ]'
ask any 11-no-reminder ret shift shift shift shift shift shift shift shift 2 4 6 8 1 0 ret
check "a_sign_in_there_works_as_usual" 'grep -q "^signed" <<<"$answer"'
r 'sudo rm -f /etc/linuxhello/policy.d/99-lh157.toml'
r 'sudo mv /etc/polkit-1/rules.d/51-linuxhello-prompt.rules /tmp/lh649/; sudo systemctl restart polkit; sleep 1'
ask get 05-no-window shift
check "without_polkits_permission_there_is_no_window_and_no_signature" '[ "$window" != active ] && grep -q "^refused" <<<"$answer"'
r 'sudo mv /tmp/lh649/51-linuxhello-prompt.rules /etc/polkit-1/rules.d/; sudo systemctl restart polkit'

log "keystrokes and clicks sent by another program of the person"
send=forged
# KWin offers fake input only to a program that a desktop file names, and the person's own folder counts.
# The program is a copy of Python: Ubuntu 26.04 ships a desktop file for the original, and KWin reads
# only one of the files that name a program.
r 'cp "$(readlink -f /usr/bin/python3)" /tmp/lh649/forge-python'
sycoca=$(r 'command -v kbuildsycoca6 || command -v kbuildsycoca5')  # Plasma 6 or Plasma 5
log "put the VM back"
r "rm -f ~/.local/share/applications/lh664-forge.desktop; XDG_RUNTIME_DIR=/run/user/1000 $sycoca >/dev/null 2>&1; sleep 1"
route=fake; forged 42; echo "INFO fake input, not declared: $said"
check "fake_input_is_not_offered_to_an_undeclared_program" '[ "$said" = "not offered" ]'
r 'mkdir -p ~/.local/share/applications; printf "[Desktop Entry]\nType=Application\nName=Forge\nExec=%s\nNoDisplay=true\nX-KDE-Wayland-Interfaces=org_kde_kwin_fake_input\n" /tmp/lh649/forge-python > ~/.local/share/applications/lh664-forge.desktop'
r "XDG_RUNTIME_DIR=/run/user/1000 $sycoca >/dev/null 2>&1; sleep 1"
# KWin 5, on Ubuntu 24.04, has no such channel for remote desktops; then only the refusal is checked.
routes='fake eis'
if r 'dpkg --compare-versions "$(dpkg-query -W -f="\${Version}" kwin-wayland)" lt 4:6'; then
  routes=fake route=eis; forged 1; echo "INFO the remote-desktop channel: $said"
  check "kwin_5_opens_no_remote_desktop_channel" 'grep -q "^refused" <<<"$said"'
fi
for route in $routes; do
  # Enter without a PIN does nothing, so Escape follows it to end the request.
  ask get - 28 28 28 1
  check "${route}_a_forged_enter_signs_nothing" '[ "$window" = active ] && [ "$said" = sent ] && grep -q "^refused" <<<"$answer"'
  ask get - 1
  check "${route}_a_forged_escape_only_refuses" '[ "$window" = active ] && [ "$said" = sent ] && grep -q "^refused" <<<"$answer"'
  ask get - 10 10 10 10 10 10 28
  check "${route}_a_forged_wrong_pin_signs_nothing" '[ "$window" = active ] && [ "$said" = sent ] && grep -q "^refused" <<<"$answer"'
  # The exposure ADR-0020 accepts, and the proof that forged keys do arrive in the checks above.
  ask get - 3 5 7 9 2 11 28
  check "${route}_forged_keys_arrive_so_a_known_pin_signs" '[ "$window" = active ] && [ "$answer" = "signed uv" ]'
done
route=fake
# The window is in the middle of the screen. The grid leaves out the title bar, so only a click on
# Refuse can end the request, and the refusal proves that the clicks arrive.
area=$(python3 -c 'import struct,sys; w, h = struct.unpack(">II", open(sys.argv[1], "rb").read(24)[16:]); print(w//2-215, h//2-115, w//2+215, h//2+115, sep=":")' "$out/02-sign-in.png")
ask get 06-clicks "clicks:$area"
check "forged_clicks_all_over_the_window_arrive_and_only_refuse" '[ "$window" = active ] && [ "$said" = sent ] && grep -q "^refused" <<<"$answer"'
send=keys

log "portable passkeys, in the person's KeePassXC file (linux-hello#711)"
r 'sudo bash -s' <<'REMOTE'
install -d -m 755 /etc/linuxhello /etc/linuxhello/policy.d
printf '[rp_class.portable]\nmatch = ["example.org", "two.example"]\nprovider = "keepassxc"\n' > /etc/linuxhello/policy.d/90-lh711.toml
chmod 644 /etc/linuxhello/policy.d/90-lh711.toml
REMOTE
file=.local/share/linuxhello/passkeys.kdbx
index=/var/lib/linuxhello/users/1000/credentials.toml
tpms=$(r "sudo sha256sum $index")
ask make - shift
check "without_a_passkey_file_nothing_is_made_and_no_window_opens" '[ "$window" != active ] && [ "$answer" = "refused 0x30" ]'
check "the_person_sets_up_the_file" 'r "printf \"246810\nlong pass phrase\nlong pass phrase\n\" | linuxhello-ctl passkey-file" | grep -q "Done\."'
ask make 10-portable 2 4 6 8 1 0 ret
check "a_portable_passkey_is_made_through_the_window" '[ "$window" = active ] && [ "$answer" = "made uv" ]'
check "keepassxc_finds_it_in_the_file" 'r "echo long pass phrase | keepassxc-cli ls -q $file" | grep -q "example.org"'
sleep 2 # the Agent renews its list of the file on its own time
ask get 11-portable-sign-in 2 4 6 8 1 0 ret
check "it_signs_and_the_signature_verifies" '[ "$window" = active ] && [ "$answer" = "signed uv" ]'
ask get - 9 9 9 9 9 9 ret
check "a_wrong_pin_signs_nothing_with_it" 'grep -q "^refused" <<<"$answer"'
ask alice - 2 4 6 8 1 0 ret; sleep 2; ask bob - 2 4 6 8 1 0 ret; sleep 2
ask any 12-portable-choice down ret shift shift shift shift shift shift shift shift 2 4 6 8 1 0 ret
check "the_older_of_two_portable_accounts_can_be_picked_and_signs" '[ "$window" = active ] && [ "$answer" = "signed alice" ]'
check "the_list_of_the_tpms_passkeys_is_unchanged" '[ -n "$tpms" ] && [ "$(r "sudo sha256sum $index")" = "$tpms" ]'
r "sudo journalctl -u linuxhello-kpxc-bridge@1000.service --since '$since' -o cat --no-pager | grep '^linuxhello-kpxc-bridge:' | sort | uniq -c" | sed 's/^/INFO /' || true

denied=$(r "sudo journalctl --since '$since' -o cat --no-pager | grep 'apparmor=\"DENIED\"' | grep linuxhello" || true)
[ -z "$denied" ] || sed -E 's/.*(apparmor="DENIED")/INFO \1/; s/ pid=.* label=/ label=/' <<<"$denied" | sort | uniq -c | head
check "no_profile_denies_anything" '[ -z "$denied" ]'
r "sudo journalctl --since '$since' -o cat --no-pager -u linuxhello-agent -u linuxhello-ctap -u $U | tail -15" | sed 's/^/INFO log: /'

log "put the VM back"
r "rm -f ~/.local/share/applications/lh664-forge.desktop; XDG_RUNTIME_DIR=/run/user/1000 $sycoca >/dev/null 2>&1" || true
passkey_put_back
[ "$fail" -eq 0 ] && echo "ALL PASSED" || echo "$fail FAILED"
exit "$fail"
