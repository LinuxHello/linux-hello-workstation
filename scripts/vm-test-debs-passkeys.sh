#!/usr/bin/env bash
# The checks are strings run by eval, which shellcheck does not read.
# shellcheck disable=SC2016,SC2034
# linux-hello#762 in the desktop VM: the section "Passkeys on this computer" of the real page in System
# Settings, used with the keyboard alone. The accounts are there only after the PIN; one passkey is deleted
# after a second question; a locked screen hides the accounts. Prints PASS or FAIL per check. The passkeys
# are entries written into the Agent's list, not made by a browser: they show what the page does with a list,
# not that a deleted passkey no longer signs in.
#
#   export LH_VM_NAME=linux-hello-vm-2604-desktop LH_VM_RELEASE=26.04 LH_VM_SSH_PORT=2224
#   scripts/vm.sh up && scripts/vm-test-debs-passkeys.sh [DIR]   screenshots go to DIR
#
# Ubuntu 26.04 only: the settings page needs Plasma 6. $LH_TREE and $LH_DEBS are as in
# vm-test-debs-kubuntu.sh. It changes only the VM, and puts back what scripts/vm-desktop.sh made.
set -euo pipefail
source "$(dirname "$0")/../common.sh"
source "$(dirname "$0")/vm-config.sh"
: "${LH_VM_DIR:=$LH_VM_ROOT/${LH_VM_NAME:-linux-hello-vm}}"
vm="$(dirname "$0")/vm.sh"
out="${1:-passkey-shots}"
tree="${LH_TREE:-$CLONE_DIR}"
mkdir -p "$out"
r() { bash "$vm" ssh "$@"; }
bash "$vm" status | grep -q '^running' || die "the VM is not running: scripts/vm.sh up"
r 'command -v startplasma-wayland >/dev/null' || die "the VM has no desktop: scripts/vm-desktop.sh"
source "$(dirname "$0")/vm-debs-common.sh"
source "$(dirname "$0")/vm-passkey-common.sh" # keys()
fail=0
check() { if eval "$2" >/dev/null 2>&1; then echo "PASS $1"; else echo "FAIL $1"; fail=$((fail + 1)); fi; }
wait_for() { r "for _ in \$(seq $1); do $2 && exit 0; sleep 0.5; done; exit 1"; }
screen_lock='DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus busctl --user call org.freedesktop.ScreenSaver /ScreenSaver org.freedesktop.ScreenSaver Lock'

if [[ -n "${LH_DEBS:-}" ]]; then r 'rm -rf ~/debs && mkdir ~/debs'; tar -C "$LH_DEBS" -c . | r 'tar -C ~/debs -x'; else debs_into_vm; r 'rm -f ~/debs/linuxhello-greeter_*.deb'; fi
log "a computer like Kubuntu"
sddm_instead_of_greetd
check "apt_installs_everything" 'r "$apt install -y ~/debs/*.deb"'
r 's=$(ls /usr/share/wayland-sessions | grep -m1 -E "^plasma(wayland)?\.desktop"); sudo mkdir -p /etc/sddm.conf.d; printf "[Autologin]\nUser=lh\nSession=%s\n" "$s" | sudo tee /etc/sddm.conf.d/lh748.conf >/dev/null
mkdir -p ~/.local/state/linuxhello; touch ~/.local/state/linuxhello/setup-offered'
restart 1-login
check "a_person_sets_a_pin" 'r "printf \"246810\n246810\n\" | linuxhello-ctl pin set"'
r 'cat > /tmp/list.py; python3 -I /tmp/list.py > /tmp/list.toml; sudo install -o linuxhello -g linuxhello -m600 /tmp/list.toml /var/lib/linuxhello/users/1000/credentials.toml' <<'PY'
import hashlib
print("version = 1")
rows = [("mail.example", "alice@home"), ("mail.example", "alice@work"), ("bank.example", "alice"), ("webauthn.io", "<b>test</b>")]
for n, (website, user) in enumerate(rows, 1):
    print("\n[[credential]]")
    print(f'handle = "{n:032x}"\nrp_id = "{website}"\nrp_id_hash = "{hashlib.sha256(website.encode()).hexdigest()}"')
    print(f'user_id = "{user.encode().hex()}"\nuser_name = "{user}"\nprovider = "tpm"\ncreated_at = {1766000000 + n * 86400}')
    for blob in ("site_key_public", "site_key_private", "key_public", "key_private"):
        print(f'{blob} = "{"01" * 20}"')
