#!/usr/bin/env bash
# A disposable Ubuntu VM with an emulated TPM, for tests that must not touch this workstation:
# the virtual CTAP authenticator (uhid, spike 0094/#94), wrong-PIN and reset tests that would
# lock a hardware TPM (dictionary-attack lockout, ADR-0003), and anything that needs root.
#
#   scripts/vm.sh image    download and verify the Ubuntu 24.04 cloud image (once; ~600 MB)
#   scripts/vm.sh up       create a fresh disk on top of it and boot the VM; waits for ssh
#   scripts/vm.sh ssh [cmd ...]   log in (or run one command) as user lh
#   scripts/vm.sh sync     copy the linux-hello clone ($CLONE_DIR) into ~/linux-hello in the VM
#   scripts/vm.sh reset    shut down and throw the disk and the TPM state away
#   scripts/vm.sh down     shut down, keeping the disk and the TPM state
#   scripts/vm.sh status
#   scripts/vm.sh screenshot FILE.png   save what the VM's screen shows (a VM with a desktop)
#
# Another release beside the first (its own image, disk and ssh port), for example Ubuntu 26.04:
#   export LH_VM_RELEASE=26.04 LH_VM_NAME=linux-hello-vm-2604 LH_VM_SSH_PORT=2223
#   scripts/vm.sh image && scripts/vm.sh up && scripts/vm-test-agent.sh
# A VM with a desktop for the login and lock screens (more memory and disk; its own directory):
#   export LH_VM_RELEASE=26.04 LH_VM_NAME=linux-hello-vm-2604-desktop LH_VM_SSH_PORT=2224 \
#          LH_VM_MEM=8192 LH_VM_DISK=40G
#   scripts/vm.sh image && scripts/vm.sh up && scripts/vm-desktop.sh
# Real USB devices of this workstation, passed through to the guest by vendor:product (space-separated);
# the host cannot use them while the VM runs. Example, a fingerprint reader and an IR camera:
#   export LH_VM_USB="1234:abcd 5678:ef01"    # the IDs lsusb shows, vendor:product
# The VM's screen, to use it by hand (for example a sign-in at the login or lock screen, which a
# check over ssh cannot stand in for): a VNC display number, served on 127.0.0.1:(5900 + number)
# only and without a password, so any program of this workstation can connect. Example:
#   export LH_VM_VNC=24    # then open vnc://127.0.0.1:5924 in Remmina
# Ubuntu 24.04 is the release CI runs on. The VM has KVM, 4 CPUs, 4 GiB, a TPM 2.0 from swtpm
# (the guest sees /dev/tpm0 and /dev/tpmrm0) and a user-mode network: ssh on 127.0.0.1:$LH_VM_SSH_PORT
# only, no inbound access from the LAN. Everything lives in $LH_VM_DIR; nothing outside it changes.
# $LH_VM_DIR is $LH_VM_ROOT/$LH_VM_NAME unless set: the root comes from ~/.config/linux-hello/vm.env
# (scripts/vm-config.sh says how; default ~/.local/share), the name defaults to linux-hello-vm.
# Needs: qemu-system-x86, qemu-utils, swtpm, cloud-image-utils (cloud-localds), openssh-client,
# rsync, curl, gpg (the image checksums are verified against Canonical's signing key when the
# ubuntu-keyring package is present; cloud images are signed with the cloud-image key, not the archive key).
set -euo pipefail
source "$(dirname "$0")/../common.sh"
source "$(dirname "$0")/vm-config.sh"

: "${LH_VM_DIR:=$LH_VM_ROOT/${LH_VM_NAME:-linux-hello-vm}}"
: "${LH_VM_SSH_PORT:=2222}"
: "${LH_VM_CPUS:=4}"
: "${LH_VM_MEM:=4096}"
: "${LH_VM_RELEASE:=24.04}"
: "${LH_VM_DISK:=20G}"
base_url="https://cloud-images.ubuntu.com/releases/$LH_VM_RELEASE/release"
base_img="$LH_VM_DIR/ubuntu-$LH_VM_RELEASE-server-cloudimg-amd64.img"
disk="$LH_VM_DIR/disk.qcow2"
seed="$LH_VM_DIR/seed.iso"
key="$LH_VM_DIR/id_ed25519"
tpm_dir="$LH_VM_DIR/tpm"
pidfile="$LH_VM_DIR/qemu.pid"
base_stamp="$LH_VM_DIR/disk.base"   # size and date of the image the disk was made on
tpm_pidfile="$LH_VM_DIR/swtpm.pid"

