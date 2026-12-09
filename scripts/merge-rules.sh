#!/usr/bin/env bash
# Set main's merge rules to what certification at merge needs (ADR-0031, decision on linux-hello#539).
# Run by the maintainer with his own gh login; idempotent; prints each change.
#
#   merge-rules.sh [--dry-run] [<repo> ...]
#
# Repositories default to linux-hello, linux-hello-architecture and linux-hello-workstation in $ORG.
# For each one:
#   1. The repository allows squash merges only.
#   2. Every active branch ruleset that covers main drops "require signed commits" and allows
#      squash only in its pull request rule.
# GitHub signs every squash commit it makes, so main still holds only signed commits; the dco
# check on main still refuses one without the maintainer's Signed-off-by. Rulesets on tags (release
# tags) are not touched. To undo, add {"type": "required_signatures"} back to the ruleset.
set -euo pipefail
source "$(dirname "$0")/../common.sh"

dry_run=false
if [[ "${1:-}" == "--dry-run" ]]; then dry_run=true; shift; fi
repos=("$@")
[[ ${#repos[@]} -gt 0 ]] || repos=(linux-hello linux-hello-architecture linux-hello-workstation)

command -v gh >/dev/null || die "gh not installed"
command -v jq >/dev/null || die "jq not installed"
gh auth status >/dev/null 2>&1 || die "gh not authenticated"

change() { # <description> <method> <path> [json on stdin]
  local what=$1 method=$2 path=$3
  if $dry_run; then log "would $what"; cat >/dev/null; return; fi
  gh api -X "$method" "$path" --silent --input - || die "could not $what"
  log "$what"
}

for r in "${repos[@]}"; do
  slug="$ORG/$r"
  info=$(gh api "repos/$slug") || die "could not read $slug"
  [[ "$(jq -r .default_branch <<<"$info")" == main ]] || die "$slug: the default branch is not main; nothing changed"

  if [[ "$(jq -c '[.allow_squash_merge, .allow_merge_commit, .allow_rebase_merge]' <<<"$info")" == '[true,false,false]' ]]; then
    log "$slug: squash merges only already"
  else
    jq -n '{allow_squash_merge: true, allow_merge_commit: false, allow_rebase_merge: false}' \
      | change "$slug: allow squash merges only" PATCH "repos/$slug"
  fi

  ids=$(gh api "repos/$slug/rulesets" --jq '.[] | select(.target == "branch" and .enforcement == "active") | .id') \
    || die "could not list the rulesets of $slug"
  found=false
  for id in $ids; do
    rs=$(gh api "repos/$slug/rulesets/$id") || die "could not read ruleset $id of $slug"
    # Covers main: the default branch or main named outright.
    jq -e '.conditions.ref_name.include | any(. == "~DEFAULT_BRANCH" or . == "refs/heads/main" or . == "~ALL")' <<<"$rs" >/dev/null || continue
    found=true
    wanted=$(jq '{name, target, enforcement, conditions, bypass_actors,
                  rules: [.rules[] | select(.type != "required_signatures")
                          | if .type == "pull_request" then .parameters.allowed_merge_methods = ["squash"] else . end]}' <<<"$rs")
    current=$(jq '{name, target, enforcement, conditions, bypass_actors, rules}' <<<"$rs")
    if [[ "$(jq -S . <<<"$wanted")" == "$(jq -S . <<<"$current")" ]]; then
      log "$slug: ruleset '$(jq -r .name <<<"$rs")' already has no signed-commits rule and squash only"
    else
      change "$slug: ruleset '$(jq -r .name <<<"$rs")' drops required signatures, squash only" PUT "repos/$slug/rulesets/$id" <<<"$wanted"
    fi
  done
  $found || die "$slug: no active ruleset covers main; nothing to change there"
done
