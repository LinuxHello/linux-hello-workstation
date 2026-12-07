#!/usr/bin/env bash
# The PAM module in real sudo in the test VM: builds the Agent, the CLI, the TPM provider and the
# PAM module, copies them with the security files and the prototype installer into the VM, and
# runs scripts/ci/pam-sudo.sh of the linux-hello repository there (it installs with
# scripts/prototype/install.sh --no-build and drives sudo -S with a PIN, a wrong PIN, an empty
# answer and a stopped Agent).
#
#   scripts/vm-test-pam-sudo.sh                build, install, test (VM must be up: make vm-up)
#   scripts/vm-test-pam-sudo.sh pam-contexts   the same with scripts/ci/pam-contexts.sh: the login,
#                                              lock-screen and sudo stacks driven by pamtester
#   scripts/vm-test-pam-sudo.sh unlock-window  the same with scripts/ci/unlock-window.sh: the unlock
#                                              window in the TPM opened by the lock screen's PIN and
#                                              closed by a lock, a logout and the Agent's start; then
#                                              it reboots the VM and checks that the boot emptied it
#                                              (ADR-0029, linux-hello#502)
#
# Both run their attempts in a console login on the VM's tty5, because the module offers Linux Hello
# to sudo only in a session at the machine and ssh is remote (linux-hello#434).
#
# The provider and the PAM module link system libraries (TSS2, libpam), so they are built on this
# machine for the release of the VM, and the VM must run the same release (Ubuntu 26.04: export
# LH_VM_RELEASE=26.04 LH_VM_NAME=linux-hello-vm-2604 LH_VM_SSH_PORT=2223). It changes
# only the VM.
set -euo pipefail
source "$(dirname "$0")/../common.sh"

vm="$(dirname "$0")/vm.sh"
musl=x86_64-unknown-linux-musl
# The face helper (linux-hello#272), where the checkout has it: the installer of linux-hello from #480 on
# installs it, and refuses to go on without it.
face_pkg=; [[ -d "$CLONE_DIR/crates/linuxhello-face-helper" ]] && face_pkg="-p linuxhello-face-helper"
t=pam-sudo-test
check=${1:-pam-sudo}
[[ $check == pam-sudo || $check == pam-contexts || $check == unlock-window ]] || die "usage: scripts/vm-test-pam-sudo.sh [pam-sudo|pam-contexts|unlock-window]"

bash "$vm" status | grep -q '^running' || die "the VM is not running: make vm-up"
[[ -f "$CLONE_DIR/scripts/ci/$check.sh" ]] || die "$CLONE_DIR has no scripts/ci/$check.sh (CLONE_DIR=<a checkout with the PAM module>)"

log "building the Agent and the CLI (static), the provider and the PAM module (this release)"
(cd "$CLONE_DIR" \
  && cargo build --release --target "$musl" -p linuxhello-agent -p linuxhello-ctl $face_pkg \
  && cargo build --release -p linuxhello-tpm-provider -p pam-linuxhello) || die "build failed"

log "copying the files into the VM"
bash "$vm" ssh "rm -rf ~/$t && mkdir -p ~/$t/scripts/ci ~/$t/scripts/prototype ~/$t/security/{dbus,systemd,apparmor,polkit} ~/$t/plasma/autostart ~/$t/crates/pam-linuxhello/pam.d ~/$t/target/$musl/release ~/$t/target/release"
copy() { bash "$vm" ssh "cat > ~/$t/$2" < "$CLONE_DIR/$1"; }
copy "target/$musl/release/linuxhello-agent" "target/$musl/release/linuxhello-agent"
copy "target/$musl/release/linuxhello-ctl" "target/$musl/release/linuxhello-ctl"
[[ -n "$face_pkg" ]] && copy "target/$musl/release/linuxhello-face-helper" "target/$musl/release/linuxhello-face-helper"
copy target/release/linuxhello-tpm-provider target/release/linuxhello-tpm-provider
copy target/release/libpam_linuxhello.so target/release/libpam_linuxhello.so
for f in dbus/io.github.LinuxHello.Agent1.conf dbus/io.github.LinuxHello.Agent1.service \
         systemd/linuxhello-agent.service systemd/linuxhello-tpm-provider.service systemd/linuxhello.sysusers \
         apparmor/linuxhello-agent apparmor/linuxhello-tpm-provider polkit/50-linuxhello-agent.rules; do
  copy "security/$f" "security/$f"
done
# The reset action and the notification's autostart entry, where the checkout has them (the installer
# of linux-hello from #333 and #334 on installs both).
for f in security/polkit/io.github.LinuxHello.policy plasma/autostart/linuxhello-notify.desktop \
         security/apparmor/linuxhello-face-helper security/apparmor/linuxhello-face-enrol \
         security/systemd/linuxhello-face.socket security/systemd/linuxhello-face@.service \
         security/systemd/linuxhello-face-enrol.socket security/systemd/linuxhello-face-enrol@.service; do
  [[ -f "$CLONE_DIR/$f" ]] && copy "$f" "$f"
done
# The installer, everything it reads beside it (pam-insert.awk, lock-screen-pam.sh, the PAM files)
# and the check with the console helper it sources, where the checkout has one.
for f in "scripts/ci/$check.sh" scripts/ci/console-session.sh \
         $(cd "$CLONE_DIR" && ls scripts/prototype/* crates/pam-linuxhello/pam.d/* 2>/dev/null); do
  if [[ -f "$CLONE_DIR/$f" ]]; then copy "$f" "$f"; fi
done


log "installing and testing in the VM"
rc=0
bash "$vm" ssh "cd ~/$t && chmod +x target/$musl/release/* target/release/linuxhello-tpm-provider && LH_CONFINEMENT_INSTALL=yes bash scripts/ci/$check.sh" || rc=$?

# The unlock window must not survive a boot: the TPM empties it at its start-up, without the Agent.
if [[ $check == unlock-window ]]; then
  log "rebooting the VM with the window open"
  bash "$vm" ssh 'sudo systemctl reboot' || true
  sleep 5
  up=
  for _ in $(seq 90); do bash "$vm" ssh true 2>/dev/null && { up=1; break; }; sleep 2; done
  [[ -n "$up" ]] || die "the VM did not come back after the reboot"
  bash "$vm" ssh "cd ~/$t && LH_CONFINEMENT_INSTALL=yes bash scripts/ci/$check.sh reboot" || rc=$?
fi
exit "$rc"