need() { command -v "$1" >/dev/null || die "$1 not installed ($2)"; }
base_state() { stat -c '%s %Y' "$base_img"; }
running() { [[ -f "$pidfile" ]] && kill -0 "$(cat "$pidfile")" 2>/dev/null; }
# IdentitiesOnly: ssh would offer every key of a running ssh-agent first, and with several of them the VM
# hangs up ("Too many authentication failures") before its own key is tried.
ssh_opts=(-i "$key" -o IdentitiesOnly=yes -p "$LH_VM_SSH_PORT" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
          -o LogLevel=ERROR -o ConnectTimeout=5)

cmd_image() {
  need curl "sudo apt install curl"; need sha256sum "coreutils"
  mkdir -p "$LH_VM_DIR"
  local name; name="$(basename "$base_img")"
  log "fetching the checksums for $name"
  curl --proto '=https' --tlsv1.2 -fsSL "$base_url/SHA256SUMS" -o "$LH_VM_DIR/SHA256SUMS"
  if [[ -f /usr/share/keyrings/ubuntu-cloudimage-keyring.gpg ]] && command -v gpgv >/dev/null; then
    curl --proto '=https' --tlsv1.2 -fsSL "$base_url/SHA256SUMS.gpg" -o "$LH_VM_DIR/SHA256SUMS.gpg"
    gpgv --keyring /usr/share/keyrings/ubuntu-cloudimage-keyring.gpg "$LH_VM_DIR/SHA256SUMS.gpg" "$LH_VM_DIR/SHA256SUMS" 2>/dev/null \
      || die "the signature on SHA256SUMS does not verify; not using this download"
    log "SHA256SUMS signature verified"
  else
    log "no ubuntu-cloudimage-keyring or gpgv: the checksum comes over HTTPS only (sudo apt install ubuntu-keyring gpgv)"
  fi
  want="$(awk -v n="*$name" '$2 == n {print $1}' "$LH_VM_DIR/SHA256SUMS")"
  [[ -n "$want" ]] || die "$name is not in SHA256SUMS"
  if [[ -f "$base_img" ]] && [[ "$(sha256sum "$base_img" | cut -d' ' -f1)" == "$want" ]]; then
    log "$base_img is present and matches"; return 0
  fi
  log "downloading $base_url/$name"
  curl --proto '=https' --tlsv1.2 -fL --progress-bar "$base_url/$name" -o "$base_img.part"
  [[ "$(sha256sum "$base_img.part" | cut -d' ' -f1)" == "$want" ]] || { rm -f "$base_img.part"; die "checksum mismatch; download discarded"; }
  mv "$base_img.part" "$base_img"
  log "image ready: $base_img"
}

