#!/usr/bin/env bash
# What the checks of Linux Hello's Debian packages share: the packages are built and copied to ~/debs in
# the VM. Sourced by vm-test-debs.sh and vm-test-debs-desktop.sh after they set $tree and r(), and by the
# checks that need a computer like Kubuntu, with SDDM, which also set $vm and $out.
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

apt='sudo DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300'

# Restarts the VM, waits until it is up, and takes a screenshot of that name.
restart() {
  local before now
  before=$(r 'cat /proc/sys/kernel/random/boot_id')
  r 'sudo systemctl reboot' >/dev/null 2>&1 || true
  for _ in $(seq 60); do
    sleep 2; now=$(timeout 8 bash "$vm" ssh 'cat /proc/sys/kernel/random/boot_id' 2>/dev/null || true)
    if [[ -n "$now" && "$now" != "$before" ]]; then break; fi
  done
  [[ -n "$now" && "$now" != "$before" ]] || die "the VM did not come back after a restart"
  r 'systemctl is-system-running --wait >/dev/null 2>&1; sleep 6' || true
  bash "$vm" screenshot "$out/$1.png" >/dev/null
}

# Turns the desktop VM into a computer like Kubuntu: SDDM shows the login screen, and the person lh has the
# account password 1357911. scripts/vm-desktop.sh leaves greetd there, disabled, and lh without a password;
# greetd_instead_of_sddm brings that back and removes Linux Hello's packages.
sddm_instead_of_greetd() {
  hash_before=$(r 'sudo getent shadow lh | cut -d: -f2')
  r "$apt purge -y greetd >/dev/null 2>&1; sudo rm -rf /etc/greetd; $apt update -q >/dev/null 2>&1; $apt install -y -q sddm xserver-xorg >/dev/null 2>&1; echo 'lh:1357911' | sudo chpasswd; rm -rf ~/.local/state/linuxhello"
}
greetd_instead_of_sddm() {
  r "$apt purge -y 'linuxhello*' libpam-linuxhello sddm >/dev/null 2>&1; sudo rm -f /etc/X11/default-display-manager /etc/sddm.conf.d/lh748.conf; $apt install -y greetd >/dev/null 2>&1; sudo systemctl disable --now greetd >/dev/null 2>&1; sudo usermod -p '$hash_before' lh; rm -rf ~/debs ~/lh-src ~/lh.bundle ~/debs.log ~/.local/state/linuxhello" || true
}
