#!/usr/bin/env bash
# The checks are strings run by eval, which shellcheck does not read.
# shellcheck disable=SC2016,SC2034
# linux-hello#747 in the desktop VM: from SDDM, Kubuntu's login screen, to Linux Hello's and back, as
# docs/packages.md of linux-hello says. The VM restarts after every step, because that is when a person
# would find out. Prints PASS or FAIL per check.
#
#   export LH_VM_NAME=linux-hello-vm-2604-desktop LH_VM_RELEASE=26.04 LH_VM_SSH_PORT=2224
#   scripts/vm.sh up && scripts/vm-test-debs-sddm.sh [DIR]   screenshots go to DIR
#
# Run it directly: `make` points at the VM without a desktop. The packages are built with `make debs` of
# $LH_TREE (default: $CLONE_DIR), see vm-debs-common.sh. It changes only the VM: it takes greetd out and
# installs SDDM and the X server at the start, and at the end takes SDDM out and puts greetd back,
# disabled, as scripts/vm-desktop.sh leaves it. Linux Hello must not be installed there.
set -euo pipefail
source "$(dirname "$0")/../common.sh"
source "$(dirname "$0")/vm-config.sh"
: "${LH_VM_DIR:=$LH_VM_ROOT/${LH_VM_NAME:-linux-hello-vm}}"
vm="$(dirname "$0")/vm.sh"
out="${1:-sddm-shots}"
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
sddm_shows() { wait_for 60 "pgrep -u sddm sddm-greeter >/dev/null" && ! r "pgrep -x greetd"; }
linux_hello_shows() { wait_for 60 "pgrep -u _greetd -x linuxhello-gree >/dev/null" && ! r "pgrep -x sddm"; }
debs_into_vm
r 'rm -f ~/debs/linuxhello-desktop_*.deb' # it turns Linux Hello on; vm-test-debs-kubuntu.sh checks it
log "a computer with SDDM"
sddm_instead_of_greetd
restart 1-sddm
check "sddm_shows_the_login_screen_at_first" sddm_shows
check "the_packages_install" 'r "$apt install -y ~/debs/*.deb"'
r 'sudo tpm2_dictionarylockout --clear-lockout; sudo tpm2_dictionarylockout --setup-parameters --max-tries=100 --recovery-time=10 --lockout-recovery-time=10' 2>/dev/null || true
restart 2-installed
check "installing_changes_no_login_screen" sddm_shows

log "the switch"
said=$(r 'printf "246810\n246810\n" | linuxhello-ctl pin set' 2>&1 || true)
check "a_person_sets_a_pin" 'grep -q Done <<<"$said"'
check "the_two_commands_of_the_guide_succeed" 'r "sudo linuxhello-pam enable login && sudo linuxhello-greetd switch"'
restart 3-switched
check "linux_hello_shows_the_login_screen" linux_hello_shows
keys ctrl-alt-f3; sleep 4; keys l h ret; sleep 3; keys ret; sleep 3; keys 1 3 5 7 9 1 1 ret; sleep 4
bash "$vm" screenshot "$out/4-console.png" >/dev/null
check "enter_and_the_password_sign_in_on_the_text_console" 'r "ps -o user= -t tty3 | grep -qx lh"'
keys ctrl-d; sleep 1; keys ctrl-alt-f7; sleep 3
keys 2 4 6 8 1 0 ret
check "the_pin_signs_in_and_plasma_starts" 'wait_for 80 "pgrep -u lh -x plasmashell"'
check "sddm_is_updated" 'r "$apt install -y --reinstall sddm"'
restart 5-sddm-updated
check "an_update_of_sddm_does_not_take_the_login_screen_back" linux_hello_shows

log "the way back"
check "disable_succeeds" 'r "sudo linuxhello-greetd disable"'
restart 6-back
check "sddm_is_back" sddm_shows
check "a_second_switch_succeeds" 'r "sudo linuxhello-greetd switch"'
restart 7-switched-again
check "linux_hello_shows_it_again" linux_hello_shows
check "apt_removes_the_packages" 'r "$apt remove -y linuxhello"'
restart 8-removed
check "sddm_is_back_after_the_removal" sddm_shows

log "put the VM back"
greetd_instead_of_sddm
[[ "$fail" -eq 0 ]] && echo "ALL PASSED" || echo "$fail FAILED"
exit "$fail"