cmd_up() {
  # The options are checked first, so that a typo refuses before anything starts.
  local usb=() id display=(-display none)
  if [[ -n "${LH_VM_VNC:-}" ]]; then
    [[ "$LH_VM_VNC" =~ ^[0-9]{1,2}$ ]] || die "LH_VM_VNC: '$LH_VM_VNC' is not a VNC display number (0 to 99)"
    display=(-display none -vnc "127.0.0.1:$LH_VM_VNC")
    log "the screen: VNC on 127.0.0.1:$((5900 + 10#$LH_VM_VNC)), local connections only, no password"
  fi
  if [[ -n "${LH_VM_USB:-}" ]]; then
    usb=(-device "qemu-xhci,id=xhci")
    for id in $LH_VM_USB; do
      [[ "$id" =~ ^[0-9a-fA-F]{4}:[0-9a-fA-F]{4}$ ]] || die "LH_VM_USB: '$id' is not vendor:product (for example 1234:abcd, as lsusb shows it)"
      lsusb -d "$id" >/dev/null 2>&1 || log "USB device $id is not plugged in; the guest gets it when it appears"
      usb+=(-device "usb-host,bus=xhci.0,vendorid=0x${id%%:*},productid=0x${id##*:}")
    done
    log "passing through USB devices: $LH_VM_USB (the host cannot use them while the VM runs)"
  fi
  need qemu-system-x86_64 "sudo apt install qemu-system-x86"; need qemu-img "sudo apt install qemu-utils"
  need swtpm "sudo apt install swtpm swtpm-tools"; need cloud-localds "sudo apt install cloud-image-utils"
  need ssh "sudo apt install openssh-client"
  [[ -f "$base_img" ]] || die "no image: run scripts/vm.sh image first"
  [[ -r /dev/kvm && -w /dev/kvm ]] || die "/dev/kvm is not accessible to $USER (add yourself to the kvm group)"
  running && { log "already running (ssh port $LH_VM_SSH_PORT)"; return 0; }
  mkdir -p "$LH_VM_DIR" "$tpm_dir"
  [[ -f "$key" ]] || ssh-keygen -q -t ed25519 -N '' -C linux-hello-vm -f "$key"
  if [[ -f "$disk" && -f "$base_stamp" && "$(base_state)" != "$(cat "$base_stamp")" ]]; then
    # The disk stores only what changed since the image. If the image was downloaded again
    # (a new build of the same release), the disk no longer fits it and the guest stops at the
    # boot loader with "no such device". That is what looked like a broken Ubuntu 26.04 guest.
    die "the image $base_img changed after this disk was made; run scripts/vm.sh reset and then up"
  fi
  if [[ ! -f "$disk" ]]; then
    log "creating a fresh $LH_VM_DISK disk on top of the image"
    qemu-img create -q -f qcow2 -b "$base_img" -F qcow2 "$disk" "$LH_VM_DISK"
    base_state >"$base_stamp"
    cat >"$LH_VM_DIR/user-data" <<EOF
#cloud-config
users:
  - name: lh
    sudo: ALL=(ALL) NOPASSWD:ALL
    shell: /bin/bash
    ssh_authorized_keys:
      - $(cat "$key.pub")
package_update: true
packages: [build-essential, pkg-config, libtss2-dev, clang, libclang-dev, tpm2-tools, rsync, git, curl, udev]
# Ubuntu 24.04's cloud kernel has no uhid module; it is in linux-modules-extra. Ubuntu 26.04's kernel
# has it and has no such package, so install the package only when modprobe fails.
runcmd:
  - [bash, -c, "modprobe uhid || (apt-get install -y linux-modules-extra-\$(uname -r) && modprobe uhid); echo uhid > /etc/modules-load.d/uhid.conf"]
EOF
    printf 'instance-id: lh-vm-%s\nlocal-hostname: lh-vm\n' "$(date +%s)" >"$LH_VM_DIR/meta-data"
    cloud-localds "$seed" "$LH_VM_DIR/user-data" "$LH_VM_DIR/meta-data"
  fi
  log "starting the software TPM"
  if ! swtpm socket --tpmstate dir="$tpm_dir" --ctrl type=unixio,path="$LH_VM_DIR/swtpm.sock" \
      --tpm2 --daemon --pid file="$tpm_pidfile" --flags not-need-init,startup-clear; then
    # Ubuntu confines swtpm with an AppArmor profile that lets it write under the home directory
    # only; a VM root elsewhere (scripts/vm-config.sh) needs one line in the profile's local file.
    if [[ "$LH_VM_DIR" != "$HOME"/* && -f /etc/apparmor.d/usr.bin.swtpm ]]; then
      local rule="owner $LH_VM_ROOT/** rwk," add=
      grep -qxF "$rule" /etc/apparmor.d/local/usr.bin.swtpm 2>/dev/null \
        || add="  echo '$rule' | sudo tee -a /etc/apparmor.d/local/usr.bin.swtpm"$'\n'
      die "swtpm may not write in $LH_VM_DIR (its AppArmor profile allows the home directory only). Allow the VM root:
${add}  sudo apparmor_parser -r /etc/apparmor.d/usr.bin.swtpm"
    fi
    die "swtpm did not start"
  fi
  log "booting (KVM, $LH_VM_CPUS CPUs, $LH_VM_MEM MiB, ssh on 127.0.0.1:$LH_VM_SSH_PORT)"
  qemu-system-x86_64 -enable-kvm -cpu host -smp "$LH_VM_CPUS" -m "$LH_VM_MEM" "${usb[@]}" \
    -drive file="$disk",if=virtio,format=qcow2 -drive file="$seed",if=virtio,format=raw,readonly=on \
    -netdev user,id=n0,hostfwd=tcp:127.0.0.1:"$LH_VM_SSH_PORT"-:22 -device virtio-net-pci,netdev=n0 \
    -chardev socket,id=chrtpm,path="$LH_VM_DIR/swtpm.sock" -tpmdev emulator,id=tpm0,chardev=chrtpm \
    -device tpm-tis,tpmdev=tpm0 \
    -vga virtio "${display[@]}" -monitor unix:"$LH_VM_DIR/monitor.sock",server,nowait \
    -serial file:"$LH_VM_DIR/console.log" -pidfile "$pidfile" -daemonize
  log "waiting for ssh (first boot installs packages: a few minutes)"
  for _ in $(seq 120); do
    ssh "${ssh_opts[@]}" lh@127.0.0.1 true 2>/dev/null && { log "up: scripts/vm.sh ssh"; return 0; }
    sleep 3
  done
  die "ssh did not come up; see $LH_VM_DIR/console.log"
}

cmd_ssh() { running || die "not running: scripts/vm.sh up"; ssh "${ssh_opts[@]}" lh@127.0.0.1 "$@"; }

cmd_sync() {
  running || die "not running: scripts/vm.sh up"
  need rsync "sudo apt install rsync"
  [[ -d "$CLONE_DIR" ]] || die "$CLONE_DIR is not a directory"
  rsync -a --delete --exclude target --exclude .git -e "ssh ${ssh_opts[*]}" "$CLONE_DIR/" lh@127.0.0.1:linux-hello/
  log "copied $CLONE_DIR to ~/linux-hello in the VM (no .git, no target)"
}

# Shuts the guest down cleanly before QEMU goes: killing QEMU is a power cut, and files the guest
# wrote just before (an installer's /etc/pam.d/sudo, for one) can come back empty after it.
# Asks the guest to power off over ssh, then through QEMU's monitor (the ACPI power button), and
# kills QEMU only if it is still running after 60 seconds.
stop_vm() {
  if running; then
    ssh "${ssh_opts[@]}" -o ConnectTimeout=5 lh@127.0.0.1 'sync; sudo systemctl poweroff' >/dev/null 2>&1 \
      || { [[ -S "$LH_VM_DIR/monitor.sock" ]] && python3 -c '
import socket, sys
s = socket.socket(socket.AF_UNIX); s.connect(sys.argv[1]); s.sendall(b"system_powerdown\n"); s.close()
' "$LH_VM_DIR/monitor.sock"; } || true
    for _ in $(seq 60); do running || break; sleep 1; done
    if running; then log "the guest did not power off in 60 s; stopping QEMU"; kill "$(cat "$pidfile")" 2>/dev/null || true; fi
  fi
  # swtpm exits when qemu goes and removes its own pid file, so the file can vanish while we read it.
  swtpm_pid="$(cat "$tpm_pidfile" 2>/dev/null || true)"
  [[ -z "$swtpm_pid" ]] || kill "$swtpm_pid" 2>/dev/null || true
  rm -f "$pidfile" "$tpm_pidfile" "$LH_VM_DIR/swtpm.sock" "$LH_VM_DIR/monitor.sock"
}
cmd_down() { stop_vm; log "stopped (disk and TPM state kept)"; }
cmd_reset() {
  stop_vm
  rm -rf "$disk" "$base_stamp" "$seed" "$tpm_dir" "$LH_VM_DIR/user-data" "$LH_VM_DIR/meta-data" "$LH_VM_DIR/console.log"
  log "disk, seed and TPM state removed; the downloaded image is kept"
}
# A reader may leave after the first line (`status | grep -q '^running'`, with pipefail, in every VM check).
# That is no failure, so the write that follows must not end the script.
cmd_status() {
  trap '' PIPE
  {
    if running; then echo "running, ssh port $LH_VM_SSH_PORT"; else echo "stopped"; fi
    if [[ -f "$base_img" ]]; then echo "image: $base_img"; else echo "image: not downloaded"; fi
    echo "directory: $LH_VM_DIR"
  } 2>/dev/null || true
}

# Saves the VM's screen through QEMU's monitor (screendump), as PNG.
cmd_screenshot() {
  running || die "not running: scripts/vm.sh up"
  [[ -n "${1:-}" ]] || die "usage: scripts/vm.sh screenshot FILE.png"
  local out; out="$(realpath -m "$1")"
  python3 - "$LH_VM_DIR/monitor.sock" "$out" <<'PY'
import socket, sys, time
s = socket.socket(socket.AF_UNIX); s.connect(sys.argv[1])
s.sendall(f"screendump {sys.argv[2]} -f png\n".encode()); time.sleep(1); s.close()
PY
  for _ in $(seq 20); do [[ -s "$out" ]] && { log "saved $out"; return 0; }; sleep 0.5; done
  die "no screenshot was written (is the VM's monitor socket there?)"
}

case "${1:-}" in
  image) cmd_image ;;
  up) cmd_up ;;
  ssh) shift; cmd_ssh "$@" ;;
  sync) cmd_sync ;;
  down) cmd_down ;;
  reset) cmd_reset ;;
  status) cmd_status ;;
  screenshot) shift; cmd_screenshot "$@" ;;
  *) sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; [[ -z "${1:-}" || "$1" == help ]] || exit 2 ;;
esac
