#!/usr/bin/env bash
# Fast unit & characterization tests for mk modules, CLI contract, adoption, and sample-bin.
set -euo pipefail

unit_assert_eq() {
    local label="$1" expected="$2" actual="$3"
    if [ "$expected" != "$actual" ]; then
        printf 'FAIL [%s]\n  expected: %s\n  actual:   %s\n' "$label" "$expected" "$actual" >&2
        return 1
    fi
    printf 'ok           unit: %s\n' "$label"
}

unit_assert_contains() {
    local label="$1" needle="$2" haystack="$3"
    if ! grep -qF -- "$needle" <<<"$haystack"; then
        printf 'FAIL [%s]: expected %s in output\n' "$label" "$needle" >&2
        return 1
    fi
    printf 'ok           unit: %s\n' "$label"
}

unit_run_in_dir() { local dir="$1"; shift; (cd "$dir" && "$@"); }

unit_assert_fails_with() {
    local label="$1" marker="$2" out rc=0
    shift 2
    out="$("$@" 2>&1)" || rc=$?
    if [ "$rc" -eq 0 ]; then printf 'FAIL [%s]: expected non-zero exit\n' "$label" >&2; return 1; fi
    unit_assert_contains "$label" "$marker" "$out"
}

load_mk_modules() {
    local root="$1"
    # shellcheck disable=SC1091  # dynamic repo root path
    . "$root/.mk/catalog.sh"
    # shellcheck disable=SC1091
    . "$root/.mk/core.sh"
    # shellcheck disable=SC1091
    . "$root/.mk/tools.sh"
    # shellcheck disable=SC1091
    . "$root/.mk/mutants.sh"
    # shellcheck disable=SC1091
    . "$root/.mk/mutants_plan.sh"
    # shellcheck disable=SC1091
    . "$root/.mk/gates.sh"
    # shellcheck disable=SC1091
    . "$root/.mk/nightly.sh"
}

test_spec_and_alias_helpers() {
    local root="$1"
    (
        load_mk_modules "$root"
        unit_assert_eq "spec_crate" "dioxus-cli" "$(spec_crate 'dioxus-cli@0.7.10:dx')"
        unit_assert_eq "spec_ver" "0.7.10" "$(spec_ver 'dioxus-cli@0.7.10:dx')"
        unit_assert_eq "spec_tool with bin" "dioxus-cli:dx" "$(spec_tool 'dioxus-cli@0.7.10:dx')"
        unit_assert_eq "spec_tool plain" "cargo-deny" "$(spec_tool 'cargo-deny@0.21.0')"
        unit_assert_eq "tool_bin typos-cli" "typos" "$(tool_bin typos-cli)"
        unit_assert_eq "tool_bin echoes" "cargo-echoes" "$(tool_bin echoes)"
        unit_assert_eq "tool_bin modula" "cargo-modula" "$(tool_bin modula)"
        unit_assert_eq "tool_bin zizmor" "zizmor" "$(tool_bin zizmor)"
        unit_assert_eq "tool_bin cargo-deny" "cargo-deny" "$(tool_bin cargo-deny)"
        unit_assert_eq "SKIP_RC" "78" "$SKIP_RC"
        unit_assert_eq "normalize_cmd_alias toml" "tombi" "$(normalize_cmd_alias toml)"
        unit_assert_eq "normalize_cmd_alias modularity" "modula" "$(normalize_cmd_alias modularity)"
        unit_assert_eq "normalize_cmd_alias hack" "powerset" "$(normalize_cmd_alias hack)"
        unit_assert_eq "normalize_cmd_alias cov" "coverage" "$(normalize_cmd_alias cov)"
    )
}

