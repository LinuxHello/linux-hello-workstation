#!/usr/bin/env bash
# The checks are strings run by eval, which shellcheck does not read.
# shellcheck disable=SC2016,SC2034,SC2329
# linux-hello#675 and #702 in the test VM: a person sets up their passkey file with
# `linuxhello-ctl passkey-file`. The real Agent, TPM provider and KeePassXC bridge run as their units,
# each under its AppArmor profile in enforce mode, and the VM's software TPM keeps the password.
# Prints PASS or FAIL per check.
#
#   make vm-test-passkey-file VM_RELEASE=26.04     (the VM must run: make vm-up)
#
# $LH_TREE is the linux-hello tree to test (default: $CLONE_DIR). The provider links the TSS2 libraries,
# so the VM must run this machine's release. The script changes only the VM: it installs keepassxc from
# the Ubuntu archive, to open the file with KeePassXC's own command, and it removes Linux Hello's
# state and the passkey file at the end. The programs stay, as after `make vm-test-pin`.
set -euo pipefail
source "$(dirname "$0")/../common.sh"
source "$(dirname "$0")/vm-config.sh"
vm="$(dirname "$0")/vm.sh"
tree="$(realpath "${LH_TREE:-$CLONE_DIR}")"
bash "$vm" status | grep -q '^running' || die "the VM is not running: make vm-up"
r() { bash "$vm" ssh "$@"; }
here="$(. /etc/os-release && echo "$ID $VERSION_ID")"
[[ "$(r '. /etc/os-release && echo "$ID $VERSION_ID"')" == "$here" ]] || die "the VM does not run $here"
fail=0
check() { if eval "$2" >/dev/null 2>&1; then echo "PASS $1"; else echo "FAIL $1"; fail=$((fail + 1)); fi; }
target=x86_64-unknown-linux-musl
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT

log "building Linux Hello"
(cd "$tree" && env -u CARGO_TARGET_DIR cargo build --release -q --target "$target" -p linuxhello-agent -p linuxhello-ctl -p linuxhello-kpxc-bridge \
  && env -u CARGO_TARGET_DIR cargo build --release -q -p linuxhello-tpm-provider) || die "build failed"
mkdir "$work/bin"
cp "$tree/target/$target/release"/linuxhello-{agent,ctl,kpxc-bridge} "$tree/target/release/linuxhello-tpm-provider" "$work/bin/"
cp -r "$tree/security" "$work/security"

log "installing it in the VM"
tar -C "$work" -cz . | r 'rm -rf /tmp/lh675; mkdir -p /tmp/lh675 && tar -C /tmp/lh675 -xz && chmod -R a+rX /tmp/lh675'
r 'sudo bash -s' <<'REMOTE'
set -euo pipefail
cd /tmp/lh675
command -v keepassxc-cli >/dev/null || { apt-get update -q >/dev/null; DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends keepassxc >/dev/null; }
systemctl stop 'linuxhello-kpxc-bridge@*' linuxhello-agent linuxhello-tpm-provider 2>/dev/null || true
systemd-sysusers security/systemd/linuxhello.sysusers
install -d /usr/libexec/linuxhello
install -m 755 bin/linuxhello-{agent,kpxc-bridge,tpm-provider} /usr/libexec/linuxhello/
install -m 755 bin/linuxhello-ctl /usr/bin/
install -m 644 security/dbus/io.github.LinuxHello.Agent1.conf /usr/share/dbus-1/system.d/
install -m 644 security/dbus/io.github.LinuxHello.Agent1.service /usr/share/dbus-1/system-services/
install -m 644 security/polkit/50-linuxhello-agent.rules security/polkit/52-linuxhello-kpxc-bridge.rules /etc/polkit-1/rules.d/
install -m 644 security/polkit/io.github.LinuxHello.policy /usr/share/polkit-1/actions/
install -m 644 security/systemd/linuxhello-{agent,tpm-provider}.service security/systemd/linuxhello-kpxc-bridge@.* /usr/lib/systemd/system/
for p in agent tpm-provider kpxc-bridge; do
  install -m 644 "security/apparmor/linuxhello-$p" /etc/apparmor.d/
  apparmor_parser -r "/etc/apparmor.d/linuxhello-$p"
