#!/usr/bin/env bash
# Tests for scripts/vm.sh that need neither a network nor KVM: usage, status, refusals, reset.
#
#   scripts/test-vm.sh
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
dir="$(mktemp -d)"; trap 'rm -rf "$dir"' EXIT
export LH_VM_DIR="$dir/vm"
pass=0 fail=0
ok()  { pass=$((pass + 1)); echo "ok   $1"; }
nok() { fail=$((fail + 1)); echo "FAIL $1: $2"; }

out=$(bash "$here/vm.sh" 2>&1) && ok no_argument_prints_usage_and_succeeds || nok no_argument_prints_usage_and_succeeds "$out"
grep -q 'scripts/vm.sh up' <<<"$out" && ok usage_lists_the_commands || nok usage_lists_the_commands "$out"

rc=0; bash "$here/vm.sh" frobnicate >/dev/null 2>&1 || rc=$?
[[ $rc -eq 2 ]] && ok unknown_command_exits_2 || nok unknown_command_exits_2 "exit $rc"

out=$(bash "$here/vm.sh" status 2>&1)
grep -q '^stopped' <<<"$out" && grep -q 'not downloaded' <<<"$out" && ok status_of_a_fresh_directory || nok status_of_a_fresh_directory "$out"
# The VM checks ask `status | grep -q` with pipefail on, and grep leaves at the first line. A status that
# fails on its next line then says of a VM that runs that it does not. Here the reader is gone at once.
rc=0; (set -o pipefail; { sleep 0.3; bash "$here/vm.sh" status 2>&1; } | true) || rc=$?
[[ $rc -eq 0 ]] && ok status_survives_a_reader_that_leaves_early || nok status_survives_a_reader_that_leaves_early "exit $rc"

rc=0; out=$(bash "$here/vm.sh" up 2>&1) || rc=$?
[[ $rc -ne 0 ]] && ok up_without_an_image_is_refused || nok up_without_an_image_is_refused "exit $rc: $out"
grep -qE 'no image|not installed' <<<"$out" && ok the_refusal_says_why || nok the_refusal_says_why "$out"

# A typo in a USB ID or a VNC display is refused before anything starts, not after the TPM is up.
rc=0; out=$(LH_VM_USB="1234:abcd 12345" bash "$here/vm.sh" up 2>&1) || rc=$?
[[ $rc -ne 0 ]] && grep -q "LH_VM_USB: '12345' is not vendor:product" <<<"$out" && ! grep -q 'no image' <<<"$out" \
  && ok a_usb_id_that_is_not_vendor_product_is_refused_first || nok a_usb_id_that_is_not_vendor_product_is_refused_first "exit $rc: $out"
rc=0; out=$(LH_VM_VNC="5924" bash "$here/vm.sh" up 2>&1) || rc=$?
[[ $rc -ne 0 ]] && grep -q "LH_VM_VNC: '5924' is not a VNC display number" <<<"$out" && ! grep -q 'no image' <<<"$out" \
  && ok a_vnc_port_given_as_a_display_number_is_refused_first || nok a_vnc_port_given_as_a_display_number_is_refused_first "exit $rc: $out"

rc=0; out=$(bash "$here/vm.sh" ssh true 2>&1) || rc=$?
[[ $rc -ne 0 ]] && grep -q 'not running' <<<"$out" && ok ssh_when_stopped_is_refused || nok ssh_when_stopped_is_refused "exit $rc: $out"

mkdir -p "$LH_VM_DIR/tpm"; touch "$LH_VM_DIR/disk.qcow2" "$LH_VM_DIR/ubuntu-24.04-server-cloudimg-amd64.img"
bash "$here/vm.sh" reset >/dev/null 2>&1
if [[ ! -e "$LH_VM_DIR/disk.qcow2" && ! -d "$LH_VM_DIR/tpm" && -e "$LH_VM_DIR/ubuntu-24.04-server-cloudimg-amd64.img" ]]; then
  ok reset_removes_the_disk_and_tpm_state_but_keeps_the_image
else nok reset_removes_the_disk_and_tpm_state_but_keeps_the_image "$(ls "$LH_VM_DIR")"; fi

# The cloud images are signed with the cloud-image key. The archive keyring cannot verify them
# (vm-image failed on that on 2026-11-08), so the script must name the cloud-image keyring.
if grep -q 'keyrings/ubuntu-cloudimage-keyring.gpg' "$here/vm.sh" && ! grep -q 'keyrings/ubuntu-archive-keyring.gpg' "$here/vm.sh"; then
  ok signature_is_checked_against_the_cloud_image_keyring
else nok signature_is_checked_against_the_cloud_image_keyring "vm.sh names the wrong keyring"; fi

# The user-data heredoc is unquoted, so "$(uname -r)" would run on the host and name the host's
# kernel (it did on 2026-11-08: linux-modules-extra-7.0.0-43-generic did not exist in the guest).
if grep -q 'linux-modules-extra-\\\$(uname -r)' "$here/vm.sh"; then
  ok the_guest_kernel_version_is_not_expanded_on_the_host
else nok the_guest_kernel_version_is_not_expanded_on_the_host "vm.sh must escape the dollar sign"; fi

echo "$pass passed, $fail failed"
[[ $fail -eq 0 ]]