test_budget_and_kv_helpers() {
    local root="$1" tmp="$2"
    (
        load_mk_modules "$root"
        local allows_sample kv_file="$tmp/mk.local"
        allows_sample=$'[workspace.lints.clippy]\n# commented = "allow"\nfoo = "allow"\nbar = "warn"'
        unit_assert_eq "lint_allows ignores comments" "[lints.clippy] foo" "$(lint_allows <<<"$allows_sample")"
        allows_sample=$'[workspace.lints.clippy]\nfoo = \'allow\'\nbar =\t"allow"\nbaz = { level = "allow", priority = -1 }'
        unit_assert_eq "lint_allows reads single-quoted and tab-aligned allows" $'[lints.clippy] bar\n[lints.clippy] baz\n[lints.clippy] foo' "$(lint_allows <<<"$allows_sample")"
        CI=1 mutants_compute_budget 1 8
        unit_assert_eq "budget in-place CI jobs" "1" "$_MK_M_JOBS"
        unit_assert_eq "budget in-place CI threads" "8" "$_MK_M_THREADS"
        CI="" MUTANTS_JOBS="" mutants_compute_budget 0 8
        unit_assert_eq "budget local jobs" "1" "$_MK_M_JOBS"
        unit_assert_eq "budget local threads" "4" "$_MK_M_THREADS"
        # shellcheck disable=SC2329  # invoked indirectly via unit_assert_fails_with
        _check_mutants_guard() { export "$1=$2"; "$3" 0 8; }
        unit_assert_fails_with "budget rejects zero MUTANTS_JOBS" "MUTANTS_JOBS must be a positive integer" _check_mutants_guard MUTANTS_JOBS 0 mutants_compute_budget
        unit_assert_fails_with "budget rejects non-numeric MUTANTS_JOBS" "MUTANTS_JOBS must be a positive integer" _check_mutants_guard MUTANTS_JOBS abc mutants_compute_budget
        unit_assert_fails_with "validate_mutants_env rejects >100 mem pct" "MUTANTS_MIN_FREE_MEM_PCT must be an integer 0..=100" _check_mutants_guard MUTANTS_MIN_FREE_MEM_PCT 101 validate_mutants_env
        unit_assert_fails_with "validate_mutants_env rejects negative disk gb" "MUTANTS_MIN_FREE_DISK_GB must be a non-negative integer" _check_mutants_guard MUTANTS_MIN_FREE_DISK_GB -1 validate_mutants_env
        printf 'COVERAGE_FAIL_UNDER_LINES="90"\n' >"$kv_file"
        upsert_kv_line "$kv_file" COVERAGE_FAIL_UNDER_LINES '"95"' "# header"
        unit_assert_contains "upsert replaces existing key" 'COVERAGE_FAIL_UNDER_LINES="95"' "$(cat "$kv_file")"
        upsert_kv_line "$kv_file" ECHOES_MAX_REUSE '0'
        unit_assert_contains "upsert appends new key" 'ECHOES_MAX_REUSE=0' "$(cat "$kv_file")"
        unit_assert_eq "echoes_metric extracts count" "4" \
            "$(echoes_metric "0 duplicated groups, 4 approximate groups, 2 dependency reuse" "approximate groups")"
    )
}

test_cli_surface() {
    local root="$1" help_out list_out toml_out bin_out token
    help_out="$(unit_run_in_dir "$root" env NO_COLOR=1 ./mk help)"
    for token in "Usage: ./mk" "check-changed" "test-changed" "ci-fast" "ci-core" "mutants-plan" "coverage-uncovered" "coverage-baseline" "echoes-baseline" "unused-deps"; do
        unit_assert_contains "help contains $token" "$token" "$help_out"
    done
    list_out="$(unit_run_in_dir "$root" env NO_COLOR=1 ./mk --list)"
    for token in actions audit bench check check-changed ci ci-core ci-fast ci-nightly ci-nightly-checks ci-release commits cov coverage coverage-baseline coverage-uncovered deny doc dup duplication echoes echoes-baseline feature-powerset file-sizes fix fmt hack help large-files lint lints-inherit machete miri modula modula-audit modularity msrv mutants mutants-affected mutants-diff mutants-plan outdated powerset ratchet refquiem selftest semver setup shell stale-refs test test-changed test-fast tombi toml tools typos udeps unused-deps wasm watch local:docs_boundary local:runner_tests; do
        unit_assert_contains "--list contains $token" "$token" "$list_out"
    done
    unit_assert_fails_with "unknown task prints usage" "Usage: ./mk {" unit_run_in_dir "$root" env NO_COLOR=1 ./mk unknown-task-xyz
    toml_out="$(unit_run_in_dir "$root" env NO_COLOR=1 ./mk toml 2>&1)"
    unit_assert_contains "toml alias runs tombi" "files linted successfully" "$toml_out"
    bin_out="$(unit_run_in_dir "$root" cargo run -q -p sample-bin)"
    unit_assert_eq "sample-bin stdout golden" "10 + 20 = 30" "$bin_out"
}

