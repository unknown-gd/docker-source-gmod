#!/bin/bash
set -euo pipefail

# Give everything time to initialize for preventing SteamCMD deadlock
sleep 1

# Default the TZ environment variable to UTC.
TZ=${TZ:-UTC}
export TZ

# Set environment variable that holds the Internal Docker IP
INTERNAL_IP=$(ip route get 1 | awk '{print $(NF-2);exit}')
export INTERNAL_IP

# Switch to the container's working directory
cd /home/container || exit 1

# shellcheck source=lib/gmod.sh
source /gmod-lib/gmod.sh

# Convert all of the "{{VARIABLE}}" parts of the command into the expected shell
# variable format of "${VARIABLE}" before evaluating the string and automatically
# replacing the values.
STARTUP="${STARTUP:-}"
GMOD_BRANCH="${GMOD_BRANCH:-public}"
GMOD_ARCH="${GMOD_ARCH:-}"
PARSED=$(echo "${STARTUP}" | sed -e 's/{{/${/g' -e 's/}}/}/g' | eval echo "$(cat -)")

# Defense in depth for eggs that still expand empty workshop/token vars into flags.
# shellcheck disable=SC2086
PARSED="$(sanitize_srcds_args ${PARSED})"

# https://stackoverflow.com/questions/5947742/how-to-change-the-output-color-of-echo-in-linux
Default='\033[0m'       # Text Reset
Red='\033[1;31m'        # Red
Green='\033[1;32m'      # Green
Yellow='\033[1;33m'     # Yellow
Cyan='\033[1;36m'       # Cyan

log() {
    local color="$1"
    shift
    echo -e "${Default}[${Cyan}p1ka.eu${Default}]${color}$*${Default}"
}

mkdir -p /home/container/garrysmod/lua/bin
mkdir -p /home/container/garrysmod/addons

RUNTIME_ARCH="$(gmod_runtime_arch "${GMOD_ARCH:-}" "${GMOD_BRANCH:-public}")"
ARCH="$(gmod_module_arch "$RUNTIME_ARCH")"
if [ "$ARCH" = "linux64" ]; then
    mkdir -p /home/container/bin/linux64
else
    mkdir -p /home/container/bin/linux32
fi

AUTO_UPDATE_ON=false
if [ "${AUTO_UPDATE:-0}" = "1" ]; then
    AUTO_UPDATE_ON=true
fi

NEED_GAME_UPDATE=false
if $AUTO_UPDATE_ON; then
    NEED_GAME_UPDATE=true
elif [ "$ARCH" = "linux64" ] && [ ! -f "/home/container/srcds_run64" ]; then
    NEED_GAME_UPDATE=true
elif [ "$ARCH" = "linux" ] && [ ! -f "/home/container/srcds_run" ]; then
    NEED_GAME_UPDATE=true
fi

PHYSICS_STAMP="/home/container/.gmod_physics_engine"
PREV_PHYSICS="havok"
if [ -f "$PHYSICS_STAMP" ]; then
    PREV_PHYSICS="$(tr -d '[:space:]' < "$PHYSICS_STAMP")"
fi
DESIRED_PHYSICS="${GMOD_PHYSICS_ENGINE:-havok}"

# Leaving jolt/box3d requires SteamCMD validate to restore stock vphysics.
PHYSICS_ACTIONS="$(physics_reconcile_action "$DESIRED_PHYSICS" "$PREV_PHYSICS")"
case "$PHYSICS_ACTIONS" in
    *uninstall_jolt*|*uninstall_box3d*)
        NEED_GAME_UPDATE=true
        ;;
esac

if $NEED_GAME_UPDATE; then
    log "$Yellow" " Updating Garry's Mod (branch: ${GMOD_BRANCH})..."

    ./steamcmd/steamcmd.sh \
        +force_install_dir /home/container \
        +login anonymous \
        +app_update 4020 \
        -beta "${GMOD_BRANCH}" \
        validate \
        +quit
fi

CONFIG_YML="/home/container/addons.yml"

if [[ ! -f "$CONFIG_YML" ]]; then
    log "$Yellow" " No addons.yml found, creating default..."
    cat > "$CONFIG_YML" <<'EOF'
