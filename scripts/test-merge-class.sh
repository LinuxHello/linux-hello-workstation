#!/usr/bin/env bash
# Tests for scripts/merge-class.sh: which changes are routine (A), code to a brief (B), or need
# the maintainer's review (C). Needs bash only.
#
#   scripts/test-merge-class.sh
set -uo pipefail
mc="$(cd "$(dirname "$0")" && pwd)/merge-class.sh"
pass=0 fail=0
expect() { # name, wanted class, paths...
  local name=$1 want=$2; shift 2
  local got; got=$(printf '%s\n' "$@" | bash "$mc")
  if [[ "$got" == "$want" ]]; then echo "ok   $name"; pass=$((pass + 1)); else echo "FAIL $name (got $got, wanted $want)"; fail=$((fail + 1)); fi
}

expect lockfiles_only_are_routine A Cargo.lock plasma/Cargo.lock crates/linuxhello-agent/fuzz/Cargo.lock
expect docs_and_readme_are_routine A docs/project/backlog.md README.md
expect a_rust_source_is_code_to_a_brief B crates/linuxhello-agent/src/lib.rs
expect a_lockfile_with_code_is_code_to_a_brief B Cargo.lock crates/linuxhello-cli/src/main.rs
expect a_dependency_declaration_needs_review C crates/linuxhello-cli/Cargo.toml Cargo.lock
expect the_workspace_manifest_needs_review C Cargo.toml
expect security_files_need_review C security/udev/71-linuxhello-session-key.rules
expect the_pam_module_needs_review C crates/pam-linuxhello/src/lib.rs
expect the_tpm_provider_needs_review C crates/linuxhello-tpm-provider/src/seal.rs
expect policy_needs_review C policy/default.toml
expect a_workflow_needs_review C .github/workflows/ci.yml
expect a_ci_script_needs_review C scripts/ci/repo-hygiene.sh
expect the_toolchain_needs_review C rust-toolchain.toml
expect an_adr_needs_review C adr/0031-lead-works-under-standing-rules.md
expect the_architecture_pin_needs_review C architecture
expect security_docs_need_review C docs/security/threat-model.md
expect the_rule_documents_need_review C AGENTS.md
expect contributing_needs_review C CONTRIBUTING.md
expect the_dco_check_needs_review C scripts/dco-check.sh
expect one_review_path_makes_the_whole_pull_request_c C README.md docs/x.md deny.toml
expect no_files_is_never_routine C
expect an_unknown_file_is_not_routine B Makefile

echo "$pass passed, $fail failed"
((fail == 0))
