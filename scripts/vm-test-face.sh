#!/usr/bin/env bash
# The face method against the real Howdy 3 in the test VM (linux-hello#273): builds the Agent and the
# face helper, copies them, the security files, the Howdy package and one picture of a face into the
# VM, and runs the checks of scripts/ci/face-real.sh of the linux-hello repository there. The VM has no
# camera; the checks give it a virtual one (v4l2loopback) that shows the picture.
#
#   HOWDY_DEB=<path to howdy_3.x.deb> FACE_IMAGE=<path to a frontal face picture> scripts/vm-test-face.sh
#                     build, install, test (VM must be up: make vm-up VM_RELEASE=26.04)
#
# Nothing here downloads Howdy: HOWDY_DEB is a package the maintainer fetched from the Howdy project's
# releases page. Inside the VM only, the checks install v4l2loopback, GStreamer, v4l-utils and
# python3-dbus from the VM's Ubuntu archive, and dlib's model files through Howdy's own installer.
#
# FACE_IMAGE may be a photograph of a real person: it is copied into the VM only, its path is never
# printed, and it is deleted from the VM at the end of the run, as is the face model recorded from it.
set -euo pipefail
source "$(dirname "$0")/../common.sh"

vm="$(dirname "$0")/vm.sh"
sec="$CLONE_DIR/security"
musl=x86_64-unknown-linux-musl

[[ -n "${HOWDY_DEB:-}" && -f "$HOWDY_DEB" ]] || die "HOWDY_DEB=<path to the Howdy .deb> is required (fetch it from the Howdy project's releases page)"
dpkg-deb --info "$HOWDY_DEB" >/dev/null 2>&1 || die "HOWDY_DEB is not a .deb package"
[[ "$(dpkg-deb -f "$HOWDY_DEB" Package)" == howdy ]] || die "HOWDY_DEB is not the howdy package"
[[ -n "${FACE_IMAGE:-}" && -f "$FACE_IMAGE" ]] || die "FACE_IMAGE=<path to a frontal face picture> is required"
bash "$vm" status | grep -q '^running' || die "the VM is not running: make vm-up VM_RELEASE=26.04"

log "building the Agent and the face helper (static)"
(cd "$CLONE_DIR" && cargo build --release --target "$musl" -p linuxhello-agent -p linuxhello-face-helper) || die "build failed"

log "copying the files into the VM"
bash "$vm" ssh 'rm -rf ~/face-test && mkdir -p ~/face-test/scripts/ci ~/face-test/security/{dbus,systemd,apparmor} ~/face-test/target/'"$musl"'/release'
copy() { bash "$vm" ssh "cat > ~/face-test/$2" < "$1"; }
for b in linuxhello-agent linuxhello-face-helper; do copy "$CLONE_DIR/target/$musl/release/$b" "target/$musl/release/$b"; done
for f in dbus/io.github.LinuxHello.Agent1.conf dbus/io.github.LinuxHello.Agent1.service \
         systemd/linuxhello-agent.service systemd/linuxhello.sysusers apparmor/linuxhello-agent \
         systemd/linuxhello-face.socket systemd/linuxhello-face@.service \
         systemd/linuxhello-face-enrol.socket systemd/linuxhello-face-enrol@.service \
         apparmor/linuxhello-face-helper apparmor/linuxhello-face-enrol; do
  copy "$sec/$f" "security/$f"
done
copy "$CLONE_DIR/scripts/ci/face-real.sh" scripts/ci/face-real.sh
copy "$HOWDY_DEB" howdy.deb
copy "$FACE_IMAGE" "face.${FACE_IMAGE##*.}"

log "installing and testing in the VM"
rc=0
bash "$vm" ssh 'cd ~/face-test && HOWDY_DEB=howdy.deb FACE_IMAGE=$(ls face.*) LH_CONFINEMENT_INSTALL=yes bash scripts/ci/face-real.sh' || rc=$?
bash "$vm" ssh 'rm -f ~/face-test/face.*' || printf "%s\n" "could not delete the picture in the VM: delete ~/face-test/face.* there" >&2
exit $rc