test_mutants_plan_cli() {
    local root="$1"
    unit_assert_eq "mutants-plan full default" '{"mode":"full","mutants":5,"shards":1,"packages":["sample-bin","sample-lib"]}' \
        "$(unit_run_in_dir "$root" env NO_COLOR=1 ./mk mutants-plan --mode full)"
    unit_assert_eq "mutants-plan full sharded" '{"mode":"full","mutants":5,"shards":3,"packages":["sample-bin","sample-lib"]}' \
        "$(unit_run_in_dir "$root" env NO_COLOR=1 MUTANTS_TARGET_PER_SHARD=2 ./mk mutants-plan --mode full)"
    unit_assert_eq "mutants-plan full capped" '{"mode":"full","mutants":5,"shards":2,"packages":["sample-bin","sample-lib"]}' \
        "$(unit_run_in_dir "$root" env NO_COLOR=1 MUTANTS_TARGET_PER_SHARD=1 MUTANTS_MAX_SHARDS=2 ./mk mutants-plan --mode full)"
    unit_assert_fails_with "mutants-plan rejects invalid mode" "invalid --mode" unit_run_in_dir "$root" env NO_COLOR=1 ./mk mutants-plan --mode bogus
    unit_assert_fails_with "mutants-plan rejects zero target" "MUTANTS_TARGET_PER_SHARD must be a positive integer" \
        unit_run_in_dir "$root" env NO_COLOR=1 MUTANTS_TARGET_PER_SHARD=0 ./mk mutants-plan --mode full
    unit_assert_fails_with "mutants-plan rejects zero max shards" "MUTANTS_MAX_SHARDS must be a positive integer" \
        unit_run_in_dir "$root" env NO_COLOR=1 MUTANTS_MAX_SHARDS=0 ./mk mutants-plan --mode full
}

test_ratchet_and_adopt_cli() {
    local root="$1" tmp="$2" ratchet_dir="$2/ratchet-check" adopt_dir="$2/adopt-scratch"
    mkdir -p "$ratchet_dir" "$adopt_dir/src"
    cp "$root/mk" "$root/mk.versions" "$ratchet_dir/"
    cp -R "$root/.mk" "$ratchet_dir/.mk"
    printf 'COVERAGE_FAIL_UNDER_LINES="101"\n' >"$ratchet_dir/mk.local"
    unit_assert_fails_with "ratchet rejects >100 coverage" "COVERAGE_FAIL_UNDER_LINES must be an integer 0..=100" \
        unit_run_in_dir "$ratchet_dir" env NO_COLOR=1 ./mk ratchet
    printf 'COVERAGE_FAIL_UNDER_LINES="100"\nECHOES_MAX_APPROXIMATE="abc"\n' >"$ratchet_dir/mk.local"
    unit_assert_fails_with "ratchet rejects non-integer echoes max" "ECHOES_MAX_APPROXIMATE must be a non-negative integer" \
        unit_run_in_dir "$ratchet_dir" env NO_COLOR=1 ./mk ratchet

    printf '[package]\nname = "adopt-scratch"\nversion = "0.1.0"\nedition = "2024"\nlicense = "MIT"\n' >"$adopt_dir/Cargo.toml"
    printf '//! Scratch crate.\n' >"$adopt_dir/src/lib.rs"
    (cd "$adopt_dir" && cargo generate-lockfile --offline --quiet)
    unit_assert_contains "adopt dry-run plans mk" "would: add mk" "$(DRY_RUN=1 "$root/scripts/adopt.sh" "$adopt_dir")"
    [ ! -e "$adopt_dir/mk" ] || { printf 'FAIL [adopt dry-run wrote mk]\n' >&2; return 1; }
    DRY_RUN=0 "$root/scripts/adopt.sh" "$adopt_dir" >/dev/null
    unit_assert_contains "adopt second run is no-op" "0 change(s)" "$(DRY_RUN=0 "$root/scripts/adopt.sh" "$adopt_dir")"
    (
        cd "$adopt_dir"
        git init -q
        git add -A
        GIT_AUTHOR_NAME=selftest GIT_AUTHOR_EMAIL=selftest@invalid \
            GIT_COMMITTER_NAME=selftest GIT_COMMITTER_EMAIL=selftest@invalid \
            git -c commit.gpgsign=false commit -qm base
        git -c tag.gpgsign=false tag base
    )
    unit_assert_eq "mutants-plan diff clean" '{"mode":"diff","mutants":0,"shards":0,"packages":[]}' \
        "$(unit_run_in_dir "$adopt_dir" env NO_COLOR=1 MK_BASE=base ./mk mutants-plan --mode diff)"
    printf '\n// comment only\n' >>"$adopt_dir/src/lib.rs"
    unit_assert_eq "mutants-plan diff comment-only" '{"mode":"diff","mutants":0,"shards":0,"packages":["adopt-scratch"]}' \
        "$(unit_run_in_dir "$adopt_dir" env NO_COLOR=1 MK_BASE=base ./mk mutants-plan --mode diff)"
    printf '\npub fn broken( {\n' >>"$adopt_dir/src/lib.rs"
    unit_assert_fails_with "mutants-plan fails on parse error" "failed to parse" \
        unit_run_in_dir "$adopt_dir" env NO_COLOR=1 MK_BASE=base ./mk mutants-plan --mode diff
}

