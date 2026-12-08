#!/usr/bin/env bash
# Runs inside the test VM as root (started by scripts/vm-test-realsites.sh). Spike linux-hello#118: the
# virtual CTAP authenticator of spikes 0094 and 0120 against real relying parties, in the browsers people
# install. Reuses spike 0120's authenticator (lhctap2.py, sensor mode), its prompt stub and its simulated
# person (lhuser.py touch). Prints INFO lines with what each browser did on each site.
#   remote-0118.sh setup              install or update the browsers and the driver
#   remote-0118.sh run BROWSER SITE [ATTACHMENT]   one run
#   remote-0118.sh all                every browser on every site, and webauthn.io with platform attachment
set +e
exec 2> >(grep -v "^Terminated$" >&2)
H=/home/lh/spike120
S=/home/lh/spike118
PY=/home/lh/pw/bin/python
EV=/var/lib/lhctap2/events.jsonl
export DEBIAN_FRONTEND=noninteractive
info() { echo "INFO $*"; }
cat > /usr/local/bin/aslh <<'WRAP'
#!/bin/sh
exec sudo -u lh -H env DISPLAY=:99 PLAYWRIGHT_BROWSERS_PATH=/opt/pw-browsers XDG_RUNTIME_DIR=/run/user/$(id -u lh) DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$(id -u lh)/bus "$@"
WRAP
chmod +x /usr/local/bin/aslh
mark() { N0=$(wc -l < $EV); }
evq() { tail -n +$((N0 + 1)) $EV | python3 -c "import sys,json; es=[json.loads(l) for l in sys.stdin]; print(sum(1 for e in es if $1))"; }

base() {   # what spike 0120's provisioning gives, without its Playwright browsers
  need=""; for p in fido2-tools xdotool python3-tk x11-utils imagemagick python3-venv xvfb flatpak; do dpkg -s $p >/dev/null 2>&1 || need="$need $p"; done
  [[ -n "$need" ]] && { info "installing:$need"; apt-get update -qq >/dev/null 2>&1; apt-get install -y -qq $need >/dev/null 2>&1; }
  [[ -x $PY ]] || sudo -u lh python3 -m venv /home/lh/pw
  $PY -c "import playwright, fido2, selenium" 2>/dev/null || sudo -u lh /home/lh/pw/bin/pip install -q -U playwright fido2 selenium
  modprobe uhid 2>/dev/null
  install -D -m755 $H/lh-prompt-stub /usr/local/libexec/linuxhello/lh-prompt-stub
  cp $H/lh-prompt-stub.apparmor /etc/apparmor.d/lh-prompt-stub && apparmor_parser -r /etc/apparmor.d/lh-prompt-stub
  loginctl enable-linger lh 2>/dev/null; systemctl start user@$(id -u lh).service 2>/dev/null
  pgrep -x Xvfb >/dev/null || aslh bash -c 'nohup Xvfb :99 -screen 0 1280x800x24 >"$HOME/xvfb.log" 2>&1 &'
  sleep 1
}

