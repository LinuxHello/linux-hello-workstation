#!/usr/bin/env bash
# What the checks of Linux Hello's Debian packages share: the packages are built and copied to ~/debs in
# the VM. Sourced by vm-test-debs.sh and vm-test-debs-desktop.sh after they set $tree and r().
# shellcheck disable=SC2154 # both come from the script that sources this

# Builds with `make debs` of $tree: here when the VM runs this machine's release and this machine has
# what the settings page needs, otherwise in the VM (~/lh-build, kept so that the next build is short).
debs_into_vm() {
  local here there
  [[ -f "$tree/packaging/deb/build-debs.sh" ]] || die "$tree has no packages: set LH_TREE"
  r '[ ! -e /usr/libexec/linuxhello/linuxhello-agent ] || dpkg -S /usr/libexec/linuxhello/linuxhello-agent >/dev/null 2>&1' \
    || die "the prototype is installed in the VM: run scripts/prototype/uninstall.sh there first"
  here="$(. /etc/os-release && echo "$VERSION_ID")"
  there="$(r '. /etc/os-release && echo "$VERSION_ID"')"
  r 'rm -rf ~/debs && mkdir ~/debs'
  if [[ "$here" == "$there" && -f /usr/include/KF6/KCMUtilsQuick/KQuickConfigModule ]]; then
    log "building the packages here"
    (cd "$tree" && make -s debs >/dev/null 2>&1) || die "make debs failed in $tree"
    tar -C "$tree/dist/deb" -c . | r 'tar -C ~/debs -x'
  else
    log "building the packages in the VM (Ubuntu $there)"
    # A VM on its first boot still installs packages of its own.
    r 'set -e; cloud-init status --wait >/dev/null 2>&1 || true
     extra=; [ "$(. /etc/os-release; echo "$VERSION_ID")" = 24.04 ] || extra="libkf6kcmutils-dev libkf6coreaddons-dev"
     sudo apt-get -o DPkg::Lock::Timeout=300 update -q >/dev/null
     sudo DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 install -y -q rustup make jq dpkg-dev build-essential pkg-config clang libclang-dev libtss2-dev libpam0g-dev qt6-base-dev qt6-base-dev-tools qt6-declarative-dev git $extra >/dev/null 2>&1' \
      || die "the build tools could not be installed in the VM"
    # With .git: the version of a package is the commit.
    git -C "$tree" bundle create - HEAD 2>/dev/null | r 'cat > ~/lh.bundle'
    r 'set -e; rm -rf ~/lh-src; git clone -q ~/lh.bundle ~/lh-src; cd ~/lh-src; 
     rustup toolchain install --profile minimal >/dev/null 2>&1 || rustup show active-toolchain; rustup target add x86_64-unknown-linux-musl >/dev/null 2>&1
     mkdir -p ~/lh-build/target ~/lh-build/plasma/target; ln -s ~/lh-build/target target; ln -s ~/lh-build/plasma/target plasma/target
     make -s debs > ~/debs.log 2>&1 || { tail -n 20 ~/debs.log; exit 1; }; cp dist/deb/*.deb ~/debs/' || die "the build in the VM failed"
  fi
}
