#!/usr/bin/env bash
# The checks are strings run by eval, which shellcheck does not read.
# shellcheck disable=SC2016,SC2034,SC2329
# A passkey in real browsers, in the desktop VM: Firefox and Chromium as Ubuntu ships them (Snaps) and,
# with LH_BROWSERS="... chrome", Chrome from Google. The browser opens a small website in the VM
# (scripts/vm-passkey-site.py), finds Linux Hello's virtual security key, and the person types the PIN
# into the real prompt window: for a passkey in the TPM and for a portable one in the person's KeePassXC
# file. The website checks each answer as a real one does, the signature
# included. Prints PASS or FAIL per check.
#
#   export LH_VM_NAME=linux-hello-vm-2604-desktop LH_VM_RELEASE=26.04 LH_VM_SSH_PORT=2224
#   scripts/vm.sh up && scripts/vm-test-passkey-browser.sh [DIR]   screenshots go to DIR
#   LH_BROWSERS=firefox scripts/vm-test-passkey-browser.sh         one browser only
#
# Run it directly: `make` points at the VM without a desktop. $LH_TREE is the linux-hello tree to test
# (default: $CLONE_DIR). It changes only the VM: it installs the browsers (several hundred MB on the
# first run) and Linux Hello, sets a PIN for lh, and removes everything but the browsers again.
set -euo pipefail
source "$(dirname "$0")/../common.sh"
source "$(dirname "$0")/vm-config.sh"
: "${LH_VM_DIR:=$LH_VM_ROOT/${LH_VM_NAME:-linux-hello-vm}}"
vm="$(dirname "$0")/vm.sh"
scripts="$(cd "$(dirname "$0")" && pwd)"
out="${1:-browser-shots}"
tree="${LH_TREE:-${CLONE_DIR:-$(dirname "$0")/../../linux-hello}}"
mkdir -p "$out"
bash "$vm" status | grep -q '^running' || die "the VM is not running: scripts/vm.sh up"
r() { bash "$vm" ssh "$@"; }
source "$scripts/vm-build.sh"
source "$scripts/vm-passkey-common.sh"
fail=0
check() { if eval "$2" >/dev/null 2>&1; then echo "PASS $1"; else echo "FAIL $1"; fail=$((fail + 1)); fi; }

passkey_build
cp "$scripts/vm-passkey-site.py" "$work/site.py"
passkey_install
log "the browsers"
for b in ${LH_BROWSERS:-firefox chromium}; do
  case "$b" in
    firefox|chromium) r "snap list $b >/dev/null 2>&1 || sudo snap install $b >/dev/null 2>&1; snap list $b | awk 'NR==2{print \"INFO $b\", \$2, \"(snap)\"}'" ;;
    chrome) r 'command -v google-chrome >/dev/null || { d=$(mktemp -d) && curl -fsSL --proto "=https" --tlsv1.2 -o "$d/chrome.deb" https://dl.google.com/linux/direct/google-chrome-stable_current_amd64.deb && sudo apt-get install -y -qq "$d/chrome.deb" >/dev/null 2>&1; rm -rf "$d"; }; echo "INFO $(google-chrome --version)"' ;;
    *) die "unknown browser: $b (firefox, chromium, chrome)" ;;
  esac
done
passkey_session
U=linuxhello-prompt@1000.service
since=$(r 'date "+%F %T"')
passkey_wake
session='export XDG_RUNTIME_DIR=/run/user/1000 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus;'
r 'printf "246810\n246810\n" | linuxhello-ctl pin set' | grep -q Done || die "no PIN was set"
r "$session systemctl --user reset-failed 2>/dev/null; systemctl --user stop lh-site lh-browser 2>/dev/null; rm -f /tmp/lh649-answers; systemd-run --user --quiet --collect --unit=lh-site -p StandardOutput=append:/tmp/lh649-answers python3 /tmp/lh649/site.py"

# Opens the website in $browser at one step, waits for the window and four seconds more, because Chromium
# opens a box of its own up to two seconds after it (linux-hello#735), takes a screenshot, types the keys, and
# leaves the website's verdict in $answer and whether the window ran in $window. Each step is a new start of
# the browser with a new profile, so nothing but the passkey is carried over.
browser='' answer='' window='' keep_open='' again=''
visit() { # make|signin|any, screenshot name, keys...
  local step=$1 shot=$2 url run; shift 2
  url="http://localhost:8649/?step=$step"
  case "$browser" in
    firefox) run="p=\$(mktemp -d -p ~/snap/firefox/common lh-XXXX) && exec snap run firefox --no-remote --profile \$p --new-window '$url'" ;;
    chromium) run="p=\$(mktemp -d -p ~/snap/chromium/common lh-XXXX) && exec snap run chromium --user-data-dir=\$p --ozone-platform=wayland --no-first-run --no-default-browser-check --password-store=basic '$url'" ;;
    chrome) run="p=\$(mktemp -d) && exec google-chrome --user-data-dir=\$p --ozone-platform=wayland --no-first-run --no-default-browser-check --password-store=basic '$url'" ;;
  esac
  r "$session mkdir -p ~/snap/firefox/common ~/snap/chromium/common; : > /tmp/lh649-answers; systemd-run --user --quiet --collect --unit=lh-browser -E WAYLAND_DISPLAY=wayland-0 -E XDG_SESSION_TYPE=wayland -E MOZ_ENABLE_WAYLAND=1 bash -c $(printf '%q' "$run")"
  window=$(r "for _ in \$(seq 150); do systemctl is-active --quiet $U && break; [ -s /tmp/lh649-answers ] && break; sleep 0.2; done; systemctl is-active $U; sleep 4" || true)
  bash "$vm" screenshot "$out/$browser-$shot.png" >/dev/null
  if [[ -n "$keep_open" ]]; then return 0; fi
  if [[ "$window" = active ]]; then keys "$@"; fi
  # Chromium asks once more whether to use the account that the key named.
  if [[ "$step" != make ]] && [[ "$browser" != firefox ]]; then sleep 2; bash "$vm" screenshot "$out/$browser-$shot-asks.png" >/dev/null; [ "$step" != any ] || keys ret; fi
  answer=$(r 'for _ in $(seq 50); do [ -s /tmp/lh649-answers ] && break; sleep 0.2; done; cat /tmp/lh649-answers 2>/dev/null' | python3 -c 'import json,sys
for line in sys.stdin:
    said = json.loads(line)
    print(said["result"] + (": " + said["why"] if said["why"] else ""))' || true)
  again=$(r "if systemctl is-active --quiet $U; then echo yes; else echo no; fi" || true)
  bash "$vm" screenshot "$out/$browser-$shot-after.png" >/dev/null
  r "$session systemctl --user stop lh-browser 2>/dev/null; rm -rf ~/snap/firefox/common/lh-* ~/snap/chromium/common/lh-*; sudo systemctl stop $U" || true
  echo "INFO $browser $step: window $window, the website says: ${answer:-nothing}"
}