done
# A software TPM that allows many wrong tries, so that repeated runs do not lock it.
tpm2_dictionarylockout --clear-lockout >/dev/null 2>&1 || true
tpm2_dictionarylockout --setup-parameters --max-tries=100 --recovery-time=10 --lockout-recovery-time=10 >/dev/null 2>&1 || true
rm -rf /var/lib/linuxhello/users /var/lib/linuxhello/pinlock.toml /home/lh/.local/share/linuxhello
# A desktop account has this directory; the VM's may not.
install -d -o lh -g lh -m 700 /home/lh/.local /home/lh/.local/share
systemctl daemon-reload; systemctl reload dbus; systemctl restart polkit
systemctl start linuxhello-tpm-provider; sleep 2
systemctl start linuxhello-agent; sleep 2
REMOTE
since=$(r 'date "+%F %T"')
file=.local/share/linuxhello/passkeys.kdbx
sealed=/var/lib/linuxhello/users/1000/passkey-file.toml
secret='a long pass phrase é'
# The command reads from standard input what a person would type, one line each.
ctl() { local words=$1; shift; printf '%s\n' "$@" | r "linuxhello-ctl $words" 2>&1 || true; }
# Whether the command, given these lines, says $1. It ends with 1 when it says no, which is no failure here.
says() { local expected=$1; shift; grep -q -e "$expected" <<<"$(ctl "$@")"; }
opens() { printf '%s\n' "$1" | r "keepassxc-cli ls -q $file"; }
sum() { r "sudo sha256sum $sealed $file"; }

log "setting it up"
check "without_a_pin_the_command_says_to_set_one" 'says "no PIN yet" passkey-file 111111'
check "a_pin_is_set" 'says "Done\." "pin set" 111111 111111'
ctl passkey-file 111111 "$secret" "$secret" >"$work/said"; sed 's/^/INFO /' "$work/said"
check "the_command_makes_the_file" 'grep -q "Done\." "$work/said"'
check "the_file_and_its_directory_are_the_persons_alone" '[ "$(r stat -c %U:%a $file .local/share/linuxhello | paste -sd" ")" = "lh:600 lh:700" ]'
check "keepassxc_opens_the_file_with_the_password" 'opens "$secret" && ! opens another'
check "the_sealed_password_is_private_to_the_agent" '[ "$(r sudo stat -c %U:%a $sealed)" = linuxhello:600 ]'

list=/var/lib/linuxhello/users/1000/portable-passkeys.toml
check "the_agent_has_the_list_of_what_is_in_the_file" 'for _ in 1 2 3 4 5; do r sudo test -s $list && break; sleep 1; done; [ "$(r sudo stat -c %U:%a $list)" = linuxhello:600 ] && r "sudo grep -Eqx \"passkeys? = \[\]\" $list"'

log "a second time"
before=$(sum)
check "a_wrong_password_is_told_apart_and_changes_nothing" 'says "PIN was right" passkey-file 111111 another && [ "$(sum)" = "$before" ]'
check "a_wrong_pin_is_told_apart_and_changes_nothing" 'says "PIN is wrong" passkey-file 999999 "$secret" && [ "$(sum)" = "$before" ]'
check "the_password_of_the_file_that_is_there_is_taken" 'says "Done\." passkey-file 111111 "$secret" && [ "$(r "sudo sha256sum $file")" = "$(tail -1 <<<"$before")" ]'
check "a_new_pin_keeps_the_sealed_password" 'kept=$(r "sudo sha256sum $sealed"); says "Done\." "pin change" 111111 222222 222222 && [ "$(r "sudo sha256sum $sealed")" = "$kept" ]'

log "what must not be"
journal() { r "sudo journalctl --since '$since' -o cat --no-pager"; }
check "no_secret_is_in_the_journal" 'journal >"$work/journal"; [ -s "$work/journal" ] && ! grep -e "$secret" -e 111111 -e 222222 "$work/journal"'
denied=$(journal | grep 'apparmor="DENIED"' | grep linuxhello || true); [ -z "$denied" ] || echo "INFO $denied"
check "no_profile_denies_what_the_programs_ask_for" '[ -z "$denied" ]'
check "the_agent_cannot_read_the_passkey_file" '! r "sudo -u linuxhello cat /home/lh/$file"'
r "sudo journalctl -u 'linuxhello-kpxc-bridge@1000.service' --since '$since' -o cat --no-pager | grep '^linuxhello-kpxc-bridge:' | sort | uniq -c" | sed 's/^/INFO /' || true

log "put the VM back"
r 'sudo bash -s' <<'REMOTE' || true
systemctl stop linuxhello-kpxc-bridge@1000.socket linuxhello-kpxc-bridge@1000.service linuxhello-agent linuxhello-tpm-provider
rm -rf /var/lib/linuxhello/users /var/lib/linuxhello/pinlock.toml /home/lh/.local/share/linuxhello /tmp/lh675
REMOTE
[ "$fail" -eq 0 ] && echo "ALL PASSED" || echo "$fail FAILED"
exit "$fail"