setup() {
  base
  # Chrome stable: the .deb from Google, then its own apt source keeps it current.
  command -v google-chrome >/dev/null || { d=$(mktemp -d) && curl -fsSL --proto '=https' --tlsv1.2 -o "$d/chrome.deb" https://dl.google.com/linux/direct/google-chrome-stable_current_amd64.deb && apt-get install -y -qq "$d/chrome.deb" >/dev/null 2>&1; rm -rf "$d"; }
  apt-get update -qq >/dev/null 2>&1; apt-get install -y -qq --only-upgrade google-chrome-stable >/dev/null 2>&1
  snap list chromium >/dev/null 2>&1 || snap install chromium >/dev/null 2>&1
  snap list firefox >/dev/null 2>&1 || snap install firefox >/dev/null 2>&1
  snap refresh chromium firefox >/dev/null 2>&1
  flatpak remote-add --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo
  flatpak list --app | grep -q org.chromium.Chromium || flatpak install -y --noninteractive flathub org.chromium.Chromium >/dev/null 2>&1
  flatpak update -y --noninteractive >/dev/null 2>&1
  versions
}

versions() {
  info "environment: $(. /etc/os-release; echo $PRETTY_NAME), kernel $(uname -r), swtpm TPM (software)"
  info "browsers: $(google-chrome --version); chromium snap $(snap list chromium | awk 'NR==2{print $2, "rev", $3}'); firefox snap $(snap list firefox | awk 'NR==2{print $2, "rev", $3}'); chromium flatpak $(flatpak info org.chromium.Chromium 2>/dev/null | awk '/Version:/{print $2}')"
  info "u2f-devices connected: chromium $(snap connections chromium | grep -c ':u2f-devices'), firefox $(snap connections firefox | grep -c ':u2f-devices'); flatpak chromium devices: $(flatpak info --show-permissions org.chromium.Chromium 2>/dev/null | grep -m1 '^devices=')"
  info "driver: playwright $($PY -c 'import importlib.metadata as m; print(m.version("playwright"))'), selenium $($PY -c 'import importlib.metadata as m; print(m.version("selenium"))')"
}

daemon() {   # spike 0120's authenticator in sensor mode, and the person who touches the sensor
  pkill -f "[l]hctap2.py" 2>/dev/null; pkill -f "[l]h-prompt-stub" 2>/dev/null; pkill -f "[l]huser.py" 2>/dev/null; sleep 1
  rm -rf /var/lib/lhctap2; mkdir -p /var/lib/lhctap2; tpm2_dictionarylockout --clear-lockout >/dev/null 2>&1
  ( cd $H && env -i PATH=/usr/bin:/bin LH_PIN=123456 LH_MODE=sensor LH_GESTURE_TIMEOUT=20 "LH_PROMPT_LABEL=lh-prompt-stub (enforce)" nohup python3 lhctap2.py > /var/lib/lhctap2/daemon.log 2>&1 & )
  for _ in $(seq 40); do fido2-token -L 2>/dev/null | grep -qi "product=0xf1d0" && break; sleep 0.5; done
  # Only the virtual authenticator's node, and only for lh, who runs the browsers.
  for n in $(fido2-token -L 2>/dev/null | grep -i "product=0xf1d0" | cut -d: -f1); do chown lh "$n"; chmod 600 "$n"; done
  aslh bash -c "cd $H && nohup python3 lhuser.py touch 123456 >\$HOME/user-118.log 2>&1 &"; sleep 1; mark
}

run1() {   # run1 BROWSER SITE [ATTACHMENT]
  local b=$1 s=$2 a=${3:-all} out
  pkill -f "/opt/google/chrome/chrome|snap/chromium|snap/firefox|org.chromium.Chromium|geckodriver" 2>/dev/null; sleep 1
  daemon
  out=$(timeout 180 aslh $PY $S/sites118.py "$b" "$s" "lh-spike-118" "$a" 2>&1)
  echo "$out" | grep -E '^STEP|Error|Traceback' | while read -r l; do info "$b $s attach=$a :: $l"; done
  info "$b $s attach=$a :: authenticator: requests=$(evq 'e["ev"]=="request"') ($(tail -n +$((N0+1)) $EV | python3 -c "import sys,json; print(','.join(sorted(set(e.get('cmd','?') for e in map(json.loads, sys.stdin) if e['ev']=='request'))))")) prompts=$(evq 'e["ev"]=="gesture"') signatures=$(evq 'e["ev"]=="signed"') refused=$(evq 'e["ev"]=="refused"') rp=$(tail -n +$((N0+1)) $EV | python3 -c "import sys,json; print(','.join(sorted(set(str(e.get('rp')) for e in map(json.loads, sys.stdin) if e.get('rp')))))")"
}

case "${1:-all}" in
  setup) setup ;;
  run) base; run1 "$2" "$3" "$4" ;;
  all) base; versions
       for b in chrome chromium-snap chromium-flatpak firefox-snap; do
         for s in webauthn.io webauthn.me yubico; do run1 $b $s; done
         run1 $b webauthn.io platform
       done ;;
esac
pkill -f "/opt/google/chrome/chrome|snap/chromium|snap/firefox|org.chromium.Chromium|geckodriver" 2>/dev/null
pkill -f "[l]hctap2.py" 2>/dev/null; pkill -f "[l]huser.py" 2>/dev/null
exit 0