addons:
  #
  # ## Example usage
  #
  # - url: https://github.com/user/repo.git
  #   auth:
  #     type: github
  #     token: env:GITHUB_TOKEN
  #
  # - url: https://gitlab.com/user/repo2.git
  #   branch: main
  #   auth:
  #     type: gitlab
  #     token: env:GITLAB_TOKEN
  #
  # - url: https://bitbucket.org/user/repo3.git
  #   name: custom-addon-folder
  #   auth:
  #     type: bitbucket
  #     username: myuser
  #     token: env:BB_APP_PASSWORD

  - url: https://github.com/Pika-Software/glua-patches.git
EOF
fi

sync_git_addons() {
    if ! command -v yq &>/dev/null; then
        log "$Red" " addons.yml found but 'yq' is not installed to parse it."
        exit 1
    fi

    if ! command -v jq &>/dev/null; then
        log "$Red" " 'jq' is required but not installed."
        exit 1
    fi

    local ADDONS_JSON addon_count i addon repo_url repo_name branch auth_type token_raw username token
    local extraheader env_name b64 repo_path action

    ADDONS_JSON=$(yq -o=json '.' "$CONFIG_YML")
    addon_count=$(echo "$ADDONS_JSON" | jq '.addons | length')

    for ((i = 0; i < addon_count; i++)); do
        addon=$(echo "$ADDONS_JSON" | jq -c ".addons[$i]")

        repo_url=$(echo "$addon" | jq -r '.url // empty')
        [[ -z "$repo_url" ]] && continue

        repo_name="$(addon_repo_name "$repo_url" "$(echo "$addon" | jq -r '.name // empty')")"
        branch=$(echo "$addon" | jq -r '.branch // empty')
        auth_type=$(echo "$addon" | jq -r '.auth.type // "none"' | tr '[:upper:]' '[:lower:]')
        token_raw=$(echo "$addon" | jq -r '.auth.token // empty')
        username=$(echo "$addon" | jq -r '.auth.username // empty')

        token="$(resolve_token "$token_raw")"

        if [[ "$auth_type" == github && "$token_raw" == env:* && -z "$token" ]]; then
            log "$Yellow" " GitHub token lookup failed for ${repo_name}. Set the token in the server environment and use 'env:VARIABLE_NAME' in addons.yml."
        fi

        extraheader=()
        if [[ -n "$token" ]]; then
            case "$auth_type" in
                github)
                    b64=$(printf 'x-access-token:%s' "$token" | base64 -w0)
                    extraheader=(-c "http.extraheader=Authorization: Basic ${b64}")
                    ;;
                gitlab)
                    extraheader=(-c "http.extraheader=PRIVATE-TOKEN: ${token}")
                    ;;
                bitbucket)
                    if [[ -z "$username" ]]; then
                        log "$Yellow" " Bitbucket auth for ${repo_name} needs 'username', skipping auth."
                    else
                        b64=$(printf '%s:%s' "$username" "$token" | base64 -w0)
                        extraheader=(-c "http.extraheader=Authorization: Basic ${b64}")
                    fi
                    ;;
                none) ;;
                *)
                    log "$Yellow" " Unknown auth type '${auth_type}' for ${repo_name}, cloning without auth."
                    ;;
            esac
        fi

        repo_path="/home/container/garrysmod/addons/${repo_name}"
        action="$(addon_sync_action "$repo_path")"

        if [[ "$action" == "update" ]]; then
            log "$Green" " Updating ${repo_name}..."
            cd "$repo_path" || continue
            git "${extraheader[@]}" fetch --all --prune || true
            if [[ -n "$branch" ]]; then
                git "${extraheader[@]}" checkout "$branch" || true
            fi
            git reset --hard
            git clean -fd
            if [[ -n "$branch" ]]; then
                git "${extraheader[@]}" pull --ff-only origin "$branch" || git "${extraheader[@]}" pull --ff-only || true
            else
                git "${extraheader[@]}" pull --ff-only || true
            fi
        else
            log "$Green" " Cloning ${repo_name}..."
            if [[ -d "$repo_path" && ! -d "$repo_path/.git" ]]; then
                log "$Yellow" " ${repo_path} exists but is not a git repo; replacing it."
                rm -rf "$repo_path"
            fi
            mkdir -p "$(dirname "$repo_path")"
            # shellcheck disable=SC2086
            git "${extraheader[@]}" clone ${branch:+--branch "$branch"} -- "$repo_url" "$repo_path"
            cd "$repo_path" || continue
        fi

        git submodule update --init --recursive || true
        cd /home/container || exit 1
    done
}

