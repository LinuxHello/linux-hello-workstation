#!/usr/bin/env bash
# The checks are strings run by eval, which shellcheck does not read, so it cannot see their uses.
# shellcheck disable=SC2016,SC2034
# Spike 0343 in the desktop VM: can a Plasma shell package of Linux Hello's own, holding only a
# lock screen (scripts/spike-0343/), give KDE's lock screen Linux Hello's live method tiles and
# unlock with the PIN, without changing KDE's code, and what does choosing it do to the desktop?
# The package's LockScreen.qml loads KDE's own lock screen whole and lays the Auth Prompt, fed by
# the Agent Link, over it. Each state is shown on the VM's screen, typed through QEMU's monitor
# as a person would, saved as a screenshot, and checked in the lock screen's log. Prints PASS or
# FAIL per check.
#
#   scripts/vm-test-lock-screen-shell.sh [DIR]   screenshots go to DIR (default ./lock-shots)
#
# Needs the desktop VM (scripts/vm-desktop.sh) with a copy of linux-hello's main in ~/linux-hello
# (CLONE_DIR=<a main checkout> scripts/vm.sh sync) and Linux Hello installed for the lock screen
# (in the VM: scripts/prototype/install.sh --no-build --lock-screen). The desktop user lh gets a
# fresh PIN, 246810. It changes only the VM, and puts back what it changed: the KWin unit's
# drop-in, greetd's configuration, plasmashellrc and the files it installed.
set -euo pipefail
source "$(dirname "$0")/../common.sh"
vm="$(dirname "$0")/vm.sh"
here="$(dirname "$0")/spike-0343"
out="${1:-lock-shots}"
pin=246810
mkdir -p "$out"
bash "$vm" status | grep -q '^running' || die "the VM is not running: scripts/vm.sh up"
[[ -S "$LH_VM_DIR/monitor.sock" ]] || die "no QEMU monitor socket in $LH_VM_DIR"

fail=0
check() { if eval "$2" >/dev/null 2>&1; then echo "PASS $1"; else echo "FAIL $1"; fail=$((fail + 1)); fi; }
shot() { bash "$vm" screenshot "$out/$1" >/dev/null; }