# Commits a two-crate workspace with the runner in $2 and tags it `base`.
unit_make_repo() {
    local root="$1" repo="$2" name
    for name in one two; do
        mkdir -p "$repo/crates/$name/src"
        printf '[package]\nname = "%s"\nversion = "1.0.0"\nedition = "2024"\nrust-version = "1.85"\n\n[lints]\nworkspace = true\n' "$name" >"$repo/crates/$name/Cargo.toml"
        printf '//! Fixture.\n' >"$repo/crates/$name/src/lib.rs"
    done
    printf '[workspace]\nresolver = "3"\nmembers = ["crates/one", "crates/two"]\n\n[workspace.lints.clippy]\ntodo = "allow"\n\n[workspace.lints.rust]\n\n[workspace.lints.rustdoc]\n' >"$repo/Cargo.toml"
    printf '/target\n' >"$repo/.gitignore"
    printf 'COVERAGE_FAIL_UNDER_LINES=50\nCOVERAGE_FAIL_UNDER_LINES=80\n' >"$repo/mk.local"
    cp "$root/mk" "$root/mk.versions" "$repo/"
    cp -R "$root/.mk" "$repo/.mk"
    (cd "$repo" && cargo generate-lockfile --offline --quiet)
    git -C "$repo" init -q
    unit_commit "$repo" "chore: base"
}

# Commits everything in repo $1 and moves its `base` tag there.
unit_commit() {
    git -C "$1" add -A
    git -C "$1" -c user.name=selftest -c user.email=selftest@invalid -c commit.gpgsign=false commit -qm "$2"
    git -C "$1" -c tag.gpgsign=false tag -f base >/dev/null
}

unit_mk() { (cd "$1" && shift && env NO_COLOR=1 MK_BASE="${UNIT_BASE:-base}" ./mk "$@"); }

test_failures_are_not_passes() {
    local root="$1" repo="$2/failures"
    unit_make_repo "$root" "$repo"
    printf 'LOCAL_OVERRIDES=(fmt=broken)\ntask_broken() { false; echo "kept going"; }\n' >>"$repo/mk.local"
    unit_assert_fails_with "a failing LOCAL_OVERRIDES task fails its gate" "own task 'broken'" unit_mk "$repo" fmt
    UNIT_BASE=no-such-ref unit_assert_fails_with "an MK_BASE that does not exist fails" "no-such-ref" unit_mk "$repo" ratchet
    UNIT_BASE="$(git -C "$repo" -c user.name=selftest -c user.email=selftest@invalid commit-tree -m unrelated 'HEAD^{tree}')" \
        unit_assert_fails_with "commits fails without a merge base" "no merge base with" unit_mk "$repo" commits
    printf 'not toml' >>"$repo/crates/two/Cargo.toml"
    printf '// changed\n' >>"$repo/crates/one/src/lib.rs"
    unit_assert_fails_with "mutants-plan fails when cargo metadata does" "CalledProcessError" unit_mk "$repo" mutants-plan
    unit_assert_fails_with "mutants-diff fails when cargo metadata does" "CalledProcessError" unit_mk "$repo" mutants-diff
    unit_assert_fails_with "test-changed fails when cargo metadata does" "CalledProcessError" unit_mk "$repo" test-changed
    unit_assert_fails_with "lints-inherit fails when cargo metadata does" "CalledProcessError" unit_mk "$repo" lints-inherit
}

