#!/usr/bin/env bash
# The maintainer's certification (ADR-0032, decision 3). Run it after reviewing main: running it is
# the certification. The Lead never runs it.
#
#   certify.sh [<repo> | <owner>/<repo>]
#
# Lists the commits on main since the last dco-certified-* tag that carry no Signed-off-by, then
# creates a signed annotated tag dco-certified-<date> at main and pushes it. The tag message lists
# those commits and ends with your Signed-off-by from `git config user.name` and `user.email`: your
# certification under the DCO (https://developercertificate.org/) for every commit the tag reaches.
# The clone is $CLONE_DIR, which defaults to ~/projects/<owner>/<repo>; the script refuses a clone
# whose origin is not that repository, and one that cannot sign. Its working tree is untouched.
set -euo pipefail

repo_arg=${1:-}
if [[ -n "$repo_arg" ]]; then
  if [[ "$repo_arg" == */* ]]; then ORG=${repo_arg%%/*}; REPO=${repo_arg#*/}; else REPO=$repo_arg; fi
fi
source "$(dirname "$0")/../common.sh"
slug="$ORG/$REPO"
g() { git -C "$CLONE_DIR" "$@"; }

origin=$(g config --get remote.origin.url 2>/dev/null) || die "$CLONE_DIR is not a clone with an origin remote; set CLONE_DIR=<a clone of $slug>"
path=${origin%.git}; path=${path//:/\/}
have=${path%/*}; have=${have##*/}/${path##*/}
[[ "${have,,}" == "${slug,,}" ]] || die "$CLONE_DIR is a clone of $have, not of $slug; set CLONE_DIR=<a clone of $slug>"
[[ -n "$(g config --get user.signingkey || true)" ]] || die "no user.signingkey in $CLONE_DIR: the certification tag must be signed"
name=$(g config user.name) || die "set git config user.name"
email=$(g config user.email) || die "set git config user.email"

g fetch -q --tags origin main
tip=$(g rev-parse origin/main)
exclude=()
while IFS= read -r t; do [[ -n "$t" ]] && exclude+=("^$t"); done \
  < <(g for-each-ref --format='%(*objectname)' 'refs/tags/dco-certified-*')
todo=()
while IFS= read -r c; do
  g log -1 --format=%B "$c" | grep -q '^Signed-off-by: ' || todo+=("$c")
done < <(g rev-list "$tip" "${exclude[@]}")
if [[ ${#todo[@]} -eq 0 ]]; then log "$slug: every commit on main is certified; no tag"; exit 0; fi

tag="dco-certified-$(date +%Y-%m-%d)"; n=2
while g rev-parse -q --verify "refs/tags/$tag" >/dev/null; do tag="dco-certified-$(date +%Y-%m-%d)-$n"; n=$((n + 1)); done

msg=$(
  echo "DCO certification of $slug up to $(g rev-parse --short "$tip")"
  echo
  echo "I certify the Developer Certificate of Origin 1.1 (https://developercertificate.org/)"
  echo "for every commit this tag reaches that carries no Signed-off-by of its own:"
  echo
  for c in "${todo[@]}"; do g log -1 --format='  %h %s' "$c"; done
  echo
  echo "Signed-off-by: $name <$email>"
)
log "$slug: certifying ${#todo[@]} commit(s) up to $(g rev-parse --short "$tip"):"
for c in "${todo[@]}"; do g log -1 --format='  %h %s' "$c"; done
g tag -s -m "$msg" "$tag" "$tip"
g push -q origin "refs/tags/$tag"
log "$slug: pushed the signed tag $tag"
