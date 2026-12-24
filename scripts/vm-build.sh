#!/usr/bin/env bash
# Builds linux-hello's programs for a desktop test VM, for the checks that show the real prompt window.
#
# The window links against Qt, and a program linked against a newer Qt or C library does not start on
# an older release. So when the VM runs this machine's release, the programs are built here; when it
# runs another one, the source goes into the VM (~/lh-build, kept there so that the next build is
# short) and is built there with the VM's own Qt.
#
#   source scripts/vm-build.sh            after $vm and r() are set, as the vm-test-*.sh scripts do
#   vm_build TREE DEST [CRATE...]         the crates' programs and linuxhello-prompt go to DEST/bin,
#                                         the QML plugin to DEST/qml

# What `cargo` runs, here or in the VM; the working directory is the source tree.
vm_build_commands() {
  cat <<'REMOTE'
set -euo pipefail
export QMAKE=/usr/lib/qt6/bin/qmake
unset CARGO_TARGET_DIR
crates=(); for c in "$@"; do crates+=(-p "$c"); done
[ "$#" -eq 0 ] || cargo build --release -q "${crates[@]}"
cd plasma
cargo build --release -q -p linuxhello-prompt
bash linuxhello-plasma/build-plugin.sh >/dev/null
REMOTE
}

vm_build() {
  local tree=$1 dest=$2 here there c programs=(plasma/target/release/linuxhello-prompt)
  shift 2
  for c in "$@"; do programs+=("target/release/$c"); done
  mkdir -p "$dest/bin"
  here="$(. /etc/os-release && echo "$ID $VERSION_ID")"
  # shellcheck disable=SC2016 # the VM expands it
  there="$(r '. /etc/os-release && echo "$ID $VERSION_ID"')"
  if [[ "$here" == "$there" ]]; then
    (cd "$tree" && vm_build_commands | bash -s -- "$@") || die "build failed"
    (cd "$tree" && cp "${programs[@]}" "$dest/bin/" && cp -r plasma/target/release/qml "$dest/qml")
    return
  fi
  log "the VM runs $there, not $here: building there"
  r 'command -v rustup >/dev/null && [ -x /usr/lib/qt6/bin/qmake ]' \
    || die "the VM has no Rust or no Qt 6 to build with: scripts/vm-desktop.sh"
  # What was deleted here must not stay there; the build output does, and so do the file dates.
  r 'mkdir -p ~/lh-build && cd ~/lh-build && find . -mindepth 1 -maxdepth 1 ! -name target ! -name plasma -exec rm -rf {} + && { [ ! -d plasma ] || find plasma -mindepth 1 -maxdepth 1 ! -name target -exec rm -rf {} +; }'
  tar -C "$tree" --exclude=.git --exclude=target --exclude='*/fuzz/corpus' -cz . | r 'tar -C ~/lh-build -xz'
  vm_build_commands | r "cd ~/lh-build && bash -s -- $*" || die "the build in the VM failed"
  r "cd ~/lh-build && tar -cz ${programs[*]} plasma/target/release/qml" | tar -C "$dest" -xz
  (cd "$dest" && mv "${programs[@]}" bin/ && mv plasma/target/release/qml qml && rm -rf plasma target)
}