if [[ -f "$CONFIG_YML" ]]; then
    sync_git_addons
fi

guard_rubikon_wallbugfix() {
    local autorun module disabled
    autorun="/home/container/garrysmod/lua/autorun/server/rubikon_wallbugfix.lua"
    module="/home/container/garrysmod/lua/bin/gmsv_wallbugfix_linux64.dll"

    # Shim contract is linux64-only. Disable autorun if runtime is not x64, or
    # if the expected native module is missing, to avoid startup hard-crash.
    if [[ -f "$autorun" && ( "$ARCH" != "linux64" || ! -s "$module" ) ]]; then
        disabled="${autorun}.disabled"
        if [[ ! -f "$disabled" ]]; then
            mv "$autorun" "$disabled"
            if [[ "$ARCH" != "linux64" ]]; then
                log "$Yellow" " Disabled rubikon wallbugfix autorun: runtime is not linux64"
            else
                log "$Yellow" " Disabled rubikon wallbugfix autorun: missing gmsv_wallbugfix_linux64.dll"
            fi
        fi
    fi
}

guard_rubikon_wallbugfix

get_github_asset_url() {
    local repo_path="$1"
    local file_name="$2"
    local api_json url

    api_json="$(curl -fsSL "https://api.github.com/repos/${repo_path}/releases/latest")"
    url="$(echo "$api_json" | jq -r --arg name "$file_name" \
        '.assets[] | select(.name == $name) | .browser_download_url' | head -n1)"

    if [[ -z "$url" || "$url" == "null" ]]; then
        log "$Red" " No GitHub release asset named '${file_name}' in ${repo_path}"
        return 1
    fi

    printf '%s' "$url"
}

get_latest_actions_artifact_url_by_prefix() {
    local repo_path="$1"
    local artifact_prefix="$2"
    local api_json artifact_name run_id encoded_name

    api_json="$(curl -fsSL "https://api.github.com/repos/${repo_path}/actions/artifacts?per_page=100")"
    artifact_name="$(echo "$api_json" | jq -r --arg prefix "$artifact_prefix" '
        [ .artifacts[]
          | select((.expired | not) and (.name | startswith($prefix)))
        ]
        | sort_by(.created_at)
        | last
        | .name // empty
    ')"
    run_id="$(echo "$api_json" | jq -r --arg prefix "$artifact_prefix" '
        [ .artifacts[]
          | select((.expired | not) and (.name | startswith($prefix)))
        ]
        | sort_by(.created_at)
        | last
        | .workflow_run.id // empty
    ')"

    if [[ -z "$artifact_name" || -z "$run_id" || "$artifact_name" == "null" || "$run_id" == "null" ]]; then
        log "$Red" " No non-expired Actions artifact with prefix '${artifact_prefix}' in ${repo_path}"
        return 1
    fi

    encoded_name="$(printf '%s' "$artifact_name" | jq -sRr @uri)"
    printf 'https://nightly.link/%s/actions/runs/%s/%s.zip' "$repo_path" "$run_id" "$encoded_name"
}

download_extract() {
    local url="$1"
    local dest="$2"
    local archive

    log "$Green" " Downloading '$url'..."

    archive="$(mktemp)"
    curl -L --fail -o "$archive" "$url"

    echo -e "${Default}[${Cyan}p1ka.eu${Default}] Extracting '$archive'..."

    mkdir -p "$dest"
    unzip -oq "$archive" -d "$dest"

    echo -e "${Default}[${Cyan}p1ka.eu${Default}] Extracted '$archive' to '$dest'"

    rm -f "$archive"
}