# Whether the working tree of repo $2 counts as a docs-only diff, then its affected packages.
unit_scope() {
    (
        load_mk_modules "$1"
        cd "$2"
        export MK_BASE=base ROOT_DIR="$2"
        if docs_or_meta_only_diff; then echo docs-only; else echo code; fi
        affected_packages base
    ) | paste -sd' ' -
}

test_diff_scope() {
    local root="$1" repo="$2/scope" plan
    unit_make_repo "$root" "$repo"
    mkdir -p "$repo/docs"
    printf '# Two\n' >"$repo/crates/two/README.md"
    printf 'v1\n' >"$repo/CHANGELOG.md"
    printf '//! Fixture.\n#![doc = include_str!("../../../CHANGELOG.md")]\n' >"$repo/crates/one/src/lib.rs"
    unit_commit "$repo" "docs: add notes"
    printf 'v2\n' >"$repo/CHANGELOG.md"
    unit_assert_eq "a root file compiled into a crate is code" "code" "$(unit_scope "$root" "$repo")"
    git -C "$repo" checkout -q -- CHANGELOG.md
    printf 'fn main() {}\n' >"$repo/docs/example.rs"
    unit_assert_eq "Rust under docs/ is code" "code" "$(unit_scope "$root" "$repo")"
    rm "$repo/docs/example.rs"
    git -C "$repo" mv crates/two/README.md docs/two.md
    unit_assert_eq "a file moved out of a crate affects that crate" "code two" "$(unit_scope "$root" "$repo")"

    repo="$2/scope-outer/workspace"
    unit_make_repo "$root" "$repo"
    rm -rf "$repo/.git"
    git -C "$2/scope-outer" init -q
    unit_commit "$2/scope-outer" "chore: nest"
    git -C "$2/scope-outer" config diff.mnemonicPrefix true
    printf '\n/// Doubles.\npub fn double(x: usize) -> usize {\n    x * 2\n}\n' >>"$repo/crates/one/src/lib.rs"
    plan="$(unit_mk "$repo" mutants-plan)"
    unit_assert_contains "mutants-plan finds mutants in a nested workspace under any diff prefix setting" '"shards":1,"packages":["one"]' "$plan"
    sed -i.bak 's/=80$/=70/' "$repo/mk.local"
    unit_assert_fails_with "ratchet reads the last floor of a nested workspace" "went down from 80 to 70" unit_mk "$repo" ratchet
    sed -i.bak 's/=70$/=80/' "$repo/mk.local"
    sed -i.bak 's/^todo = /unwrap_used = /' "$repo/Cargo.toml"
    unit_assert_fails_with "ratchet rejects swapping one lint allow for another" "[lints.clippy] unwrap_used" unit_mk "$repo" ratchet
}

test_release_and_msrv_scope() {
    local root="$1" repo="$2/release" t calls
    unit_make_repo "$root" "$repo"
    for t in v1.0.0-rc.1 v1.0.0 vendor-1; do git -C "$repo" -c tag.gpgsign=false tag "$t"; done
    sed -i.bak 's/^version = .*/version = "0.3.0"/; s/^rust-version = .*/rust-version = "1.90"/' "$repo/crates/two/Cargo.toml"
    rm "$repo/crates/two/Cargo.toml.bak"
    (cd "$repo" && cargo update --workspace --offline --quiet)
    unit_commit "$repo" "feat: change two"
    calls="$(
        load_mk_modules "$root"
        cd "$repo"
        export ROOT_DIR="$repo"
        need() { :; }
        rustup() { :; }
        cargo() { if [ "$1" = metadata ]; then command cargo "$@"; else echo "cargo $*"; fi; }
        cmd_semver
        cmd_msrv
    )"
    unit_assert_eq "semver compares stable libraries with the last release; msrv checks each declared version" \
"cargo semver-checks --package=one --all-features --baseline-rev v1.0.0
cargo +1.85 check --package=one --all-targets --all-features --locked
cargo +1.90 check --package=two --all-targets --all-features --locked" "$calls"
}

