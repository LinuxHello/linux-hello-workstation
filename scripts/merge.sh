#!/usr/bin/env bash
# Certify and merge pull requests (ADR-0031, decisions 1 and 4). The maintainer runs this; the
# Lead never does.
#
#   merge.sh <pr> [<repo>]     certify and squash-merge one pull request of any class
#   merge.sh --ready [<repo>]  list every green class A pull request, then certify and merge them
#                              all with one confirmation
#
# The repository defaults to $ORG/$REPO (LinuxHello/linux-hello).
#
# A pull request is merged only if it is open, not a draft, not from a fork, and GitHub reports it
# CLEAN (every required check green, up to date with its base). The squash commit is the pull
# request's title and description, then the Assisted-by trailers of its commits, then your
# Signed-off-by from `git config user.name` and `user.email`. That line is your certification
# under the DCO (https://developercertificate.org/) for every commit of the pull request, and the
# dco check on main refuses a commit without it.
set -euo pipefail

ready=false
if [[ "${1:-}" == --ready ]]; then ready=true; shift; else pr=${1:-}; shift || true; fi
[[ -n "${1:-}" ]] && REPO=$1
source "$(dirname "$0")/../common.sh"
slug="$ORG/$REPO"
here="$(cd "$(dirname "$0")" && pwd)"
command -v gh >/dev/null || die "gh not installed"
gh auth status >/dev/null 2>&1 || die "gh not authenticated"
name=$(git config user.name) || die "set git config user.name"
email=$(git config user.email) || die "set git config user.email"
signoff="Signed-off-by: $name <$email>"

# Prints "ok" or the reason a pull request cannot be merged.
mergeable() {
  gh pr view "$1" --repo "$slug" --json state,isDraft,isCrossRepository,mergeStateStatus --jq '
    if .state != "OPEN" then "not open (\(.state))"
    elif .isDraft then "a draft"
    elif .isCrossRepository then "from a fork: its author signs off, then merge on GitHub"
    elif .mergeStateStatus != "CLEAN" then "not CLEAN (\(.mergeStateStatus)): checks failing or pending, or behind its base; the Lead updates it"
    else "ok" end'
}

merge_one() {
  local n=$1 title body trailers
  title=$(gh pr view "$n" --repo "$slug" --json title --jq .title)
  body=$(gh pr view "$n" --repo "$slug" --json body --jq .body)
  trailers=$(gh pr view "$n" --repo "$slug" --json commits --jq '.commits[].messageBody' |
    grep -E '^Assisted-by: ' | sort -u || true)
  body=$(printf '%s\n\n%s%s\n' "$body" "${trailers:+$trailers$'\n'}" "$signoff")
  gh pr merge "$n" --repo "$slug" --squash --subject "$title (#$n)" --body "$body"
  log "merged #$n: $title"
}

confirm() {
  echo "Merging certifies the DCO (https://developercertificate.org/) under your name for every commit listed."
  read -r -p "Have you reviewed them as their class requires, and do you certify them? Type yes: " answer
  [[ "$answer" == "yes" ]] || die "not certified; nothing merged"
}

if $ready; then
  mapfile -t prs < <(gh pr list --repo "$slug" --state open --json number,isDraft --jq '.[] | select(.isDraft | not) | .number')
  todo=()
  for n in "${prs[@]}"; do
    [[ "$(bash "$here/merge-class.sh" --pr "$n" "$REPO")" == A ]] || continue
    [[ "$(mergeable "$n")" == ok ]] || continue
    todo+=("$n")
  done
  if [[ ${#todo[@]} -eq 0 ]]; then log "no green class A pull request in $slug"; exit 0; fi
  log "green class A pull requests in $slug:"
  for n in "${todo[@]}"; do
    gh pr view "$n" --repo "$slug" --json number,title,files \
      --jq '"  #\(.number)  \(.title)\n" + ([.files[].path] | map("        " + .) | join("\n"))'
  done
  confirm
  for n in "${todo[@]}"; do merge_one "$n"; done
  exit 0
fi

[[ "${pr:-}" =~ ^[0-9]+$ ]] || die "usage: $0 <pr> [<repo>] | --ready [<repo>]"
why=$(mergeable "$pr"); [[ "$why" == ok ]] || die "PR #$pr is $why"
class=$(bash "$here/merge-class.sh" --pr "$pr" "$REPO")
gh pr view "$pr" --repo "$slug" --json number,title,commits \
  --jq '"#\(.number)  \(.title)\n" + ([.commits[] | "  " + .oid[0:7] + "  " + .messageHeadline] | join("\n"))'
case "$class" in
  A) echo "Class A, routine: check that only lockfiles or documentation changed." ;;
  B) echo "Class B, code to a brief: read the acceptance table and its proof." ;;
  C) echo "Class C, security or a decision: review the change itself." ;;
esac
confirm
merge_one "$pr"