install_vdf() {
    local name="$1"
    local is_enabled="${2:-false}"
    local is_plugin="${3:-false}"

    local vmf_path="/home/container/garrysmod/addons/gmsv_${name}_${ARCH}.vdf"
    local plugin_path="lua/bin/gmsv_${name}_${ARCH}.so"

    if $is_enabled && $is_plugin; then
        if [ ! -f "$vmf_path" ]; then
            printf "Plugin\n{\n\tfile\t\t\"${plugin_path}\"\n}\n" > "$vmf_path"
            log "$Green" " Generated VDF for plugin '${name}' (reason: enabled as plugin)"
        fi
    elif [ -f "$vmf_path" ]; then
        log "$Yellow" " Removing VDF for plugin '${name}' (reason: disabled/not_a_plugin)"
        rm -f "$vmf_path"
    fi
}

install_module() {
    local name="$1"
    local repo="$2"
    local is_enabled="${3:-false}"
    local is_plugin="${4:-false}"
    local download_name_override="${5:-}"

    local ext="dll"
    if $is_plugin; then
        ext="so"
    fi

    local file_path="/home/container/garrysmod/lua/bin/gmsv_${name}_${ARCH}.${ext}"
    local present=false
    local action download_name asset_url

    if [ -f "$file_path" ]; then
        present=true
    fi

    action="$(module_reconcile_action "$is_enabled" "$present" "$AUTO_UPDATE_ON")"

    case "$action" in
        install|reinstall)
            if [[ "$action" == "reinstall" ]]; then
                log "$Green" " Updating '$name' module..."
                rm -f "$file_path"
            else
                log "$Green" " Installing '$name' module..."
            fi

            download_name="gmsv_${name}_${ARCH}.${ext}"
            if [ -n "$download_name_override" ]; then
                download_name="$download_name_override"
            fi

            asset_url="$(get_github_asset_url "$repo" "$download_name")"
            curl -L --fail -o "$file_path" "$asset_url"
            ;;
        skip)
            log "" " Skipping '$name' module (reason: already installed)"
            ;;
        purge)
            log "$Red" " Purging '$name' module (reason: disabled)"
            rm -f "$file_path"
            ;;
        none) ;;
    esac

    install_vdf "$name" "$is_enabled" "$is_plugin"
}

install_holylib_ghostinj() {
    local dest="/home/container/ghostinj.dll"
    local asset="ghostinj.dll"
    local url

    if [ "$ARCH" = "linux64" ]; then
        return 0
    fi

    if [ -f "$dest" ] && ! $AUTO_UPDATE_ON; then
        return 0
    fi

    log "$Green" " Installing HolyLib ghostinj..."
    url="$(get_github_asset_url "RaphaelIT7/gmod-holylib" "$asset")"
    curl -L --fail -o "$dest" "$url"
}

install_holylib_module() {
    local is_enabled="${1:-false}"
    local channel="${2:-release}"
    local file_path="/home/container/garrysmod/lua/bin/gmsv_holylib_${ARCH}.so"
    local present=false
    local action

    if [ -f "$file_path" ]; then
        present=true
    fi

    action="$(module_reconcile_action "$is_enabled" "$present" "$AUTO_UPDATE_ON")"
    case "$action" in
        install|reinstall)
            if [[ "$action" == "reinstall" ]]; then
                log "$Green" " Updating 'holylib' module (${channel})..."
                rm -f "$file_path"
            else
                log "$Green" " Installing 'holylib' module (${channel})..."
            fi

            if [[ "$channel" == "nightly" ]]; then
                local artifact_prefix artifact_url archive
                artifact_prefix="$(holylib_nightly_artifact_prefix "$ARCH")"
                artifact_url="$(get_latest_actions_artifact_url_by_prefix "RaphaelIT7/gmod-holylib" "$artifact_prefix")"
                archive="$(mktemp)"
                curl -L --fail -o "$archive" "$artifact_url"
                if ! unzip -p "$archive" "gmsv_holylib_${ARCH}.so" > "$file_path"; then
                    rm -f "$archive"
                    log "$Red" " Nightly artifact did not contain gmsv_holylib_${ARCH}.so"
                    return 1
                fi
                rm -f "$archive"
            else
                local asset_url
                asset_url="$(get_github_asset_url "RaphaelIT7/gmod-holylib" "gmsv_holylib_${ARCH}.so")"
                curl -L --fail -o "$file_path" "$asset_url"
            fi
            ;;
        skip)
            log "" " Skipping 'holylib' module (reason: already installed)"
            ;;
        purge)
            log "$Red" " Purging 'holylib' module (reason: disabled)"
            rm -f "$file_path"
            ;;
        none) ;;
    esac

    install_vdf "holylib" "$is_enabled" true
}

