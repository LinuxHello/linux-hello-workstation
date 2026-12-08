#!/usr/bin/env bash
# Tests for scripts/next.sh with a stub backlog and a stub gh; needs bash.
#
#   scripts/test-next.sh
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
pass=0 fail=0
check() { if [[ "$2" == 0 ]]; then pass=$((pass + 1)); echo "ok   $1"; else fail=$((fail + 1)); echo "FAIL $1"; fi; }

mkdir -p "$work/bin"
cat > "$work/backlog.sh" <<'SH'
#!/usr/bin/env bash
cat <<'OUT'
Next in each lane for LinuxHello/linux-hello (rule: docs/project/backlog.md)

implement  implementer: code it from the brief
  #10   next    Something with a brief
brief      lead: write the implementation brief
  #20   next    Something to brief
spike      lead or contributor with the hardware: run the spike
  #30   next    A spike
review     lead reviews, maintainer merges
  #41   next    All PRs merged
  #42   next    A PR is open
  #43   next    No PR at all
stuck      lead: diagnose the failed run
  #50   next    A failed run
untriaged  lead: set one status: and one priority: label
  #60   next    No labels
OUT
SH
# gh api repos/<slug>/issues/<n>/timeline --jq <filter>: runs the script's own filter with jq over the
# fixture $work/timeline.<n>, or fails when there is no fixture. gh pr list --search answers with the
# Dependabot PRs a bare text search for 138 found on 2026-12-08, so a return to it fails the tests.
cat > "$work/bin/gh" <<'SH'
#!/usr/bin/env bash
if [[ "$1" == pr && "$2" == list ]]; then printf '515 OPEN\n519 OPEN\n'; exit 0; fi
[[ "$1" == api ]] || exit 1
path="" filter=""
shift
while [[ $# -gt 0 ]]; do
  case "$1" in --jq) filter=$2; shift ;; --paginate) ;; *) path=$1 ;; esac
  shift
done
[[ "$path" =~ ^repos/LinuxHello/linux-hello/issues/([0-9]+)/timeline$ ]] || exit 1
f="$STUB_DIR/timeline.${BASH_REMATCH[1]}"
[[ -f "$f" ]] || exit 1
jq -r "$filter" "$f"
SH
chmod +x "$work/backlog.sh" "$work/bin/gh"
export PATH="$work/bin:$PATH" STUB_DIR="$work"

# Timeline events: xref <number> <repo> <state> <merged_at|null> <is a PR: true|false>
xref() {
  local pr=null
  [[ "$5" == true ]] && pr="{\"merged_at\": $([[ "$4" == null ]] && echo null || echo "\"$4\"")}"
  printf '{"event":"cross-referenced","source":{"type":"issue","issue":{"number":%s,"state":"%s","repository":{"full_name":"%s"},"pull_request":%s}}}' "$1" "$3" "$2" "$pr"
}
lh=LinuxHello/linux-hello
# 41: two merged PRs (one referenced twice), an issue that mentions it, a merged PR in another repository.
printf '[%s,%s,%s,%s,%s,{"event":"labeled"}]' \
  "$(xref 165 $lh closed 2026-12-06T16:46:30Z true)" "$(xref 163 $lh closed 2026-12-06T20:21:14Z true)" \
  "$(xref 165 $lh closed 2026-12-06T16:46:30Z true)" "$(xref 132 $lh closed null false)" \
  "$(xref 75 LinuxHello/linux-hello-architecture closed 2026-12-04T11:34:47Z true)" > "$work/timeline.41"
# 42: one open PR, one merged PR, one PR closed without merging.
printf '[%s,%s,%s]' "$(xref 170 $lh open null true)" "$(xref 160 $lh closed 2026-12-01T10:00:00Z true)" \
  "$(xref 161 $lh closed null true)" > "$work/timeline.42"
# 43: only issues and another repository's PR reference it (the #138 case: no PR of this repository).
printf '[%s,%s]' "$(xref 210 $lh open null false)" "$(xref 75 LinuxHello/linux-hello-architecture closed 2026-12-04T11:34:47Z true)" > "$work/timeline.43"

out=$(bash "$here/next.sh" "$work/backlog.sh")

check "the_backlog_output_is_printed_unchanged" "$([[ "$(bash "$work/backlog.sh")" == "$(head -n "$(bash "$work/backlog.sh" | wc -l)" <<<"$out")" ]]; echo $?)"

# The "What to do:" block of one issue: its lines up to the next issue's.
block() { awk -v n="$1" '/^What to do:/ {on=1; next} on && $0 ~ "^  #" n "  " {f=1; print; next} on && f && /^  #[0-9]+  / {exit} on && f {print}' <<<"$out"; }

for n in 10 20 30 41 42 43 50 60; do
  check "issue_${n}_gets_a_you_decide_line" "$(grep -q 'You decide:' <<<"$(block "$n")"; echo $?)"
done

b41=$(block 41); b42=$(block 42); b43=$(block 43)
check "a_review_issue_with_only_merged_prs_says_close_it" "$(grep -q 'merged' <<<"$b41" && grep -q 'gh issue close 41' <<<"$b41" && ! grep -q 'make signoff' <<<"$b41"; echo $?)"
check "the_merged_prs_are_named_so_the_maintainer_can_check" "$(grep -q '#165' <<<"$b41" && grep -q '#163' <<<"$b41"; echo $?)"
check "a_review_issue_with_an_open_pr_names_it_and_the_signoff_command" "$(grep -q 'make signoff PR=170' <<<"$b42" && ! grep -q 'gh issue close' <<<"$b42"; echo $?)"
check "a_review_issue_with_no_pr_says_the_label_may_be_wrong" "$(grep -qi 'no pr' <<<"$b43" && grep -q 'triage.tsv' <<<"$b43"; echo $?)"
check "a_text_search_match_is_not_taken_for_a_linked_pr" "$(! grep -qE '#515|#519' <<<"$out"; echo $?)"
check "a_pr_in_another_repository_is_not_counted" "$(! grep -q '#75' <<<"$out"; echo $?)"
check "an_issue_that_references_it_is_not_counted_as_a_pr" "$(! grep -qE '#132|#210' <<<"$b41$b43"; echo $?)"
check "a_pr_referenced_twice_is_named_once" "$(grep -q '#165, #163\|#163, #165' <<<"$b41" && [[ $(grep -o '#165' <<<"$b41" | wc -l) -eq 1 ]]; echo $?)"
check "a_pr_closed_without_merging_is_neither_open_nor_merged" "$(! grep -q '#161' <<<"$b42"; echo $?)"

b20=$(block 20)
check "a_brief_issue_says_what_to_check_before_writing_one" "$(grep -q 'blocked' <<<"$b20" && grep -q 'make draft-brief ISSUE=20' <<<"$b20"; echo $?)"
check "a_brief_issue_says_to_set_the_status_to_ready_after_posting" "$(grep -q 'After you post it' <<<"$b20" && grep -q 'status ready' <<<"$b20" && grep -q 'not the comments' <<<"$b20"; echo $?)"

rm "$work/timeline.41" "$work/timeline.42" "$work/timeline.43"
out=$(bash "$here/next.sh" "$work/backlog.sh")
b42=$(block 42)
check "a_failing_gh_does_not_break_the_hints" "$(grep -q 'You decide:' <<<"$b42" && grep -q 'gh issue view 42' <<<"$b42" && ! grep -q 'nothing is left' <<<"$b42"; echo $?)"

echo "$pass passed, $fail failed"
[[ $fail -eq 0 ]]
