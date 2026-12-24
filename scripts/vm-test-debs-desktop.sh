#!/usr/bin/env bash
# The checks are strings run by eval, which shellcheck does not read.
# shellcheck disable=SC2016,SC2034
# The packages in the desktop VM (linux-hello#743, #745): the login screen, the setup wizard and the page in
# System Settings. A person without a PIN signs in at the packaged login screen with the account password;
# the wizard opens and sets a PIN. They sign in again with the PIN, the passkey window makes a passkey, and
# System Settings opens the page. After removal greetd's settings are as they were. Prints PASS or FAIL
# per check.
#
#   export LH_VM_NAME=linux-hello-vm-2604-desktop LH_VM_RELEASE=26.04 LH_VM_SSH_PORT=2224
#   scripts/vm.sh up && scripts/vm-test-debs-desktop.sh [DIR]   screenshots go to DIR
#
# Run it directly: `make` points at the VM without a desktop. The packages are built with `make debs` of
# $LH_TREE (default: $CLONE_DIR), see vm-debs-common.sh. It changes only the VM. greetd must show its own
# login program there, and Linux Hello from scripts/prototype/install.sh must not be installed. The
# settings page is checked on Ubuntu 26.04 only: Ubuntu 24.04 has Plasma 5.
set -euo pipefail
source "$(dirname "$0")/../common.sh"
source "$(dirname "$0")/vm-config.sh"
: "${LH_VM_DIR:=$LH_VM_ROOT/${LH_VM_NAME:-linux-hello-vm}}"
vm="$(dirname "$0")/vm.sh"
out="${1:-debs-shots}"
tree="${LH_TREE:-$CLONE_DIR}"
mkdir -p "$out"
r() { bash "$vm" ssh "$@"; }
bash "$vm" status | grep -q '^running' || die "the VM is not running: scripts/vm.sh up"
r 'command -v startplasma-wayland greetd cage >/dev/null' || die "the VM has no desktop: scripts/vm-desktop.sh"
r 'grep -q "^command = .*agreety" /etc/greetd/config.toml' || die "greetd does not show its own login program in the VM"
source "$(dirname "$0")/vm-debs-common.sh"
source "$(dirname "$0")/vm-passkey-common.sh" # keys()
fail=0
check() { if eval "$2" >/dev/null 2>&1; then echo "PASS $1"; else echo "FAIL $1"; fail=$((fail + 1)); fi; }
wait_for() { r "for _ in \$(seq $1); do $2 && exit 0; sleep 0.5; done; exit 1"; }
debs_into_vm
r 'rm -f ~/debs/linuxhello-desktop_*.deb' # it turns Linux Hello on; vm-test-debs-kubuntu.sh checks it
release=$(r '. /etc/os-release && echo "$VERSION_ID"')

log "apt install"
r 'sudo systemctl stop greetd 2>/dev/null; sudo loginctl terminate-user lh 2>/dev/null; sleep 2; mkdir -p ~/kept && cp /etc/greetd/config.toml ~/kept/' || true
traces() { r 'sudo find /etc /usr /var/lib /run -xdev -iname "*linuxhello*" -not -path "/var/lib/apt/*" -not -path "/run/user/*" 2>/dev/null | sort' || true; }
traces_before=$(traces) # what older checks left in the VM
# A password for the person, who has none in the VM; the old state comes back at the end.
hash_before=$(r 'sudo getent shadow lh | cut -d: -f2')
r 'echo "lh:1357911" | sudo chpasswd; rm -rf ~/.local/state/linuxhello'
greetd_before=$(r 'cat /etc/greetd/config.toml | sha256sum'); pam_before=$(r 'cat /etc/pam.d/* | sha256sum')
check "apt_installs_every_package" 'r "sudo DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 install -y ~/debs/*.deb"'
check "installing_leaves_the_login_screen_alone" '[ "$(r "cat /etc/greetd/config.toml | sha256sum")" = "$greetd_before" ] && grep -q ^disabled <<<"$(r linuxhello-greetd\ status)"'
r 'sudo tpm2_dictionarylockout --clear-lockout; sudo tpm2_dictionarylockout --setup-parameters --max-tries=100 --recovery-time=10 --lockout-recovery-time=10' 2>/dev/null || true
log "the login screen"
check "it_is_turned_on" 'r "sudo linuxhello-pam enable login && sudo linuxhello-greetd enable"'
since=$(r 'date "+%F %T"')
r 'sudo systemctl stop getty@tty1 2>/dev/null; sudo systemctl reset-failed greetd 2>/dev/null; sudo rm -f /run/greetd.run; sudo systemctl start greetd'
check "greetd_runs_it_as_its_own_user" 'wait_for 40 "pgrep -u _greetd -x linuxhello-gree"'
# A person without a PIN signs in with the account password, and the setup wizard opens (linux-hello#745).
keys shift; sleep 6; bash "$vm" screenshot "$out/1-no-pin.png" >/dev/null
keys 1 3 5 7 9 1 1 ret
check "without_a_pin_the_password_signs_in" 'wait_for 80 "pgrep -u lh -x plasmashell"'
check "the_setup_wizard_opens_at_the_first_login" 'wait_for 60 "pgrep -u lh -x linuxhello-setu"'
sleep 12; bash "$vm" screenshot "$out/2-wizard.png" >/dev/null
keys ret; sleep 1; keys 2 4 6 8 1 0 ret 2 4 6 8 1 0 ret; sleep 5; bash "$vm" screenshot "$out/3-wizard-pin.png" >/dev/null
check "the_wizard_sets_the_pin" 'r "sudo test -d /var/lib/linuxhello/users/1000"'
keys ret; sleep 1; bash "$vm" screenshot "$out/4-wizard-done.png" >/dev/null; keys ret
check "the_wizard_ends_and_remembers_it" 'wait_for 20 "! pgrep -u lh -x linuxhello-setu >/dev/null" && r "test -f ~/.local/state/linuxhello/setup-offered"'
r 'sudo loginctl terminate-user lh' 2>/dev/null || true; sleep 4
check "after_a_logout_the_login_screen_is_back" 'wait_for 40 "pgrep -u _greetd -x linuxhello-gree"'
keys shift; sleep 6; bash "$vm" screenshot "$out/5-login.png" >/dev/null
keys 9 9 9 9 9 9 ret; sleep 4; bash "$vm" screenshot "$out/6-wrong-pin.png" >/dev/null
check "a_wrong_pin_signs_nobody_in" '! r "pgrep -u lh -x plasmashell"'
keys 2 4 6 8 1 0 ret
check "the_pin_signs_in_and_plasma_starts" 'wait_for 80 "pgrep -u lh -x plasmashell"'
sleep 12; bash "$vm" screenshot "$out/7-plasma.png" >/dev/null
check "the_wizard_does_not_open_a_second_time" '! r "pgrep -u lh -x linuxhello-setu"'

