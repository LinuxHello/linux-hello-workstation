#!/usr/bin/env bash
# Spike linux-hello#154: what one passkey assertion costs on a TPM, command by command, for five ways
# of loading the keys (scripts/spike-0154/tpm-cost). Builds the probe, then:
#
#   scripts/tpm-cost.sh                          on a fresh software TPM (swtpm) started and stopped here
#   TCTI=device:/dev/tpmrm0 HARDWARE=yes scripts/tpm-cost.sh   on this machine's TPM, through the kernel's
#                                                resource manager (needs read and write on /dev/tpmrm0:
#                                                the tss group, or sudo)
#
# On a real TPM the probe makes only transient objects and flushes them all: nothing persistent, no NV
# index, no wrong password (the dictionary-attack counter does not move). Creating the RSA keys can take
# seconds on a hardware TPM. RUNS=<n> sets the assertions per strategy (default 10).
set -euo pipefail
source "$(dirname "$0")/../common.sh"
here="$(cd "$(dirname "$0")" && pwd)/spike-0154/tpm-cost"
log "building the probe"
cargo build --release --quiet --manifest-path "$here/Cargo.toml" || die "build failed (needs libtss2-dev)"
probe="$here/target/release/tpm-cost"
runs=${RUNS:-10}

if [[ -n "${TCTI:-}" ]]; then
  if [[ "$TCTI" == device:* && "${HARDWARE:-}" != yes ]]; then
    die "TCTI=$TCTI is this machine's TPM: add HARDWARE=yes to measure it"
  fi
  flag=(); [[ "$TCTI" == device:* ]] && flag=(--hardware)
  log "measuring $TCTI"
  "$probe" --tcti "$TCTI" "${flag[@]}" --runs "$runs" 2> >(grep -v -E '^(WARNING|ERROR):esys' >&2)
  exit
fi

command -v swtpm >/dev/null || die "swtpm is not installed (apt install swtpm)"
state=$(mktemp -d); port=$((23000 + RANDOM % 1000))
swtpm socket --tpm2 --tpmstate dir="$state" --server type=tcp,port=$port --ctrl type=tcp,port=$((port + 1)) \
  --flags not-need-init,startup-clear --daemon
# swtpm runs under an AppArmor profile that refuses signals: stop it through its control port.
trap 'swtpm_ioctl --tcp :$((port + 1)) -s >/dev/null 2>&1; rm -rf "$state"' EXIT
sleep 0.5
log "measuring a fresh software TPM (swtpm, port $port)"
"$probe" --tcti "swtpm:host=127.0.0.1,port=$port" --runs "$runs" 2> >(grep -v -E '^(WARNING|ERROR):esys' >&2)