# Rubikon via https://github.com/KabanFriends/vphysics-rubikon-shim
RUBIKON_DIR="/home/container/.rubikon"
RUBIKON_SHIM_DIR="${RUBIKON_DIR}/vphysics-rubikon-shim"
RUBIKON_SO="${RUBIKON_DIR}/tf2/bin/linux64/vphysics_rubikon.so"

find_rubikon_so() {
    local found
    found="$(find "${RUBIKON_DIR}" -type f -name 'vphysics_rubikon.so' 2>/dev/null | head -n1 || true)"
    if [[ -n "$found" ]]; then
        printf '%s' "$found"
    fi
}

download_rubikon_from_tf2() {
    local filelist="$1"
    local appid="$2"
    local outdir="$3"

    if DepotDownloader -app "$appid" -os linux -osarch 64 \
        -filelist "$filelist" \
        -dir "$outdir"; then
        return 0
    fi
    return 1
}

rubikon_uninstall() {
    # Only act if a Rubikon install is present (the shim keeps an IVP backup).
    if [ -f "/home/container/bin/linux64/vphysics_srv_ivp.so" ] && [ -f "${RUBIKON_SHIM_DIR}/install.sh" ]; then
        log "$Yellow" " Removing Rubikon, restoring IVP physics..."
        sh "${RUBIKON_SHIM_DIR}/install.sh" uninstall /home/container || true
    fi
}

rubikon_install() {
    if [ "${GMOD_BRANCH}" != "dev" ]; then
        log "$Red" " Rubikon needs the 'dev' game branch (current: ${GMOD_BRANCH}), keeping default physics."
        return 0
    fi

    log "$Green" " Installing Rubikon Physics Engine..."
    mkdir -p "$RUBIKON_DIR"

    # Fetch vphysics_rubikon.so from TF2.
    # We try dedicated-server depots first, then a client-depot fallback.
    if [ ! -f "$RUBIKON_SO" ] || $AUTO_UPDATE_ON; then
        local found_so
        found_so="$(find_rubikon_so)"

        if [[ -z "$found_so" ]]; then
            cat > "${RUBIKON_DIR}/filelist_ds.txt" <<'EOF'
bin/linux64/vphysics_rubikon.so
tf/bin/linux64/vphysics_rubikon.so
regex:vphysics_rubikon\.so$
EOF
            if ! download_rubikon_from_tf2 "${RUBIKON_DIR}/filelist_ds.txt" 232250 "${RUBIKON_DIR}/tf2"; then
                log "$Yellow" " Dedicated TF2 depots did not provide vphysics_rubikon.so, trying TF2 client depots..."
            fi
            found_so="$(find_rubikon_so)"
        fi

        if [[ -z "$found_so" ]]; then
            cat > "${RUBIKON_DIR}/filelist_client.txt" <<'EOF'
bin/linux64/vphysics_rubikon.so
regex:vphysics_rubikon\.so$
EOF
            if ! download_rubikon_from_tf2 "${RUBIKON_DIR}/filelist_client.txt" 440 "${RUBIKON_DIR}/tf2-client"; then
                log "$Yellow" " TF2 client fallback also failed for vphysics_rubikon.so."
            fi
            found_so="$(find_rubikon_so)"
        fi

        if [[ -n "$found_so" ]]; then
            mkdir -p "$(dirname "$RUBIKON_SO")"
            cp -f "$found_so" "$RUBIKON_SO"
            log "$Green" " Using rubikon library from: $found_so"
        fi
    fi

    if [ ! -f "$RUBIKON_SO" ]; then
        log "$Red" " vphysics_rubikon.so not found (you can place it manually at ${RUBIKON_SO}), keeping default physics."
        return 0
    fi

    # Fetch & build the shim.
    if [ -d "${RUBIKON_SHIM_DIR}/.git" ]; then
        git -C "$RUBIKON_SHIM_DIR" fetch --depth 1 origin \
            && git -C "$RUBIKON_SHIM_DIR" reset --hard FETCH_HEAD \
            || log "$Yellow" " Could not update rubikon shim, using cached copy."
    else
        git clone --depth 1 https://github.com/KabanFriends/vphysics-rubikon-shim.git "$RUBIKON_SHIM_DIR" || return 0
    fi

    if ! make -C "$RUBIKON_SHIM_DIR"; then
        log "$Red" " Failed to build rubikon shim, keeping default physics."
        return 0
    fi

    # install.sh can fail if stale links/files from previous runs conflict with
    # link_tf2_names. Clean known problematic symlinks and retry once.
    local bin64
    bin64="/home/container/bin/linux64"
    rm -f "${bin64}/libtier0.so" "${bin64}/libvstdlib.so" || true

    # Install. Safe to re-run every boot; re-applies after steamcmd restores IVP.
    if ! sh "${RUBIKON_SHIM_DIR}/install.sh" install /home/container "$RUBIKON_SO"; then
        log "$Yellow" " Rubikon install failed on first try; cleaning TF2 link names and retrying once..."
        rm -f "${bin64}/libtier0.so" "${bin64}/libvstdlib.so" || true
        if ! sh "${RUBIKON_SHIM_DIR}/install.sh" install /home/container "$RUBIKON_SO"; then
            log "$Red" " Rubikon install failed, keeping default physics."
        fi
    fi
}

