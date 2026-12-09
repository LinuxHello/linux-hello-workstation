#!/usr/bin/env bash
# The merge class of a pull request (ADR-0031, decision 4), from the files it changes.
#
#   merge-class.sh                     reads one changed path per line on stdin, prints A, B or C
#   merge-class.sh --pr <n> [<repo>]   the same for an open pull request (default: $ORG/$REPO)
#
# A  routine: only Cargo.lock files, Markdown outside adr/ and outside the rule documents, and
#    files under docs/ outside docs/security/. Merged in a batch with `make merge-ready`.
# C  security and decisions: anything that touches a security boundary, a CI gate, a dependency
#    declaration, an ADR or the project's rules. The maintainer reviews the change itself.
# B  everything else: code to a brief. The maintainer reads the acceptance table.
# Fail closed: no files, or a path this script cannot judge, is never A; an unknown path is B
# unless a C rule matches.
set -euo pipefail

class_c() {
  case "$1" in
    security/* | policy/* | crates/pam-linuxhello/* | crates/linuxhello-tpm-provider/*) return 0 ;;
    .github/* | scripts/ci/* | deny.toml | rust-toolchain | rust-toolchain.toml) return 0 ;;
    Cargo.toml | */Cargo.toml) return 0 ;;
    adr/* | architecture | docs/security/*) return 0 ;;
    AGENTS.md | CONTRIBUTING.md | GOVERNANCE.md | SECURITY.md | CLAUDE.md | .claude/*) return 0 ;;
    *dco*) return 0 ;;
  esac
  return 1
}
class_a() {
  case "$1" in
    Cargo.lock | */Cargo.lock) return 0 ;;
    docs/*) return 0 ;;
    *.md) return 0 ;;
  esac
  return 1
}

classify() {
  local path any=false all_a=true
  while IFS= read -r path; do
    [[ -n "$path" ]] || continue
    any=true
    if class_c "$path"; then echo C; return; fi
    class_a "$path" || all_a=false
  done
  if ! $any; then echo C; return; fi
  if $all_a; then echo A; else echo B; fi
}

if [[ "${1:-}" == --pr ]]; then
  pr=${2:-}; [[ "$pr" =~ ^[0-9]+$ ]] || { echo "usage: $0 --pr <n> [<repo>]" >&2; exit 2; }
  [[ -n "${3:-}" ]] && REPO=$3
  source "$(dirname "$0")/../common.sh"
  # gh lists at most 100 files; a larger pull request is C, not a guess.
  files=$(gh pr view "$pr" --repo "$ORG/$REPO" --json files --jq '.files[].path')
  if [[ $(wc -l <<<"$files") -ge 100 ]]; then echo C; exit 0; fi
  classify <<<"$files"
else
  classify
fi
