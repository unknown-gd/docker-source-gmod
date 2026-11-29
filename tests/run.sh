#!/usr/bin/env bash
# Simple TDD runner — no external test framework required.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../lib/gmod.sh
source "${ROOT}/lib/gmod.sh"

PASS=0
FAIL=0

assert_eq() {
    local expected="$1" actual="$2" label="$3"
    if [[ "$expected" == "$actual" ]]; then
        echo "  PASS: $label"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: $label"
        echo "    expected: $(printf %q "$expected")"
        echo "    actual:   $(printf %q "$actual")"
        FAIL=$((FAIL + 1))
    fi
}

assert_contains() {
    local haystack="$1" needle="$2" label="$3"
    if [[ "$haystack" == *"$needle"* ]]; then
        echo "  PASS: $label"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: $label"
        echo "    missing:  $(printf %q "$needle")"
        echo "    in:       $(printf %q "$haystack")"
        FAIL=$((FAIL + 1))
    fi
}

assert_not_contains() {
    local haystack="$1" needle="$2" label="$3"
    if [[ "$haystack" != *"$needle"* ]]; then
        echo "  PASS: $label"
        PASS=$((PASS + 1))
    else
        echo "  FAIL: $label"
        echo "    unexpectedly found: $(printf %q "$needle")"
        echo "    in: $(printf %q "$haystack")"
        FAIL=$((FAIL + 1))
    fi
}

echo "== startup flags =="

# Empty workshop must not consume +map; empty steam token must not consume +maxplayers
cleaned="$(sanitize_srcds_args \
    ./srcds_run -game garrysmod \
    +host_workshop_collection +map gm_flatgrass \
    +sv_setsteamaccount +maxplayers 32)"
assert_eq \
    "./srcds_run -game garrysmod +map gm_flatgrass +maxplayers 32" \
    "$cleaned" \
    "drops empty workshop and steam account flags"

cleaned="$(sanitize_srcds_args \
    ./srcds_run +host_workshop_collection 12345 +map gm_construct +sv_setsteamaccount abcdef1234567890abcdef1234567890 +maxplayers 16)"
assert_eq \
    "./srcds_run +host_workshop_collection 12345 +map gm_construct +sv_setsteamaccount abcdef1234567890abcdef1234567890 +maxplayers 16" \
    "$cleaned" \
    "keeps workshop and steam account when values present"

frag="$(optional_convar host_workshop_collection "")"
assert_eq "" "$frag" "optional workshop fragment empty when unset"

frag="$(optional_convar host_workshop_collection "999")"
assert_eq "+host_workshop_collection 999" "$frag" "optional workshop fragment when set"

echo "== addon naming =="

assert_eq "glua-patches" "$(addon_repo_name "https://github.com/Pika-Software/glua-patches.git" "")" "strips .git https url"
assert_eq "glua-patches" "$(addon_repo_name "https://github.com/Pika-Software/glua-patches" "")" "https url without .git"
assert_eq "glua-patches" "$(addon_repo_name "https://github.com/Pika-Software/glua-patches/" "")" "trailing slash"
assert_eq "glua-patches" "$(addon_repo_name "git@github.com:Pika-Software/glua-patches.git" "")" "ssh url"
assert_eq "custom-name" "$(addon_repo_name "https://github.com/Pika-Software/glua-patches.git" "custom-name")" "explicit name wins"

echo "== addon sync plan =="

assert_eq "clone" "$(addon_sync_action "/tmp/does-not-exist-addon-$$")" "missing dir -> clone"
tmpdir="$(mktemp -d)"
assert_eq "clone" "$(addon_sync_action "$tmpdir")" "empty dir without .git -> clone"
mkdir -p "$tmpdir/.git"
assert_eq "update" "$(addon_sync_action "$tmpdir")" "existing git repo -> update"
rm -rf "$tmpdir"

echo "== module reconcile =="

