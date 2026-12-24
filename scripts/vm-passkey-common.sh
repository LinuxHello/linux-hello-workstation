#!/usr/bin/env bash
# What the checks of a passkey in the desktop VM share: Linux Hello is built, installed with every part a
# passkey needs, and a Plasma session of the user lh runs. Sourced by vm-test-passkey-window.sh and
# vm-test-passkey-browser.sh after they set $vm, $tree, $LH_VM_DIR and r(), and sourced vm-build.sh.
# It changes only the VM; passkey_put_back removes what it installed.
# shellcheck disable=SC2154 # the variables above come from the script that sources this

# Builds the programs into $work, which the caller may add files to; all of it goes to /tmp/lh649 in the VM.
passkey_build() {
  log "building Linux Hello"
  work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
  vm_build "$tree" "$work" linuxhello-agent linuxhello-ctap linuxhello-tpm-provider linuxhello-ctl linuxhello-kpxc-bridge
  mkdir "$work/prompt"
  cp "$tree"/plasma/linuxhello-prompt/qml/*.qml "$work/prompt/"
  cp "$tree"/plasma/linuxhello-prompt/linuxhello{-prompt.desktop,.svg} "$work/" 2>/dev/null || true # a tree from before #737
  cp -r "$tree/security" "$work/security"
}

passkey_install() {
  log "installing it in the VM"
  tar -C "$work" -cz . | r 'rm -rf /tmp/lh649; mkdir -p /tmp/lh649 && tar -C /tmp/lh649 -xz && chmod -R a+rX /tmp/lh649'
  r 'sudo bash -s' <<'REMOTE'
set -euo pipefail
cd /tmp/lh649
python3 -c 'import fido2' 2>/dev/null || { apt-get update -q >/dev/null; DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 install -y -q python3-fido2 >/dev/null; }
systemctl stop 'linuxhello-prompt@*' linuxhello-ctap linuxhello-agent linuxhello-tpm-provider 2>/dev/null || true
systemd-sysusers "$PWD/security/systemd/linuxhello.sysusers" # Ubuntu 24.04 wants the whole path
install -d /usr/libexec/linuxhello /usr/share/linuxhello/prompt /usr/lib/linuxhello
install -m 755 bin/linuxhello-{agent,ctap,tpm-provider,prompt,kpxc-bridge} /usr/libexec/linuxhello/
command -v keepassxc-cli >/dev/null || { apt-get update -q >/dev/null; DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 install -y -q --no-install-recommends keepassxc >/dev/null 2>&1; }
install -m 755 bin/linuxhello-ctl /usr/bin/
install -m 644 prompt/*.qml /usr/share/linuxhello/prompt/
[ ! -f linuxhello.svg ] || { install -D -m 644 linuxhello-prompt.desktop -t /usr/share/applications; install -D -m 644 linuxhello.svg -t /usr/share/icons/hicolor/scalable/apps; }
rm -rf /usr/lib/linuxhello/qml; cp -r qml /usr/lib/linuxhello/; chmod -R a+rX /usr/lib/linuxhello
install -m 644 security/dbus/*.conf /usr/share/dbus-1/system.d/
install -m 644 security/dbus/*.service /usr/share/dbus-1/system-services/
install -m 644 security/polkit/*.rules /etc/polkit-1/rules.d/
# Ubuntu 24.04's polkit cannot name the caller's unit; it has rules of its own (linux-hello#666).
if [ "$(. /etc/os-release && echo "$ID $VERSION_ID")" = "ubuntu 24.04" ]; then install -m 644 security/polkit/ubuntu-24.04/*.rules /etc/polkit-1/rules.d/; fi
install -m 644 security/polkit/*.policy /usr/share/polkit-1/actions/
install -m 644 security/udev/*.rules /etc/udev/rules.d/
install -m 644 security/systemd/linuxhello-{agent,ctap,tpm-provider}.service security/systemd/linuxhello-prompt@.service security/systemd/linuxhello-kpxc-bridge@.* /usr/lib/systemd/system/
install -m 644 security/apparmor/linuxhello-{agent,ctap,tpm-provider,prompt,kpxc-bridge} /etc/apparmor.d/
apparmor_parser -r -K /etc/apparmor.d/linuxhello-{agent,ctap,tpm-provider,prompt,kpxc-bridge}
modprobe uhid; udevadm control --reload; udevadm trigger --subsystem-match=misc --action=add; udevadm settle
systemctl reload dbus; systemctl restart polkit; systemctl daemon-reload; systemctl reset-failed
# A throwaway software TPM that allows many wrong tries, and no PIN from an earlier run.
tpm2_dictionarylockout --clear-lockout; tpm2_dictionarylockout --setup-parameters --max-tries=100 --recovery-time=10 --lockout-recovery-time=10
rm -rf /var/lib/linuxhello/users /var/lib/linuxhello/pinlock.toml /tmp/lh649-credential /home/lh/.local/share/linuxhello /etc/linuxhello/policy.d/90-lh711.toml
systemctl start linuxhello-tpm-provider; sleep 2
systemctl start linuxhello-agent; sleep 1; systemctl start linuxhello-ctap
REMOTE
}

passkey_session() {
  if ! r 'pgrep -u lh -x kwin_wayland' >/dev/null; then
    log "a Plasma session for lh"
    r 'bash -s' <<'REMOTE'
# Ubuntu 24.04 names the Wayland session of Plasma 5 plasmawayland.
ex=$(cat /usr/share/wayland-sessions/plasma{,wayland}.desktop 2>/dev/null | grep -m1 -E '^Exec=' | cut -d= -f2-)
[ -f /etc/greetd/config.toml.lh649 ] || sudo cp /etc/greetd/config.toml /etc/greetd/config.toml.lh649
printf '\n[initial_session]\ncommand = "env XDG_SESSION_TYPE=wayland XDG_SESSION_DESKTOP=KDE XDG_CURRENT_DESKTOP=KDE %s"\nuser = "lh"\n' "$ex" | sudo tee -a /etc/greetd/config.toml >/dev/null
sudo systemd-run --quiet --collect --unit=lh649-login sh -c "systemctl stop greetd; loginctl terminate-user lh; sleep 8; rm -f /run/greetd.run; systemctl restart greetd"
REMOTE
    for _ in $(seq 30); do sleep 2; r 'pgrep -u lh -x plasmashell' >/dev/null 2>&1 && break; done
    r 'pgrep -u lh -x kwin_wayland' >/dev/null || die "no Plasma session"
    sleep 5
  fi
}

# Types keys on the VM's keyboard, by QEMU's names for them.
keys() {
  python3 - "$LH_VM_DIR/monitor.sock" "$@" <<'PY'
import socket, sys, time
s = socket.socket(socket.AF_UNIX); s.connect(sys.argv[1]); time.sleep(0.2); s.recv(4096)
for key in sys.argv[2:]: s.sendall(f"sendkey {key}\n".encode()); time.sleep(0.15)
time.sleep(0.5)
PY
}

# Turns the screen on and unlocks the session.
passkey_wake() {
  keys shift # a screen that went dark for being idle is on again
  # Plasma locks a session that was idle, and a locked session has no virtual key (ADR-0025).
  r 'sudo loginctl unlock-sessions; for _ in $(seq 20); do pgrep -u lh -f kscreenlocker_greet >/dev/null || break; sleep 0.5; done; sleep 1'
}

passkey_put_back() {
  r 'sudo bash -s' <<'REMOTE' || true
systemctl stop 'linuxhello-prompt@*' 'linuxhello-kpxc-bridge@*' linuxhello-ctap linuxhello-agent linuxhello-tpm-provider
rm -rf /etc/linuxhello/policy.d/90-lh711.toml /home/lh/.local/share/linuxhello
apparmor_parser -R /etc/apparmor.d/linuxhello-prompt; apparmor_parser -R /etc/apparmor.d/linuxhello-ctap
rm -rf /etc/apparmor.d/linuxhello-{prompt,ctap} /usr/lib/systemd/system/linuxhello-{ctap.service,prompt@.service} /usr/libexec/linuxhello/linuxhello-{ctap,prompt} /usr/share/linuxhello/prompt /usr/share/applications/linuxhello-prompt.desktop /usr/share/icons/hicolor/scalable/apps/linuxhello.svg /usr/lib/linuxhello/qml /etc/polkit-1/rules.d/51-linuxhello-prompt.rules /etc/udev/rules.d/7[012]-linuxhello-*.rules
rm -f /etc/linuxhello/policy.d/99-lh157.toml
rm -rf /var/lib/linuxhello/users /var/lib/linuxhello/pinlock.toml /tmp/lh649 /tmp/lh649-*
[ -f /etc/greetd/config.toml.lh649 ] && mv /etc/greetd/config.toml.lh649 /etc/greetd/config.toml
udevadm control --reload; udevadm trigger --subsystem-match=misc --action=add; systemctl daemon-reload; systemctl restart polkit
REMOTE
}
