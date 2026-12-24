#!/usr/bin/env bash
# The checks are strings run by eval, which shellcheck does not read.
# shellcheck disable=SC2016,SC2034
# linux-hello#740 in the test VM: Linux Hello's Debian packages. They are installed with apt, used (a
# PIN unlocks sudo, the virtual security key appears), installed once more as an upgrade, removed and
# purged. Prints PASS or FAIL per check.
#
#   scripts/vm-test-debs.sh           VM must be up: make vm-up; Ubuntu 26.04: make vm-up VM_RELEASE=26.04
#
# The packages are built with `make debs` of $LH_TREE (default: $CLONE_DIR): here when the VM runs this
# machine's release, otherwise in the VM (~/lh-build, kept so that the next build is short). It changes
# only the VM. Linux Hello from scripts/prototype/install.sh must not be installed there.
set -euo pipefail
source "$(dirname "$0")/../common.sh"
vm="$(dirname "$0")/vm.sh"
tree="${LH_TREE:-$CLONE_DIR}"
r() { bash "$vm" ssh "$@"; }
bash "$vm" status | grep -q '^running' || die "the VM is not running: make vm-up"
[[ -f "$tree/packaging/deb/build-debs.sh" ]] || die "$tree has no packages: set LH_TREE"
r '[ ! -e /usr/libexec/linuxhello/linuxhello-agent ] || dpkg -S /usr/libexec/linuxhello/linuxhello-agent >/dev/null 2>&1' \
  || die "the prototype is installed in the VM: run scripts/prototype/uninstall.sh there first"
fail=0
check() { if eval "$2" >/dev/null 2>&1; then echo "PASS $1"; else echo "FAIL $1"; fail=$((fail + 1)); fi; }

here="$(. /etc/os-release && echo "$VERSION_ID")"
there="$(r '. /etc/os-release && echo "$VERSION_ID"')"
r 'rm -rf ~/debs && mkdir ~/debs'
if [[ "$here" == "$there" ]]; then
  log "building the packages here"
  (cd "$tree" && make -s debs >/dev/null 2>&1) || die "make debs failed in $tree"
  tar -C "$tree/dist/deb" -c . | r 'tar -C ~/debs -x'
