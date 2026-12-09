#!/usr/bin/env bash
# shellcheck disable=SC2015  # ok() always succeeds, so "test && ok || nok" never runs both
# Tests for lead-merge.sh with a fake gh that serves one pull request and records the merge. Never
# calls GitHub.
#   bash scripts/test-lead-merge.sh
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin"
pass=0; fail=0
ok()  { pass=$((pass + 1)); echo "ok   $1"; }
nok() { fail=$((fail + 1)); echo "FAIL $1"; local d="${2:-}"; echo "     ${d//$'\n'/$'\n'     }"; }
unset ORG REPO OWNER CLONE_DIR

cat >"$work/bin/gh" <<EOF
#!/usr/bin/env bash
case "\$*" in
  "auth status") ;;
  "pr view "*) cat "$work/pr.json" ;;
  "pr merge "*) printf '%s\n' "\$@" >"$work/merge" ;;
  *) echo "unexpected gh \$*" >&2; exit 1 ;;
esac
EOF
chmod +x "$work/bin/gh"

pr_fx() { # <mergeStateStatus> <isDraft> <isCrossRepository> <commit body> <file>
  jq -n --arg m "$1" --argjson d "$2" --argjson x "$3" --arg b "$4" --arg f "$5" \
    '{state: "OPEN", isDraft: $d, isCrossRepository: $x, mergeStateStatus: $m, title: "Do a thing",
      body: "What and why.", commits: [{messageBody: $b}, {messageBody: $b}], files: [{path: $f}]}' >"$work/pr.json"
}
run() { rm -f "$work/merge"; status=0; out="$(PATH="$work/bin:$PATH" bash "$here/lead-merge.sh" "$@" 2>&1)" || status=$?; }
lead=$'Explain.\n\nAssisted-by: Claude Code (model)\nCo-Authored-By: Claude <noreply@example.com>'

# 1. A green pull request of the Lead: squash-merged, the trailer once, no Signed-off-by.
pr_fx CLEAN false false "$lead" crates/x/src/lib.rs
run 12
if [[ $status == 0 ]] && grep -qx -- '--squash' "$work/merge" && grep -qx 'Do a thing (#12)' "$work/merge" \
   && [[ "$(grep -c '^Assisted-by: Claude Code (model)$' "$work/merge")" == 1 ]] && ! grep -q 'Signed-off-by' "$work/merge" \
   && grep -q -- '--repo' "$work/merge" && grep -qx 'LinuxHello/linux-hello' "$work/merge"
then ok "merges a green Lead pull request with its Assisted-by trailer and no Signed-off-by"; else nok "green merge" "status $status: $out"$'\n'"$(cat "$work/merge" 2>/dev/null)"; fi

# 2. Not CLEAN, a draft, from a fork: refused, nothing merged.
for c in "BLOCKED false false" "CLEAN true false" "CLEAN false true"; do
  read -r m d x <<<"$c"; pr_fx "$m" "$d" "$x" "$lead" crates/x/src/lib.rs; run 12
  if [[ $status != 0 ]] && [[ ! -e "$work/merge" ]]; then ok "refuses a pull request that is $m/draft=$d/fork=$x"; else nok "refusal $c" "status $status: $out"; fi
done

# 3. No Assisted-by trailer: not the Lead's to merge.
pr_fx CLEAN false false $'A person wrote this.\n\nSigned-off-by: P <p@example.org>' crates/x/src/lib.rs
run 12
if [[ $status != 0 ]] && [[ ! -e "$work/merge" ]] && grep -q 'not the Lead' <<<"$out"; then ok "refuses a pull request without an Assisted-by trailer"; else nok "no trailer" "status $status: $out"; fi

# 4. Files that govern merging and certification: the maintainer merges those.
for f in scripts/ci/dco-check.sh scripts/dco-check.sh .github/workflows/release.yml .github/workflows/ci.yml .github/workflows/dco.yml scripts/certify.sh scripts/lead-merge.sh ruleset-main.json; do
  pr_fx CLEAN false false "$lead" "$f"; run 12
  if [[ $status != 0 ]] && [[ ! -e "$work/merge" ]] && grep -q 'maintainer merges it' <<<"$out"; then ok "refuses a pull request that changes $f"; else nok "governing $f" "status $status: $out"; fi
done

# 5. Another repository by name; bad usage.
pr_fx CLEAN false false "$lead" docs/x.md
run 3 linux-hello-architecture
if [[ $status == 0 ]] && grep -qx 'LinuxHello/linux-hello-architecture' "$work/merge"; then ok "merges in another repository named by its short name"; else nok "other repo" "status $status: $out"; fi
run abc
if [[ $status != 0 ]] && grep -q 'usage:' <<<"$out"; then ok "a non-numeric PR is a usage error"; else nok "usage" "status $status: $out"; fi

echo "$pass passed, $fail failed"
[[ $fail -eq 0 ]]
