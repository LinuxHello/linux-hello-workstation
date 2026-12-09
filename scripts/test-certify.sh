#!/usr/bin/env bash
# shellcheck disable=SC2015  # ok() always succeeds, so "test && ok || nok" never runs both
# Tests for certify.sh with a local bare "origin" and an ephemeral SSH signing key. Never calls
# GitHub and never touches your clones or your git config.
#   bash scripts/test-certify.sh
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
mkdir -p "$work/home"
pass=0; fail=0
ok()  { pass=$((pass + 1)); echo "ok   $1"; }
nok() { fail=$((fail + 1)); echo "FAIL $1"; local d="${2:-}"; echo "     ${d//$'\n'/$'\n'     }"; }

unset ORG REPO OWNER CLONE_DIR REPO_SLUG ARCH_SRC TEMPLATE_DIR
export HOME="$work/home" GIT_CONFIG_GLOBAL="$work/gitconfig" GIT_CONFIG_NOSYSTEM=1
ssh-keygen -q -t ed25519 -N "" -f "$work/key" >/dev/null
printf 'dev@example.com %s\n' "$(cut -d' ' -f1,2 "$work/key.pub")" >"$work/allowed"
git config --global init.defaultBranch main
git config --global gpg.format ssh
git config --global gpg.ssh.allowedSignersFile "$work/allowed"
git config --global user.name Maintainer
git config --global user.email dev@example.com
git config --global commit.gpgsign false

url="https://github.com/LinuxHello/linux-hello.git"
git init -q --bare "$work/origin.git"
git clone -q "$work/origin.git" "$work/clone" 2>/dev/null
c() { git -C "$work/clone" commit -q --allow-empty -m "$1"; git -C "$work/clone" push -q origin main; }
c $'signed off\n\nSigned-off-by: Maintainer <dev@example.com>'
c $'lead merge one (#1)\n\nAssisted-by: Claude Code (model)'
c $'lead merge two (#2)\n\nAssisted-by: Claude Code (model)'
git -C "$work/clone" remote set-url origin "$url"
git -C "$work/clone" config "url.$work/origin.git.insteadOf" "$url"
export CLONE_DIR="$work/clone"
run() { status=0; out="$(bash "$here/certify.sh" "$@" 2>&1)" || status=$?; }
tags() { git -C "$work/origin.git" tag -l 'dco-certified-*'; }

# 1. No signing key: refused before anything is tagged.
run
if [[ $status != 0 ]] && grep -q 'must be signed' <<<"$out" && [[ -z "$(tags)" ]]; then ok "refuses a clone that cannot sign"; else nok "no key" "status $status: $out"; fi
git -C "$work/clone" config user.signingkey "$work/key.pub"

# 2. Certifies the two Lead merges: one signed annotated tag at main, listing them, with the sign-off.
run
t=$(tags)
msg=$(git -C "$work/origin.git" tag -l --format='%(contents)' "$t")
if [[ $status == 0 ]] && [[ $(wc -l <<<"$t") == 1 ]] && [[ "$t" == dco-certified-* ]] \
   && [[ "$(git -C "$work/origin.git" cat-file -t "$t")" == tag ]] \
   && [[ "$(git -C "$work/origin.git" rev-parse "$t^{commit}")" == "$(git -C "$work/origin.git" rev-parse main)" ]] \
   && git -C "$work/clone" verify-tag "$t" >/dev/null 2>&1 \
   && grep -q 'lead merge one (#1)' <<<"$msg" && grep -q 'lead merge two (#2)' <<<"$msg" && ! grep -q '  .* signed off$' <<<"$msg" \
   && grep -qx 'Signed-off-by: Maintainer <dev@example.com>' <<<"$msg"
then ok "tags main with a signed annotated tag that lists the uncertified commits and carries the sign-off"; else nok "certify" "status $status: $out"$'\n'"$t"$'\n'"$msg"; fi

# 3. Nothing new: no second tag.
run
if [[ $status == 0 ]] && grep -q 'no tag' <<<"$out" && [[ $(tags | wc -l) == 1 ]]; then ok "does nothing when everything on main is certified"; else nok "idempotent" "status $status: $out"; fi

# 4. A later Lead merge on the same day: a second tag with a suffix, listing only the new commit.
git -C "$work/clone" config --unset "url.$work/origin.git.insteadOf"; git -C "$work/clone" remote set-url origin "$work/origin.git"
git -C "$work/clone" pull -q origin main
c $'lead merge three (#3)\n\nAssisted-by: Claude Code (model)'
git -C "$work/clone" remote set-url origin "$url"; git -C "$work/clone" config "url.$work/origin.git.insteadOf" "$url"
run
t2=$(tags | grep -- '-2$' || true)
msg2=$(git -C "$work/origin.git" tag -l --format='%(contents)' "$t2" 2>/dev/null || true)
if [[ $status == 0 ]] && [[ -n "$t2" ]] && grep -q 'lead merge three (#3)' <<<"$msg2" && ! grep -q 'lead merge one' <<<"$msg2"
then ok "a second certification the same day gets its own tag and lists only the new commits"; else nok "second tag" "status $status: $out"$'\n'"$(tags)"; fi

# 5. A clone of another repository is refused.
run linux-hello-architecture
if [[ $status != 0 ]] && grep -q 'not of LinuxHello/linux-hello-architecture' <<<"$out"; then ok "refuses a clone of a different repository"; else nok "wrong clone" "status $status: $out"; fi

echo "$pass passed, $fail failed"
[[ $fail -eq 0 ]]
