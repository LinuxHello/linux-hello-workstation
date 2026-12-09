#!/usr/bin/env bash
# The Lead's merge (ADR-0032, decision 1): squash-merge one green pull request into main without a
# Signed-off-by. The squash commit carries the pull request's Assisted-by trailers, so the dco
# check on main accepts it as awaiting the maintainer's certification (make certify).
#
#   lead-merge.sh <pr> [<repo>]
#
# The repository defaults to $ORG/$REPO (LinuxHello/linux-hello). A pull request is merged only if
# it is open, not a draft, not from a fork, GitHub reports it CLEAN (every required check green, up
# to date with its base), at least one of its commits has an Assisted-by trailer, and it changes
# none of the files that govern this process: those the maintainer merges himself (decision 5).
set -euo pipefail

pr=${1:-}
[[ -n "${2:-}" ]] && REPO=$2
source "$(dirname "$0")/../common.sh"
slug="$ORG/$REPO"
[[ "$pr" =~ ^[0-9]+$ ]] || die "usage: $0 <pr> [<repo>]"
command -v gh >/dev/null || die "gh not installed"
gh auth status >/dev/null 2>&1 || die "gh not authenticated"

# The dco check, the release gate and the merge and certification tools, in each repository.
governing='^(scripts/ci/dco-check\.sh|scripts/dco-check\.sh|scripts/ci/test-dco-check\.sh|scripts/test-dco-check\.sh|\.github/workflows/(ci|dco|release)\.yml|scripts/(lead-merge|certify|merge|merge-rules)\.sh|ruleset-main\.json)$'

info=$(gh pr view "$pr" --repo "$slug" --json state,isDraft,isCrossRepository,mergeStateStatus,title,body,commits,files)
why=$(jq -r '
  if .state != "OPEN" then "not open (\(.state))"
  elif .isDraft then "a draft"
  elif .isCrossRepository then "from a fork"
  elif .mergeStateStatus != "CLEAN" then "not CLEAN (\(.mergeStateStatus)): checks failing or pending, or behind its base"
  else "ok" end' <<<"$info")
[[ "$why" == ok ]] || die "PR #$pr is $why; not merged"

trailers=$(jq -r '.commits[].messageBody' <<<"$info" | grep -E '^Assisted-by: ' | sort -u || true)
[[ -n "$trailers" ]] || die "PR #$pr has no commit with an Assisted-by trailer: it is not the Lead's to merge (make merge)"

hits=$(jq -r '.files[].path' <<<"$info" | grep -E "$governing" || true)
[[ -z "$hits" ]] || die "PR #$pr changes files that govern merging and certification; the maintainer merges it (ADR-0032, decision 5):"$'\n'"$hits"

title=$(jq -r .title <<<"$info")
body=$(printf '%s\n\n%s\n' "$(jq -r .body <<<"$info")" "$trailers")
gh pr merge "$pr" --repo "$slug" --squash --subject "$title (#$pr)" --body "$body"
log "merged #$pr: $title (awaits certification)"