assert_eq "install" "$(module_reconcile_action true false false)" "enabled missing -> install"
assert_eq "skip" "$(module_reconcile_action true true false)" "enabled present no autoupdate -> skip"
assert_eq "reinstall" "$(module_reconcile_action true true true)" "enabled present autoupdate -> reinstall"
assert_eq "purge" "$(module_reconcile_action false true false)" "disabled present -> purge"
assert_eq "none" "$(module_reconcile_action false false false)" "disabled missing -> none"

assert_eq "true" "$(holylib_needs_ghostinj true linux)" "holylib 32-bit needs ghostinj"
assert_eq "false" "$(holylib_needs_ghostinj true linux64)" "holylib 64-bit no ghostinj"
assert_eq "false" "$(holylib_needs_ghostinj false linux)" "holylib disabled no ghostinj"
assert_eq "true" "$(holylib_needs_usegh true linux)" "holylib 32-bit needs -usegh"
assert_eq "false" "$(holylib_needs_usegh true linux64)" "holylib 64-bit no -usegh"
assert_eq "release" "$(holylib_channel "")" "holylib default channel"
assert_eq "release" "$(holylib_channel "invalid")" "holylib invalid channel coerces to release"
assert_eq "nightly" "$(holylib_channel "nightly")" "holylib nightly channel"
assert_eq "gmsv_holylib_linux.so" "$(holylib_nightly_artifact_prefix linux)" "holylib nightly linux prefix"
assert_eq "gmsv_holylib_linux64.so" "$(holylib_nightly_artifact_prefix linux64)" "holylib nightly linux64 prefix"
assert_eq "x64" "$(gmod_runtime_arch "" "public")" "runtime arch defaults x64 on public"
assert_eq "x64" "$(gmod_runtime_arch "" "dev")" "runtime arch defaults x64 on dev"
assert_eq "x64" "$(gmod_runtime_arch "" "x86-64")" "runtime arch legacy x86-64 branch compatibility"
assert_eq "x64" "$(gmod_runtime_arch "1" "public")" "runtime arch bool 1 => x64"
assert_eq "x86" "$(gmod_runtime_arch "0" "x86-64")" "runtime arch bool 0 => x86"
assert_eq "x64" "$(gmod_runtime_arch "true" "public")" "runtime arch true => x64"
assert_eq "x86" "$(gmod_runtime_arch "false" "public")" "runtime arch false => x86"
assert_eq "x64" "$(gmod_runtime_arch "x64" "public")" "runtime arch legacy x64 value"
assert_eq "x86" "$(gmod_runtime_arch "x86" "x86-64")" "runtime arch legacy x86 value"
assert_eq "x64" "$(gmod_runtime_arch "broken" "public")" "runtime arch invalid coerces to x64"
assert_eq "linux" "$(gmod_module_arch x86)" "module arch x86"
assert_eq "linux64" "$(gmod_module_arch x64)" "module arch x64"

echo "== physics reconcile =="

assert_eq "install_jolt" "$(physics_reconcile_action jolt havok)" "havok -> jolt installs"
assert_eq "install_box3d" "$(physics_reconcile_action box3d havok)" "havok -> box3d installs"
assert_eq "install_rubikon" "$(physics_reconcile_action rubikon havok)" "havok -> rubikon installs"
assert_eq "uninstall_jolt" "$(physics_reconcile_action havok jolt)" "jolt -> havok uninstalls jolt"
assert_eq "uninstall_box3d" "$(physics_reconcile_action havok box3d)" "box3d -> havok uninstalls box3d"
assert_eq "uninstall_rubikon" "$(physics_reconcile_action havok rubikon)" "rubikon -> havok uninstalls rubikon"
assert_eq "uninstall_jolt|install_box3d" "$(physics_reconcile_action box3d jolt)" "jolt -> box3d switches"
assert_eq "none" "$(physics_reconcile_action jolt jolt)" "same engine -> none"
assert_eq "none" "$(physics_reconcile_action havok havok)" "havok stay -> none"

echo
echo "Results: $PASS passed, $FAIL failed"
if [[ "$FAIL" -ne 0 ]]; then
    exit 1
fi