log "the passkey window"
r 'python3 -c "import fido2" 2>/dev/null || sudo DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 install -y -q python3-fido2 >/dev/null 2>&1; cat > ~/passkey.py' <<'PY'
# Asks the virtual key for a passkey, as a browser does, and prints whether the person was verified.
import os
from fido2.ctap2 import Ctap2
from fido2.ctap2.base import Info
from fido2.hid import CtapHidDevice
# python3-fido2 1.1.2, on Ubuntu 24.04, wants a list of extensions, which CTAP lets a key leave out.
parse = Info.from_dict.__func__
Info.from_dict = classmethod(lambda cls, data: parse(cls, {2: [], **data}))
key = Ctap2(next(CtapHidDevice.list_devices()))
made = key.make_credential(os.urandom(32), {"id": "example.org", "name": "example.org"}, {"id": b"lh", "name": "lh"},
                           [{"type": "public-key", "alg": -7}], options={"uv": True})
print("made, verified" if made.auth_data.is_user_verified() else "made")
PY
r 'rm -f ~/passkey.out; nohup python3 ~/passkey.py > ~/passkey.out 2>&1 &'
check "the_window_opens" 'wait_for 20 "systemctl is-active --quiet linuxhello-prompt@1000"'
sleep 3; bash "$vm" screenshot "$out/8-passkey.png" >/dev/null
keys 2 4 6 8 1 0 ret; sleep 3
said=$(r 'cat ~/passkey.out' || true)
check "the_pin_makes_a_passkey" 'grep -qx "made, verified" <<<"$said"'

if [[ "$release" != 24.04 ]]; then
  log "the page in System Settings"
  session='export XDG_RUNTIME_DIR=/run/user/1000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus;'
  listed=$(r "QT_QPA_PLATFORM=offscreen kcmshell6 --list 2>/dev/null" || true)
  check "system_settings_lists_the_page" 'grep -q "^kcm_linuxhello " <<<"$listed"'
  r "$session systemd-run --user --quiet --collect --unit=lh743-settings -E WAYLAND_DISPLAY=wayland-0 -E QT_QPA_PLATFORM=wayland systemsettings kcm_linuxhello"; sleep 8
  bash "$vm" screenshot "$out/9-settings.png" >/dev/null
  said=$(r "$session systemctl --user is-active lh743-settings; journalctl --user -u lh743-settings -o cat --no-pager" || true)
  check "the_page_opens_without_an_error" 'grep -qx active <<<"$said" && ! grep -qE "Error loading QML|Could not find|is not installed|is not a type" <<<"$said"'
  r "$session systemctl --user stop lh743-settings" || true
fi
denied=$(r "sudo journalctl --since '$since' -o cat --no-pager | grep 'apparmor=\"DENIED\"' | grep linuxhello" || true)
[[ -z "$denied" ]] || sed 's/^/INFO /' <<<"$denied" | head -5
check "no_profile_denies_anything" '[ -z "$denied" ]'

log "removal"
r 'sudo systemctl stop greetd; sudo loginctl terminate-user lh' 2>/dev/null || true; sleep 3
check "apt_removes_all_of_it_with_the_first_package" 'r "sudo DEBIAN_FRONTEND=noninteractive apt-get remove -y linuxhello && ! dpkg -l | grep -E \"^ii +(linuxhello|libpam-linuxhello)\""'
check "greetd_has_its_own_login_program_back" '[ "$(r "cat /etc/greetd/config.toml | sha256sum")" = "$greetd_before" ]'
check "every_sign_in_file_is_as_it_was" '[ "$(r "cat /etc/pam.d/* | sha256sum")" = "$pam_before" ]'
r 'sudo DEBIAN_FRONTEND=noninteractive apt-get purge -y "linuxhello*" libpam-linuxhello >/dev/null 2>&1' || true
left=$(comm -13 <(echo "$traces_before") <(traces))
[[ -z "$left" ]] || sed 's/^/INFO left behind: /' <<<"$left"
check "a_purge_leaves_no_file_behind" '[ -z "$left" ]'
r "sudo usermod -p '$hash_before' lh; rm -rf ~/.local/state/linuxhello" || true
r 'rm -rf ~/debs ~/kept ~/passkey.py ~/passkey.out ~/lh-src ~/lh.bundle ~/debs.log' || true
[[ "$fail" -eq 0 ]] && echo "ALL PASSED" || echo "$fail FAILED"
exit "$fail"