for browser in ${LH_BROWSERS:-firefox chromium}; do
  log "$browser"
  visit make 1-make 2 4 6 8 1 0 ret
  check "${browser}_makes_a_passkey_and_the_website_accepts_it" '[ "$window" = active ] && [ "$answer" = made ]'
  visit signin 2-signin 2 4 6 8 1 0 ret
  check "${browser}_signs_in_and_the_signature_verifies" '[ "$window" = active ] && [ "$answer" = signed ]'
  visit any 3-any 2 4 6 8 1 0 ret
  check "${browser}_signs_in_without_naming_the_passkey_and_learns_the_account" '[ "$window" = active ] && [ "$answer" = signed ]'
  visit signin 4-wrong-pin 9 9 9 9 9 9 ret
  check "${browser}_gets_nothing_for_a_wrong_pin" '[ "$window" = active ] && [ "$answer" != signed ]'
  visit signin 5-refuse esc
  check "${browser}_gets_nothing_when_the_person_refuses" '[ "$window" = active ] && [ "$answer" != signed ]'
  # linux-hello#738: Firefox sends a refused request again.
  check "after_a_refusal_in_${browser}_the_window_stays_away" '[ "$again" = no ]'
done

# linux-hello#736: a browser that quits sends no cancel. Its request must end, or the key stays busy.
log "a browser that is closed while its request waits"
quits() { r "$session systemctl --user stop lh-browser; for _ in \$(seq 50); do systemctl is-active --quiet $U || exit 0; sleep 0.1; done; exit 1"; }
for browser in ${LH_BROWSERS:-firefox chromium}; do
  ended=no; keep_open=yes; visit signin 6-quits; keep_open=
  if quits; then ended=yes; fi
  r "$session sudo systemctl stop $U; rm -rf ~/snap/firefox/common/lh-* ~/snap/chromium/common/lh-*" || true
  check "a_closed_${browser}_ends_its_request" '[ "$window" = active ] && [ "$ended" = yes ]'
done

log "a portable passkey, in the person's KeePassXC file"
r 'sudo bash -s' <<'REMOTE'
install -d -m 755 /etc/linuxhello /etc/linuxhello/policy.d
printf '[rp_class.portable]\nmatch = ["localhost"]\nprovider = "keepassxc"\n' > /etc/linuxhello/policy.d/90-lh711.toml
chmod 644 /etc/linuxhello/policy.d/90-lh711.toml
REMOTE
check "the_person_sets_up_the_file" 'r "printf \"246810\nlong pass phrase\nlong pass phrase\n\" | linuxhello-ctl passkey-file" | grep -q "Done\."'
for browser in ${LH_BROWSERS:-firefox chromium}; do
  visit make 7-portable-make 2 4 6 8 1 0 ret
  check "${browser}_makes_a_portable_passkey" '[ "$window" = active ] && [ "$answer" = made ]'
  sleep 2 # the Agent renews its list of the file on its own time
  visit signin 8-portable-signin 2 4 6 8 1 0 ret
  check "${browser}_signs_in_with_it_and_the_signature_verifies" '[ "$window" = active ] && [ "$answer" = signed ]'
done
check "keepassxc_finds_them_in_the_file" 'r "echo long pass phrase | keepassxc-cli ls -q .local/share/linuxhello/passkeys.kdbx" | grep -q localhost'

denied=$(r "sudo journalctl --since '$since' -o cat --no-pager | grep 'apparmor=\"DENIED\"' | grep linuxhello" || true)
[[ -z "$denied" ]] || sed -E 's/.*(apparmor="DENIED")/INFO \1/; s/ pid=.* label=/ label=/' <<<"$denied" | sort | uniq -c | head
check "no_profile_of_linux_hello_denies_anything" '[ -z "$denied" ]'
r "sudo journalctl --since '$since' -o cat --no-pager -u linuxhello-agent -u linuxhello-ctap -u $U | tail -20" | sed 's/^/INFO log: /'

log "put the VM back"
r "$session systemctl --user stop lh-site lh-browser 2>/dev/null; rm -f /tmp/lh649-answers" || true
[[ -n "${LH_KEEP:-}" ]] || passkey_put_back
[[ "$fail" -eq 0 ]] && echo "ALL PASSED" || echo "$fail FAILED"
exit "$fail"