PY
listed() { r "sudo grep -c '^user_name' /var/lib/linuxhello/users/1000/credentials.toml"; }
events() { r "sudo journalctl -b -q --no-pager -o cat LH_EVENT=$1 | wc -l"; }

log "the page, with the keyboard"
# The page opens like a program of Plasma's menu. Eight times Tab: the three fields of the PIN section with a
# button in each, "I forgot my PIN" and then the PIN of this section.
r 'export XDG_RUNTIME_DIR=/run/user/1000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus
systemd-run --user --quiet --collect --unit=lh762 -E WAYLAND_DISPLAY=wayland-0 -E QT_QPA_PLATFORM=wayland kcmshell6 kcm_linuxhello'
sleep 9; keys meta_l-pgup; sleep 2; keys tab tab tab tab tab tab tab tab; sleep 1
keys 9 9 9 9 9 9 ret; sleep 6; bash "$vm" screenshot "$out/2-wrong-pin.png" >/dev/null
check "a_wrong_pin_opens_no_list" '[ "$(r "sudo journalctl -b -q --no-pager -o cat LH_EVENT=passkey_list LH_OUTCOME=success | wc -l")" = 0 ] && [ "$(events passkey_list)" = 1 ]'
keys 2 4 6 8 1 0 ret; sleep 6; bash "$vm" screenshot "$out/3-accounts.png" >/dev/null
check "the_pin_opens_the_list" '[ "$(r "sudo journalctl -b -q --no-pager -o cat LH_EVENT=passkey_list LH_OUTCOME=success | wc -l")" = 1 ]'
# The focus is on "Hide accounts"; three back is Delete of the second row, alice@work.
keys shift-tab shift-tab shift-tab spc; sleep 1; bash "$vm" screenshot "$out/4-asked.png" >/dev/null
check "nothing_is_deleted_before_the_second_question" '[ "$(listed)" = 4 ]'
keys spc; sleep 1; check "cancel_deletes_nothing" '[ "$(listed)" = 4 ]' # the focus is on Cancel
keys shift-tab shift-tab shift-tab spc; sleep 1; keys tab spc; sleep 5; bash "$vm" screenshot "$out/5-deleted.png" >/dev/null
check "one_passkey_is_deleted_and_it_is_the_right_one" '[ "$(listed)" = 3 ] && ! r "sudo grep -q alice@work /var/lib/linuxhello/users/1000/credentials.toml"'
check "the_deletion_is_in_the_audit_log_without_a_name" '[ "$(events passkey_deleted)" = 1 ] && ! r "sudo journalctl -b -q --no-pager -o json _SYSTEMD_UNIT=linuxhello-agent.service | grep -qE \"mail.example|alice\""'

log "a lock hides the accounts"
r "$screen_lock" >/dev/null; sleep 6; keys shift; sleep 2; keys 2 4 6 8 1 0 ret; sleep 6; bash "$vm" screenshot "$out/6-after-the-lock.png" >/dev/null
# With the list closed the keyboard is back in the PIN field, and the PIN opens the list again.
keys 2 4 6 8 1 0 ret; sleep 6
check "after_a_lock_the_pin_is_needed_again" '[ "$(r "sudo journalctl -b -q --no-pager -o cat LH_EVENT=passkey_list LH_OUTCOME=success | wc -l")" = 2 ]'
r 'XDG_RUNTIME_DIR=/run/user/1000 systemctl --user stop lh762.service 2>/dev/null; true'

log "put the VM back"
greetd_instead_of_sddm
[[ "$fail" -eq 0 ]] && echo "ALL PASSED" || echo "$fail FAILED"
exit "$fail"