test_nightly_base() {
    local root="$1" repo="$2/nightly" base_cmd
    # shellcheck disable=SC2016  # matches the workflow's literal $(
    base_cmd="$(sed -n 's/^ *base="$(\(git rev-list .*\) 2>.*/\1/p' "$root/.github/workflows/nightly.yml")"
    mkdir "$repo"
    git -C "$repo" init -q
    # shellcheck disable=SC2329  # invoked in the subshell below
    dated() { GIT_COMMITTER_DATE="@$(($(date +%s) - $1 * 3600)) +0000" git -c user.name=selftest -c user.email=selftest@invalid -c commit.gpgsign=false "${@:2}"; }
    unit_assert_eq "nightly base precedes a branch merged since the last run" "main" "$(
        cd "$repo"
        dated 72 commit -q --allow-empty -m main
        git checkout -q -b feature
        dated 30 commit -q --allow-empty -m feature
        git checkout -q -
        dated 1 merge -q --no-ff -m merge feature
        git log -1 --format=%s "$(eval "$base_cmd")"
    )"
}

test_modula_per_package() {
    local root="$1" tmp="$2" calls rc=0 mod_dir sentinel
    calls="$(
        load_mk_modules "$root"
        require_modula() { :; }
        check_modula_sysroot() { :; }
        # shellcheck disable=SC2329  # invoked indirectly by cmd_modula_audit
        cargo() { echo "cargo $*"; }
        MODULA_PACKAGES=(one two)
        cmd_modula_audit --json
        cmd_modula_audit -p one
    )"
    unit_assert_eq "modula runs per package and translates -p to --package" \
"modula: one
cargo modula --package one --json
modula: two
cargo modula --package two --json
cargo modula --package one" "$calls"

    (
        load_mk_modules "$root"
        require_modula() { :; }
        check_modula_sysroot() { :; }
        # shellcheck disable=SC2329  # invoked indirectly by cmd_modula_audit
        modula_packages_in_scope() { return 1; }
        # shellcheck disable=SC2329  # invoked indirectly by cmd_modula_audit
        cargo() { echo "unexpected cargo $*"; }
        cmd_modula_audit >/dev/null 2>&1
    ) || rc=$?
    unit_assert_eq "modula-audit propagates package discovery failure" "1" "$rc"

    rc=0
    (
        load_mk_modules "$root"
        require_modula() { :; }
        check_modula_sysroot() { :; }
        # shellcheck disable=SC2329  # invoked indirectly by run_modula_for_packages
        modula_packages_in_scope() { :; }
        cmd_modula_audit >/dev/null 2>&1
    ) || rc=$?
    unit_assert_eq "modula-audit fails when package scope is empty" "1" "$rc"

    mod_dir="$tmp/modula-unit"
    mkdir -p "$mod_dir"
    printf 'new-cycle = "deny"\nover-exposed = "deny"\n' >"$mod_dir/.modula.toml"
    calls="$(
        cd "$mod_dir"
        load_mk_modules "$root"
        GITHUB_ACTIONS=false
        require_modula() { :; }
        check_modula_sysroot() { :; }
        # shellcheck disable=SC2329  # invoked indirectly by cmd_modula
        base_ref() { echo origin/main; }
        # shellcheck disable=SC2329  # invoked indirectly by cmd_modula
        merge_base() { echo deadbeef; }
        # shellcheck disable=SC2329  # invoked indirectly by cmd_modula
        git_changed_files() { :; }
        # shellcheck disable=SC2329  # invoked indirectly by cmd_modula
        changed_rust_packages() { echo one; }
        # shellcheck disable=SC2329  # invoked indirectly by cmd_modula
        cargo() { echo "cargo $*"; }
        MODULA_PACKAGES=(one two)
        cmd_modula --min-headline 0.5
    )"
    unit_assert_eq "modula keeps computed --base with analysis options" \
"modula: one
cargo modula --package one --base deadbeef --min-headline 0.5" "$calls"

    calls="$(
        cd "$mod_dir"
        load_mk_modules "$root"
        GITHUB_ACTIONS=false
        require_modula() { :; }
        check_modula_sysroot() { :; }
        # shellcheck disable=SC2329  # invoked indirectly by cmd_modula
        base_ref() { echo origin/main; }
        # shellcheck disable=SC2329  # invoked indirectly by cmd_modula
        merge_base() { echo deadbeef; }
        # shellcheck disable=SC2329  # invoked indirectly by cmd_modula
        git_changed_files() { echo .modula.toml; }
        # shellcheck disable=SC2329  # invoked indirectly by cmd_modula
        changed_rust_packages() { :; }
        # shellcheck disable=SC2329  # invoked indirectly by cmd_modula
        cargo() { echo "cargo $*"; }
        MODULA_PACKAGES=(one two)
        cmd_modula
    )"
    unit_assert_eq "modula analyzes all scoped packages when .modula.toml changes" \