else
  log "the VM runs Ubuntu $there: building there"
  r 'sudo apt-get -o DPkg::Lock::Timeout=300 update -q >/dev/null 2>&1; sudo apt-get -o DPkg::Lock::Timeout=300 install -y -q rustup make jq dpkg-dev build-essential pkg-config clang libclang-dev libtss2-dev libpam0g-dev qt6-base-dev qt6-base-dev-tools qt6-declarative-dev git >/dev/null 2>&1'
  # With .git: the version of a package is the commit.
  git -C "$tree" bundle create - HEAD 2>/dev/null | r 'cat > ~/lh.bundle'
  r 'set -e; rm -rf ~/lh-src; git clone -q ~/lh.bundle ~/lh-src; cd ~/lh-src; 
     rustup toolchain install --profile minimal >/dev/null 2>&1 || rustup show active-toolchain; rustup target add x86_64-unknown-linux-musl >/dev/null 2>&1
     mkdir -p ~/lh-build/target ~/lh-build/plasma/target; ln -s ~/lh-build/target target; ln -s ~/lh-build/plasma/target plasma/target
     make -s debs > ~/debs.log 2>&1 || { tail -n 20 ~/debs.log; exit 1; }; cp dist/deb/*.deb ~/debs/' || die "the build in the VM failed"
fi

log "apt install"
before=$(r 'cat /etc/pam.d/* | sha256sum')
check "apt_installs_the_three_packages" 'r "sudo DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 install -y ~/debs/*.deb"'
check "the_agent_the_provider_and_the_helper_run" 'r "systemctl is-active linuxhello-agent linuxhello-tpm-provider linuxhello-ctap"'
check "each_runs_under_its_own_profile_in_enforce_mode" 'r "for s in agent tpm-provider ctap; do sudo grep -q \"linuxhello-\$s.*(enforce)\" /proc/\$(systemctl show -p MainPID --value linuxhello-\$s)/attr/current || exit 1; done"'
check "the_agent_made_its_key_at_the_first_start" 'r "sudo test -s /var/lib/linuxhello/agent-key.toml"' # linux-hello#741
check "installing_changes_no_pam_file" '[ "$(r "cat /etc/pam.d/* | sha256sum")" = "$before" ]'

log "using it"
r 'sudo tpm2_dictionarylockout --clear-lockout 2>/dev/null; sudo tpm2_dictionarylockout --setup-parameters --max-tries=100 --recovery-time=10 --lockout-recovery-time=10 2>/dev/null; id lhdeb >/dev/null 2>&1 || sudo useradd -m -s /bin/bash lhdeb; echo "lhdeb:account-pass" | sudo chpasswd; echo "lhdeb ALL=(ALL) ALL" | sudo tee /etc/sudoers.d/lhdeb >/dev/null'
said=$(r 'printf "246810\n246810\n" | sudo -u lhdeb linuxhello-ctl pin set' 2>&1 || true)
check "a_person_sets_a_pin" 'grep -q Done <<<"$said"'
said=$(r 'sudo linuxhello-pam enable sudo && linuxhello-pam status' 2>&1 || true)
check "linuxhello_pam_adds_sudo" 'grep -q "^sudo  *enabled" <<<"$said"'
# sudo asks Linux Hello only in a session at the machine, and ssh is remote (linux-hello#434); the key
# exists only for the person in front (ADR-0025). So the person signs in on a console of the VM.
r 'cat > ~/console-session.sh' < "$tree/scripts/ci/console-session.sh"
said=$(r 'bash -s' <<'REMOTE' 2>&1 || true
source ~/console-session.sh
console_start lhdeb
for _ in $(seq 25); do console_at_this_machine && echo "at this machine" && break; sleep 0.2; done
for _ in $(seq 25); do stat -c "key %U %a" /dev/hidraw* 2>/dev/null && break; sleep 0.2; done
for pin in 246810 999999; do
  printf '%s\n' "$pin" | console_run "timeout 60 sudo -S -k -p PASSWORD: id -u" | sed "s/^/$pin /"
done
REMOTE
)
sed 's/^/INFO /' <<<"$said"
check "the_attempts_run_in_a_session_at_this_machine" 'grep -qx "at this machine" <<<"$said"'
check "the_person_in_front_has_a_virtual_key_of_their_own" 'grep -qx "key lhdeb 600" <<<"$said"'
check "the_pin_unlocks_sudo" 'grep -qE "^246810 (.*:)?0$" <<<"$said"'
check "a_wrong_pin_does_not" 'grep -q "^999999 " <<<"$said" && ! grep -qE "^999999 (.*:)?0$" <<<"$said"'
check "the_uhid_device_belongs_to_the_helper" 'r "stat -c %G:%a /dev/uhid" | grep -qx "linuxhello-ctap:660"'

log "an upgrade, then removal"
check "installing_again_keeps_the_pin_and_the_services" 'r "sudo DEBIAN_FRONTEND=noninteractive apt-get install -y --reinstall ~/debs/*.deb && systemctl is-active linuxhello-agent linuxhello-ctap && sudo -u lhdeb linuxhello-ctl status" && r "sudo test -e /var/lib/linuxhello/users/\$(id -u lhdeb)"'
check "apt_removes_them" 'r "sudo DEBIAN_FRONTEND=noninteractive apt-get remove -y linuxhello linuxhello-passkeys libpam-linuxhello"'
check "sudo_is_as_it_was_before" '[ "$(r "cat /etc/pam.d/* | sha256sum")" = "$before" ]'
check "no_program_and_no_profile_is_left" 'r "[ ! -e /usr/libexec/linuxhello ] && [ -z \"\$(systemctl list-units --plain --no-legend \"linuxhello-*\")\" ] && ! sudo grep -q ^linuxhello- /sys/kernel/security/apparmor/profiles"'
check "the_pin_is_kept_until_a_purge" 'r "sudo test -d /var/lib/linuxhello/users"'
r 'sudo DEBIAN_FRONTEND=noninteractive apt-get purge -y linuxhello linuxhello-passkeys libpam-linuxhello >/dev/null 2>&1' || true
left=$(r 'sudo find / -xdev \( -iname "*linuxhello*" -o -iname "*LinuxHello*" \) -not -path "/home/*" -not -path "/proc/*" -not -path "/var/lib/apt/*" -not -path "/var/log/*" -not -path "/var/cache/*" 2>/dev/null' || true)
[[ -z "$left" ]] || sed 's/^/INFO left behind: /' <<<"$left"
check "a_purge_leaves_no_file_behind" '[ -z "$left" ]'
r 'sudo userdel -r lhdeb 2>/dev/null; sudo rm -rf /etc/sudoers.d/lhdeb ~/debs ~/lh-src ~/lh.bundle ~/debs.log ~/console-session.sh' || true
[[ "$fail" -eq 0 ]] && echo "ALL PASSED" || echo "$fail FAILED"
exit "$fail"
