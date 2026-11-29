#!/usr/bin/env bash
# Pure-ish helpers for the GMod entrypoint. Sourced by entrypoint.sh and tests.
# Keep side-effecting I/O out of these functions so behavior is unit-testable.

# Emit "+name value" only when value is non-empty.
optional_convar() {
    local name="$1"
    local value="$2"
    if [[ -n "$value" ]]; then
        printf '+%s %s' "$name" "$value"
    fi
}

# Drop +host_workshop_collection / +sv_setsteamaccount when the following
# token is missing or looks like another flag (empty panel vars).
sanitize_srcds_args() {
    local -a in=("$@")
    local -a out=()
    local i=0
    local arg next

    while (( i < ${#in[@]} )); do
        arg="${in[i]}"
        case "$arg" in
            +host_workshop_collection|+sv_setsteamaccount)
                next="${in[i+1]:-}"
                if [[ -n "$next" && "$next" != [+-]* ]]; then
                    out+=("$arg" "$next")
                    i=$((i + 2))
                else
                    i=$((i + 1))
                fi
                ;;
            *)
                out+=("$arg")
                i=$((i + 1))
                ;;
        esac
    done

    printf '%s' "${out[*]}"
}

# Resolve addon directory name from optional explicit name or repo URL.
addon_repo_name() {
    local url="$1"
    local explicit="${2:-}"

    if [[ -n "$explicit" && "$explicit" != "null" ]]; then
        printf '%s' "$explicit"
        return 0
    fi

    local base
    base="$(basename "${url%/}")"
    base="${base%.git}"
    printf '%s' "$base"
}

# Decide whether to clone or update an addon path.
addon_sync_action() {
    local repo_path="$1"
    if [[ -d "${repo_path}/.git" ]]; then
        printf 'update'
    else
        printf 'clone'
    fi
}

# enabled/present/auto_update -> install|reinstall|skip|purge|none
module_reconcile_action() {
    local enabled="$1"
    local present="$2"
    local auto_update="$3"

    if [[ "$enabled" == "true" ]]; then
        if [[ "$present" != "true" ]]; then
            printf 'install'
        elif [[ "$auto_update" == "true" ]]; then
            printf 'reinstall'
        else
            printf 'skip'
        fi
    else
        if [[ "$present" == "true" ]]; then
            printf 'purge'
        else
            printf 'none'
        fi
    fi
}

# HolyLib on 32-bit Linux needs ghostinj + -usegh.
holylib_needs_ghostinj() {
    local enabled="$1"
    local arch="$2"
    if [[ "$enabled" == "true" && "$arch" == "linux" ]]; then
        printf 'true'
    else
        printf 'false'
    fi
}

holylib_needs_usegh() {
    holylib_needs_ghostinj "$@"
}

# Normalize HolyLib source channel.
holylib_channel() {
    local value="${1:-release}"
    case "$value" in
        nightly) printf 'nightly' ;;
        *) printf 'release' ;;
    esac
}

# HolyLib nightly artifact names include optional suffixes (for example:
# "gmsv_holylib_linux64.so (64x)"), so we match by a stable prefix.
holylib_nightly_artifact_prefix() {
    local arch="$1"
    if [[ "$arch" == "linux64" ]]; then
        printf 'gmsv_holylib_linux64.so'
    else
        printf 'gmsv_holylib_linux.so'
    fi
}

# desired/previous engines -> pipe-separated actions (order: uninstall then install)
physics_reconcile_action() {
    local desired="$1"
    local previous="${2:-havok}"
    local -a actions=()

    if [[ "$desired" == "$previous" ]]; then
        printf 'none'
        return 0
    fi

    case "$previous" in
        jolt) actions+=("uninstall_jolt") ;;
        box3d) actions+=("uninstall_box3d") ;;
        rubikon) actions+=("uninstall_rubikon") ;;
    esac

    case "$desired" in
        jolt) actions+=("install_jolt") ;;
        box3d) actions+=("install_box3d") ;;
        rubikon) actions+=("install_rubikon") ;;
        havok) ;;
    esac

    if ((${#actions[@]} == 0)); then
        printf 'none'
    else
        local IFS='|'
        printf '%s' "${actions[*]}"
    fi
}

# Normalize requested runtime arch. Supports legacy x86-64 branch behavior.
gmod_runtime_arch() {
    local requested="${1:-}"
    local branch="${2:-public}"
    case "$requested" in
        x64|64) printf 'x64' ;;
        x86|32) printf 'x86' ;;
        "")
            if [[ "$branch" == "x86-64" ]]; then
                printf 'x64'
            else
                printf 'x86'
            fi
            ;;
        *)
            # Invalid values fall back to sane default.
            if [[ "$branch" == "x86-64" ]]; then
                printf 'x64'
            else
                printf 'x86'
            fi
            ;;
    esac
}

# Map runtime arch to binary-module / plugin arch suffix used by GMod.
gmod_module_arch() {
    local runtime_arch="${1:-x86}"
    if [[ "$runtime_arch" == "x64" ]]; then
        printf 'linux64'
    else
        printf 'linux'
    fi
}

# Token from literal or "env:VAR_NAME"
resolve_token() {
    local token_raw="$1"
    if [[ "$token_raw" == env:* ]]; then
        local env_name="${token_raw#env:}"
        printf '%s' "${!env_name-}"
    else
        printf '%s' "$token_raw"
    fi
}

# true/false from env equality (for install_module callers).
bool() {
    if [[ "$1" == "$2" ]]; then
        printf 'true'
    else
        printf 'false'
    fi
}