"modula: one
cargo modula --package one --base deadbeef
modula: two
cargo modula --package two --base deadbeef" "$calls"

    sentinel="$tmp/mk-tools-modula/cargo-modula/testrev/bin/cargo-modula"
    mkdir -p "$(dirname "$sentinel")"
    printf 'existing\n' >"$sentinel"
    rc=0
    (
        load_mk_modules "$root"
        MK_TOOLS_DIR="$tmp/mk-tools-modula"
        MODULA_REV="testrev"
        MODULA_VERSION="9.9.9"
        # shellcheck disable=SC2329  # invoked indirectly by install_modula
        modula_cached() { return 1; }
        # shellcheck disable=SC2329  # invoked indirectly by install_modula
        cargo() { return 1; }
        install_modula >/dev/null 2>&1
    ) || rc=$?
    unit_assert_eq "install_modula fails cleanly on cargo install failure" "1" "$rc"
    unit_assert_eq "install_modula preserves existing root on failure" "existing" "$(cat "$sentinel")"
}

test_new_hygiene_gates() {
    local root="$1" repo="$2/new-gates" cov_json="$2/cov.json" cov_out msg_file="$2/ai-msg"
    unit_make_repo "$root" "$repo"
    printf 'MAX_RUST_FILE_LINES=5\n' >>"$repo/mk.local"
    unit_commit "$repo" "chore: enable file-size limit"
    printf 'pub fn a() {}\npub fn b() {}\npub fn c() {}\npub fn d() {}\npub fn e() {}\npub fn f() {}\n' >>"$repo/crates/one/src/lib.rs"
    unit_assert_fails_with "file-sizes rejects oversized .rs file" "oversized Rust file" unit_mk "$repo" file-sizes
    git -C "$repo" checkout -q -- crates/one/src/lib.rs
    sed -i.bak 's/MAX_RUST_FILE_LINES=5/MAX_RUST_FILE_LINES=10/' "$repo/mk.local" && rm -f "$repo/mk.local.bak"
    unit_assert_fails_with "ratchet rejects raised MAX_RUST_FILE_LINES" "MAX_RUST_FILE_LINES weakened" unit_mk "$repo" ratchet
    git -C "$repo" checkout -q -- mk.local

    # large-files rejects >1024 KiB non-LFS file, skips LFS-tracked file
    dd if=/dev/zero of="$repo/blob.bin" bs=1024 count=1030 2>/dev/null
    unit_assert_fails_with "large-files rejects oversized non-LFS file" "oversized non-LFS file" unit_mk "$repo" large-files
    printf 'blob.bin filter=lfs diff=lfs merge=lfs -text\n' >"$repo/.gitattributes"
    unit_mk "$repo" large-files >/dev/null
    rm -f "$repo/blob.bin" "$repo/.gitattributes"

    # commits rejects placeholder author and AI Co-Authored-By trailer
    printf 'feat: ok\n\nCo-Authored-By: Claude <noreply@anthropic.com>\n' >"$msg_file"
    unit_assert_fails_with "commits rejects AI trailer in msg file" "AI Co-Authored-By trailer" unit_mk "$repo" commits "$msg_file"
    env -u GIT_AUTHOR_NAME -u GIT_AUTHOR_EMAIL -u GIT_COMMITTER_NAME -u GIT_COMMITTER_EMAIL \
        git -C "$repo" -c user.name='--get' -c user.email='x@invalid' -c commit.gpgsign=false commit -q --allow-empty -m "chore: bad author"
    unit_assert_fails_with "commits rejects bogus author" "disallowed commit author '--get'" unit_mk "$repo" commits
    git -C "$repo" reset -q --hard base

    # coverage-uncovered formats compact line ranges
    cat >"$cov_json" <<'EOF'
{"data":[{"totals":{"lines":{"percent":75.0,"covered":6,"count":8}},"files":[{"filename":"src/demo.rs","segments":[[1,1,1,true,true,false],[4,1,0,true,true,false],[6,1,1,true,true,false]]}]}]}
EOF
    cov_out="$(load_mk_modules "$root"; format_llvm_cov_uncovered "$cov_json")"
    unit_assert_contains "coverage-uncovered prints TOTAL" "TOTAL line coverage: 75.00% (6/8)" "$cov_out"
    unit_assert_contains "coverage-uncovered prints merged range" "src/demo.rs (2 missed): 4-5" "$cov_out"
}

