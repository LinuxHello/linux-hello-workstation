#!/usr/bin/env bash
# shellcheck disable=SC2015  # ok() always succeeds, so "test && ok || nok" never runs both
# Tests for merge-rules.sh with a fake gh that serves fixtures and records writes. Never calls GitHub.
#   bash scripts/test-merge-rules.sh
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/fx"
pass=0; fail=0
ok()  { pass=$((pass + 1)); echo "ok   $1"; }
nok() { fail=$((fail + 1)); echo "FAIL $1"; local d="${2:-}"; echo "     ${d//$'\n'/$'\n'     }"; }
unset ORG REPO OWNER CLONE_DIR

# Fixtures are files named after the API path with / turned into _. Writes go to $work/writes
# as "<METHOD> <path> <body on one line>".
cat >"$work/bin/gh" <<EOF
#!/usr/bin/env bash
fx="$work/fx"
[[ "\$*" == "auth status" ]] && exit 0
method=GET; jqf=""; path=""
while [[ \$# -gt 0 ]]; do
  case "\$1" in
    api) ;; -X) method=\$2; shift ;; --jq) jqf=\$2; shift ;; --silent) ;; --input) shift ;;
    *) path=\$1 ;;
  esac; shift
done
if [[ "\$method" != GET ]]; then echo "\$method \$path \$(jq -c .)" >>"$work/writes"; exit 0; fi
f="\$fx/\${path//\//_}"; [[ -f "\$f" ]] || { echo "no fixture \$path" >&2; exit 1; }
if [[ -n "\$jqf" ]]; then jq -r "\$jqf" "\$f"; else cat "\$f"; fi
EOF
chmod +x "$work/bin/gh"

repo_fx() { # <repo> <squash> <merge> <rebase>
  printf '{"default_branch":"main","allow_squash_merge":%s,"allow_merge_commit":%s,"allow_rebase_merge":%s}' "$2" "$3" "$4" \
    >"$work/fx/repos_LinuxHello_$1"
}
ruleset_fx() { # <repo> <id> <include> <rules json>
  printf '{"id":%s,"name":"main","target":"branch","enforcement":"active","bypass_actors":[],"conditions":{"ref_name":{"include":["%s"],"exclude":[]}},"rules":%s}' \
    "$2" "$3" "$4" >"$work/fx/repos_LinuxHello_$1_rulesets_$2"
}
list_fx() { # <repo> <json list>
  echo "$2" >"$work/fx/repos_LinuxHello_$1_rulesets"
}
run() { : >"$work/writes"; status=0; out="$(PATH="$work/bin:$PATH" bash "$here/merge-rules.sh" "$@" 2>&1)" || status=$?; }

unsigned='[{"type":"deletion"},{"type":"pull_request","parameters":{"allowed_merge_methods":["merge","squash","rebase"]}}]'
clean='[{"type":"deletion"},{"type":"required_signatures"},{"type":"pull_request","parameters":{"allowed_merge_methods":["squash"]}}]'

# 1. A repository without the signed-commits rule and with three merge methods: both are changed.
repo_fx lh true true true
ruleset_fx lh 7 '~DEFAULT_BRANCH' "$unsigned"
ruleset_fx lh 8 'refs/tags/v*' '[{"type":"required_signatures"}]'
list_fx lh '[{"id":7,"target":"branch","enforcement":"active"},{"id":8,"target":"tag","enforcement":"active"}]'
run lh
put=$(grep '^PUT repos/LinuxHello/lh/rulesets/7 ' "$work/writes" | cut -d' ' -f3- || true)
if [[ $status == 0 ]] && grep -q '^PATCH repos/LinuxHello/lh {"allow_squash_merge":true,"allow_merge_commit":false,"allow_rebase_merge":false}$' "$work/writes" \
   && [[ "$(jq '[.rules[] | select(.type=="required_signatures")] | length' <<<"$put")" == 1 ]] \
   && [[ "$(jq -c '.rules[] | select(.type=="pull_request") | .parameters.allowed_merge_methods' <<<"$put")" == '["squash"]' ]] \
   && [[ "$(jq -c '[.rules[].type]' <<<"$put")" == '["deletion","pull_request","required_signatures"]' ]] \
   && ! grep -q 'rulesets/8' "$work/writes"
then ok "requires signed commits, sets squash only, keeps the other rules and leaves the tag ruleset alone"; else nok "changes a repository" "status $status: $out"$'\n'"$(cat "$work/writes")"; fi

# 2. Already right, the signed-commits rule in any position: nothing is written.
repo_fx ok true false false
ruleset_fx ok 9 '~DEFAULT_BRANCH' "$clean"
list_fx ok '[{"id":9,"target":"branch","enforcement":"active"}]'
run ok
if [[ $status == 0 ]] && [[ ! -s "$work/writes" ]] && grep -q 'already' <<<"$out"
then ok "is idempotent: a repository already set is not written"; else nok "idempotent" "status $status: $out"$'\n'"$(cat "$work/writes")"; fi

# 3. Dry run: says what it would do, writes nothing.
run --dry-run lh
if [[ $status == 0 ]] && [[ ! -s "$work/writes" ]] && grep -q 'would .*requires signed commits' <<<"$out"
then ok "dry run writes nothing"; else nok "dry run" "status $status: $out"; fi

# 4. No active ruleset covers main: fail closed.
repo_fx none true false false
ruleset_fx none 10 'refs/heads/release' "$unsigned"
list_fx none '[{"id":10,"target":"branch","enforcement":"active"}]'
run none
if [[ $status != 0 ]] && grep -q 'no active ruleset covers main' <<<"$out"
then ok "fails when no active ruleset covers main"; else nok "no ruleset" "status $status: $out"; fi

# 5. The default branch is not main: fail before writing.
printf '{"default_branch":"master","allow_squash_merge":true,"allow_merge_commit":true,"allow_rebase_merge":true}' >"$work/fx/repos_LinuxHello_old"
run old
if [[ $status != 0 ]] && [[ ! -s "$work/writes" ]] && grep -q 'default branch is not main' <<<"$out"
then ok "refuses a repository whose default branch is not main"; else nok "default branch" "status $status: $out"; fi

echo "$pass passed, $fail failed"
[[ $fail -eq 0 ]]