install_jolt() {
    log "$Green" " Installing Jolt Physics Engine..."
    if [ "$ARCH" = "linux64" ]; then
        download_extract "$(get_github_asset_url "RaphaelIT7/VPhysics-Jolt" "linux64.zip")" "/home/container"
    else
        download_extract "$(get_github_asset_url "RaphaelIT7/VPhysics-Jolt" "linux32.zip")" "/home/container"
    fi
}

install_box3d() {
    log "$Green" " Installing Box3D Physics Engine..."
    if [ "$ARCH" = "linux64" ]; then
        download_extract "$(get_github_asset_url "Asphaltian/VPhysics-Box3D" "gmod-linux-x64-dedicated.zip")" "/home/container/bin/linux64"
    else
        download_extract "$(get_github_asset_url "Asphaltian/VPhysics-Box3D" "gmod-linux-x86-dedicated.zip")" "/home/container/bin"
    fi
}

# Stock Havok is restored via steamcmd validate when leaving jolt/box3d.
# Always re-apply the desired overlay afterward (validate may have wiped it).
case "$PHYSICS_ACTIONS" in
    *uninstall_jolt*|*uninstall_box3d*)
        log "$Yellow" " Restored stock physics via SteamCMD validate (left ${PREV_PHYSICS})."
        ;;
esac

if [[ "$DESIRED_PHYSICS" != "rubikon" ]]; then
    rubikon_uninstall
fi

case "$DESIRED_PHYSICS" in
    jolt) install_jolt ;;
    box3d) install_box3d ;;
    rubikon) rubikon_install ;;
esac

# Re-check at the end of physics/module mutations: steamcmd/update/install steps
# may have created or removed wallbugfix files after the early guard.
guard_rubikon_wallbugfix

printf '%s\n' "$DESIRED_PHYSICS" > "$PHYSICS_STAMP"

# https://github.com/timschumi/gmod-chttp
install_module \
    "chttp" \
    "timschumi/gmod-chttp" \
    "$(bool "${GMOD_HTTP_CLIENT:-gmod}" "chttp")" \
    false

# https://github.com/WilliamVenner/gmsv_reqwest
install_module \
    "reqwest" \
    "WilliamVenner/gmsv_reqwest" \
    "$(bool "${GMOD_HTTP_CLIENT:-gmod}" "reqwest")" \
    false