# Types keys on the VM's keyboard through QEMU's monitor, as a person at the machine would; the
# lock screen gets them like any other key press.
keys() {
  python3 - "$LH_VM_DIR/monitor.sock" "$@" <<'PY'
import socket, sys, time
s = socket.socket(socket.AF_UNIX); s.connect(sys.argv[1]); time.sleep(0.2); s.recv(4096)
for key in sys.argv[2:]:
    s.sendall(f"sendkey {key}\n".encode()); time.sleep(0.15)
PY
}
type_pin() { local k=() i; for ((i = 0; i < ${#1}; i++)); do k+=("${1:i:1}"); done; keys ctrl-a backspace "${k[@]}" ret; }

# What the lock screen wrote to the journal since the given time ("lh-spike: ..." lines).
greeter_log() { bash "$vm" ssh "sudo journalctl --since '$1' --no-pager -o cat | grep 'lh-spike:'" 2>/dev/null || true; }
now() { bash "$vm" ssh 'date "+%F %T"' 2>/dev/null; }
locked() { bash "$vm" ssh 'pgrep -u lh -f "^/usr/lib/.*/libexec/kscreenlocker_greet" >/dev/null'; }
lock() { bash "$vm" ssh 'DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus busctl --user call org.freedesktop.ScreenSaver /ScreenSaver org.freedesktop.ScreenSaver Lock' >/dev/null; }

log "installing the spike's shell package, the Agent Link and the Auth Prompt in the VM"
tar -C "$here" -cf - io.github.LinuxHello.lockscreen | bash "$vm" ssh 'rm -rf ~/.local/share/plasma/shells/io.github.LinuxHello.lockscreen && mkdir -p ~/.local/share/plasma/shells && tar -C ~/.local/share/plasma/shells -xf -'
bash "$vm" ssh "bash -s" <<'REMOTE'
set -e
cd ~/linux-hello
module=$(QMAKE=/usr/lib/qt6/bin/qmake bash plasma/linuxhello-plasma/build-plugin.sh | tail -1)
# KDE's lock screen finds QML modules only through Qt's own import path: nothing sets
# QML_IMPORT_PATH for it.
qml=$(/usr/lib/qt6/bin/qtpaths --query QT_INSTALL_QML)/io/github/LinuxHello
sudo install -D -m644 -t "$qml/AgentLink" "$module"/*
sudo install -D -m644 -t "$qml/AuthPrompt" plasma/auth-prompt/io/github/LinuxHello/AuthPrompt/*
REMOTE

log "a fresh PIN for lh, and no lockout of an earlier run"
bash "$vm" ssh "bash -s" <<REMOTE
set -e
sudo systemctl stop linuxhello-agent
sudo rm -rf /var/lib/linuxhello/users/1000 /var/lib/linuxhello/pinlock.toml
sudo tpm2_dictionarylockout -c >/dev/null 2>&1 || true
sudo systemctl start linuxhello-agent; sleep 1
printf "%s\n%s\n" $pin $pin | linuxhello-ctl pin set | grep -q "Done\.$"
REMOTE

log "the choice through plasmashellrc, which plasmashell reads too"
bash "$vm" ssh "bash -s" <<'REMOTE'
set -e
export XDG_RUNTIME_DIR=/run/user/1000
cp ~/.config/plasmashellrc ~/.config/plasmashellrc.lh-spike-0343
kwriteconfig6 --file plasmashellrc --group Shell --key ShellPackage io.github.LinuxHello.lockscreen
systemctl --user restart plasma-plasmashell; sleep 12
REMOTE
shot 01-plasmashellrc-desktop.png
check "choosing_it_in_plasmashellrc_gives_plasmashell_a_new_empty_layout" \
  'bash "$vm" ssh "test -f ~/.config/plasma-io.github.LinuxHello.lockscreen-appletsrc"'
bash "$vm" ssh 'export XDG_RUNTIME_DIR=/run/user/1000; mv ~/.config/plasmashellrc.lh-spike-0343 ~/.config/plasmashellrc; rm -f ~/.config/plasma-io.github.LinuxHello.lockscreen-appletsrc; systemctl --user restart plasma-plasmashell; sleep 10'

log "the choice through PLASMA_DEFAULT_SHELL in KWin's environment only, and a new Plasma session"
bash "$vm" ssh "bash -s" <<'REMOTE'
set -e
d=~/.config/systemd/user/plasma-kwin_wayland.service.d
mkdir -p "$d"
printf '[Service]\nEnvironment=PLASMA_DEFAULT_SHELL=io.github.LinuxHello.lockscreen\n' > "$d/lh-spike-0343.conf"
XDG_RUNTIME_DIR=/run/user/1000 systemctl --user daemon-reload
kwriteconfig6 --file kscreenlockerrc --group Daemon --key Autolock false
sudo cp /etc/greetd/config.toml /etc/greetd/config.toml.lh-spike-0343
ex=$(grep -E '^Exec=' /usr/share/wayland-sessions/plasma.desktop | cut -d= -f2-)
sudo tee -a /etc/greetd/config.toml >/dev/null <<TOML

[initial_session]
command = "env XDG_SESSION_TYPE=wayland XDG_SESSION_DESKTOP=KDE XDG_CURRENT_DESKTOP=KDE $ex"
user = "lh"
TOML
# End the desktop session (not this ssh one) and its Plasma services, which the user's service
# manager would otherwise keep running into the next session.
for s in $(loginctl list-sessions --no-legend | awk '$3 == "lh" && $4 == "seat0" {print $1}'); do
  sudo loginctl terminate-session "$s"
done
sudo pkill -u lh -x plasmashell || true; sudo pkill -u lh -x kwin_wayland || true; sleep 3
# greetd runs initial_session once per start. A start right after the old session ended sometimes
# ends at once (the session opens and closes within a second), so try again until KWin runs.
for try in 1 2 3; do
  sudo rm -f /run/greetd.run
  sudo systemctl restart greetd; sleep 30
  pgrep -u lh -x kwin_wayland >/dev/null && break
  echo "no Plasma session after greetd start $try"
done
REMOTE
shot 02-desktop.png
check "kwin_has_the_variable_and_plasmashell_has_not" \
  'bash "$vm" ssh "sudo grep -qz ^PLASMA_DEFAULT_SHELL= /proc/\$(pgrep -u lh -x kwin_wayland | head -1)/environ && ! sudo grep -qz ^PLASMA_DEFAULT_SHELL= /proc/\$(pgrep -u lh -x plasmashell | head -1)/environ"'
check "the_desktop_keeps_its_own_layout" \
  'bash "$vm" ssh "test ! -e ~/.config/plasma-io.github.LinuxHello.lockscreen-appletsrc"'

log "lock, and look before any key is pressed"
t=$(now); lock; sleep 8
shot 03-locked-no-input.png
l=$(greeter_log "$t")
check "the_lock_screen_comes_from_linux_hellos_package" 'grep -q "LockScreen.qml of io.github.LinuxHello.lockscreen loaded" <<<"$l"'
check "the_tiles_are_live_before_any_input" 'grep -q "state .*\"active\":\[[^]]*\"pin\"" <<<"$l"'

log "the right PIN"
type_pin "$pin"; sleep 2; shot 04-right-pin.png; sleep 4
l=$(greeter_log "$t")
check "the_right_pin_unlocks" '! locked && grep -q "lh-spike: succeeded" <<<"$l"'

log "a wrong PIN"
t=$(now); lock; sleep 8
type_pin 135792; sleep 4; shot 05-wrong-pin.png
l=$(greeter_log "$t")
check "a_wrong_pin_shows_on_the_pin_tile_and_does_not_unlock" 'locked && grep -q "\"pin\":\"\(wrong\|locked\)\"" <<<"$l"'
# The VM's software TPM allows few wrong tries, so the Agent locks the PIN at once. Clear it and
# restart the Agent: the attempt in progress ends, and the lock screen starts a new one.
bash "$vm" ssh 'sudo rm -f /var/lib/linuxhello/pinlock.toml; sudo tpm2_dictionarylockout -c >/dev/null 2>&1 || true; sudo systemctl restart linuxhello-agent'
sleep 8; type_pin "$pin"; sleep 5
check "the_right_pin_unlocks_after_a_wrong_one" '! locked'

log "putting the VM back"
bash "$vm" ssh "bash -s" <<'REMOTE'
rm -f ~/.config/systemd/user/plasma-kwin_wayland.service.d/lh-spike-0343.conf
XDG_RUNTIME_DIR=/run/user/1000 systemctl --user daemon-reload
sudo mv /etc/greetd/config.toml.lh-spike-0343 /etc/greetd/config.toml
sudo rm -rf "$(/usr/lib/qt6/bin/qtpaths --query QT_INSTALL_QML)/io/github/LinuxHello" ~/.local/share/plasma/shells/io.github.LinuxHello.lockscreen
REMOTE
log "screenshots in $out (the Plasma session keeps running until the VM restarts)"
echo "failed: $fail"
[ "$fail" -eq 0 ]