test_setup_tiers() {
    local root="$1" calls
    calls="$(
        load_mk_modules "$root"
        CARGO_TOOLS_CI=(cargo-mutants@27.1.0 cargo-nextest@0.9.154 cargo-hack@0.6.48 cargo-audit@0.23.0 typos-cli@1.53.0)
        CARGO_TOOLS_NIGHTLY=(cargo-llvm-cov@0.9.4 cargo-outdated@0.20.0)
        LOCAL_CARGO_TOOLS=()
        LOCAL_SETUP=(generate_lockfile install_panache)
        LOCAL_NIGHTLY_GATES=()
        RUST_NIGHTLY="nightly-test"
        # shellcheck disable=SC2329  # invoked indirectly by run_local_setup_shell_tasks
        task_generate_lockfile() { echo "local_setup: generate_lockfile"; }
        install_system_packages() { echo "syspkgs"; }
        install_cargo_tools() { echo "cargo_tools: $*"; }
        install_tombi() { echo "tombi"; }
        install_shellcheck() { echo "shellcheck"; }
        install_modula() { echo "modula"; }
        rustup() { echo "rustup: $*"; }
        cargo_make() { echo "cargo_make: $*"; }
        meta_py() { echo "1.100.0 pkg"; }
        idle_scheduled_nightly() { return 1; }
        echo "=== mutants-plan ==="
        cmd_setup mutants-plan
        echo "=== mutants ==="
        cmd_setup mutants
        echo "=== nightly ==="
        cmd_setup nightly
    )"
    unit_assert_eq "setup tiers install only minimal required tools" \
"=== mutants-plan ===
local_setup: generate_lockfile
cargo_tools: cargo-mutants@27.1.0
=== mutants ===
syspkgs
rustup: toolchain install
local_setup: generate_lockfile
cargo_tools: cargo-mutants@27.1.0 cargo-nextest@0.9.154
=== nightly ===
syspkgs
rustup: toolchain install
local_setup: generate_lockfile
rustup: toolchain install nightly-test --profile minimal --component miri,rust-src
rustup: component add llvm-tools
cargo_tools: cargo-nextest@0.9.154 cargo-hack@0.6.48 cargo-audit@0.23.0 cargo-mutants@27.1.0 cargo-llvm-cov@0.9.4 cargo-outdated@0.20.0" "$calls"
    # shellcheck disable=SC2329  # invoked indirectly via unit_assert_fails_with
    _run_setup_bogus() { load_mk_modules "$root"; cmd_setup bogus; }
    unit_assert_fails_with "setup rejects unknown tier" "unknown setup tier 'bogus'" _run_setup_bogus
}

_UNIT_SUITE_SCRIPT="${BASH_SOURCE[0]}"
_UNIT_TMP=""

_run_unit_suite_body() {
    local root="${SRC:-$(cd "$(dirname "$_UNIT_SUITE_SCRIPT")/../.." && pwd)}"
    _UNIT_TMP="$(mktemp -d)"
    trap 'rm -rf "$_UNIT_TMP"' EXIT
    test_spec_and_alias_helpers "$root"
    test_budget_and_kv_helpers "$root" "$_UNIT_TMP"
    test_cli_surface "$root"
    test_mutants_plan_cli "$root"
    test_ratchet_and_adopt_cli "$root" "$_UNIT_TMP"
    test_failures_are_not_passes "$root" "$_UNIT_TMP"
    test_diff_scope "$root" "$_UNIT_TMP"
    test_release_and_msrv_scope "$root" "$_UNIT_TMP"
    test_nightly_base "$root" "$_UNIT_TMP"
    test_modula_per_package "$root" "$_UNIT_TMP"
    test_new_hygiene_gates "$root" "$_UNIT_TMP"
    test_setup_tiers "$root"
}

run_unit_suite() {
    local root="${SRC:-$(cd "$(dirname "$_UNIT_SUITE_SCRIPT")/../.." && pwd)}"
    SRC="$root" bash "$_UNIT_SUITE_SCRIPT"
}

if [ "${BASH_SOURCE[0]:-}" = "$0" ]; then _run_unit_suite_body; fi