# https://github.com/RaphaelIT7/gmod-holylib
HOLYLIB_ON="$(bool "${GMOD_HOLYLIB:-0}" "1")"
HOLYLIB_CHANNEL="$(holylib_channel "${GMOD_HOLYLIB_CHANNEL:-release}")"
install_holylib_module "$HOLYLIB_ON" "$HOLYLIB_CHANNEL"

if [[ "$(holylib_needs_ghostinj "$HOLYLIB_ON" "$ARCH")" == "true" ]]; then
    install_holylib_ghostinj
elif [ -f /home/container/ghostinj.dll ]; then
    log "$Yellow" " Removing HolyLib ghostinj (disabled or 64-bit branch)"
    rm -f /home/container/ghostinj.dll
fi

# https://github.com/ncgst/gm_passlogpatch
install_module \
    "passlogpatch" \
    "ncgst/gm_passlogpatch" \
    "$(bool "${GMOD_MODULE_PASSLOGPATCH:-0}" "1")" \
    false

# https://github.com/shockpast/gm_tungstenite
install_module \
    "tungstenite" \
    "shockpast/gm_tungstenite" \
    "$(bool "${GMOD_MODULE_TUNGSTENITE:-0}" "1")" \
    false

# https://github.com/wrefgtzweve/gm_getregistry
install_module \
    "getregistry" \
    "wrefgtzweve/gm_getregistry" \
    "$(bool "${GMOD_MODULE_GETREGISTRY:-0}" "1")" \
    false

# https://github.com/FredyH/GWSockets
install_module \
    "gwsockets" \
    "FredyH/GWSockets" \
    "$(bool "${GMOD_MODULE_GWSOCKETS:-0}" "1")" \
    false

# https://github.com/WilliamVenner/gmsv_workshop
install_module \
    "workshop" \
    "WilliamVenner/gmsv_workshop" \
    "$(bool "${GMOD_MODULE_WORKSHOP:-0}" "1")" \
    false

# https://github.com/Pika-Software/gmsv_async_postgres
install_module \
    "async_postgres" \
    "Pika-Software/gmsv_async_postgres" \
    "$(bool "${GMOD_MODULE_POSTGRES:-0}" "1")" \
    false

# https://github.com/Pika-Software/gm_asyncio
install_module \
    "asyncio" \
    "Pika-Software/gm_asyncio" \
    "$(bool "${GMOD_MODULE_ASYNC_IO:-0}" "1")" \
    false

# https://github.com/Pika-Software/gm_efsw
install_module \
    "efsw" \
    "Pika-Software/gm_efsw" \
    "$(bool "${GMOD_MODULE_EFSW:-0}" "1")" \
    false

# https://github.com/WilliamVenner/gmsv_serverstat
install_module \
    "serverstat" \
    "WilliamVenner/gmsv_serverstat" \
    "$(bool "${GMOD_MODULE_SERVERSTAT:-0}" "1")" \
    false

# https://github.com/blueshank-gh/plugin_crashcapture
if [ "$ARCH" = "linux64" ]; then
    crashcapture_asset="plugin_crashcapture64_sv.so"
else
    crashcapture_asset="plugin_crashcapture86_sv.so"
fi

install_module \
    "crashcapture" \
    "blueshank-gh/plugin_crashcapture" \
    "$(bool "${GMOD_MODULE_CRASHCAPTURE:-0}" "1")" \
    true \
    "$crashcapture_asset"

# Append -usegh for HolyLib on 32-bit if the startup string omitted it.
if [[ "$(holylib_needs_usegh "$HOLYLIB_ON" "$ARCH")" == "true" ]]; then
    case " $PARSED " in
        *" -usegh "*) ;;
        *)
            PARSED="${PARSED} -usegh"
            log "$Green" " Appended -usegh for HolyLib (32-bit)"
            ;;
    esac
fi

# Switch to the container's working directory
cd /home/container || exit 1

# Display the command we're running in the output, and then execute it with the env
# from the container itself.
printf "\033[1m\033[33mcontainer@p1ka.eu~ \033[0m%s\n" "$PARSED"

# shellcheck disable=SC2086
exec env ${PARSED}
