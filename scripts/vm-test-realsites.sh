#!/usr/bin/env bash
# Spike linux-hello#118 in the test VM: the virtual CTAP authenticator of spikes 0094 and 0120 on real
# relying parties (webauthn.io, webauthn.me, the Yubico WebAuthn demo) in Chrome stable, Chromium and
# Firefox as Snaps, and Chromium as a Flatpak. Registers a passkey under the throwaway user name
# lh-spike-118 on each site; the sites keep that demo account. Prints INFO lines per browser and site.
#
#   scripts/vm-test-realsites.sh            setup (if needed) and every browser on every site
#   scripts/vm-test-realsites.sh setup      install or update the browsers only
#   scripts/vm-test-realsites.sh run chrome webauthn.io [platform]    one run
#
# VM must be up: make vm-up. It changes only the VM: packages, Flatpak and Flathub, the browsers, a python
# venv with playwright, selenium and python-fido2, files under ~lh/spike118 and ~lh/spike120. Downloads
# Chrome stable from Google and Chromium from Flathub (several hundred MB) on the first run.
set -euo pipefail
source "$(dirname "$0")/../common.sh"
vm="$(dirname "$0")/vm.sh"
here="$(cd "$(dirname "$0")" && pwd)"
bash "$vm" status | grep -q '^running' || die "the VM is not running: make vm-up"
bash "$vm" ssh 'rm -rf ~/spike120 ~/spike118 && mkdir ~/spike120 ~/spike118 && tar x -C ~/spike120' < <(tar c -C "$here/spike-0120" .)
bash "$vm" ssh 'tar x -C ~/spike118' < <(tar c -C "$here/spike-0118" .)
args=$(printf '%q ' "$@")
if [[ $# -eq 0 ]]; then
  bash "$vm" ssh "sudo -H bash /home/lh/spike118/remote-0118.sh setup"
  args=all
fi
bash "$vm" ssh "sudo -H bash /home/lh/spike118/remote-0118.sh $args" | grep --line-buffered -v '^Terminated$'
