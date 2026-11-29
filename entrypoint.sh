#!/bin/bash
set -e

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

# Convert all of the "{{VARIABLE}}" parts of the command into the expected shell
# variable format of "${VARIABLE}" before evaluating the string and automatically
# replacing the values.
PARSED=$(echo "${STARTUP}" | sed -e 's/{{/${/g' -e 's/}}/}/g' | eval echo "$(cat -)")

# https://stackoverflow.com/questions/5947742/how-to-change-the-output-color-of-echo-in-linux
Default='\033[0m'       # Text Reset
Red='\033[1;31m'        # Red
Green='\033[1;32m'      # Green
Yellow='\033[1;33m'     # Yellow
Cyan='\033[1;36m'       # Cyan

mkdir -p /home/container/garrysmod/lua/bin
mkdir -p /home/container/garrysmod/addons

ARCH=linux
if [ "$GMOD_BRANCH" = "x86-64" ]; then
    mkdir -p /home/container/bin/linux64
    ARCH=linux64
else
    mkdir -p /home/container/bin/linux32
fi

if [ "${AUTO_UPDATE}" = "1" ] || { [ "$GMOD_BRANCH" = "x86-64" ] && [ ! -f "/home/container/srcds_run_x64" ]; }; then
    echo -e "${Default}[${Cyan}p1ka.eu${Default}]${Yellow} Updating Garry's Mod (branch: ${GMOD_BRANCH})..."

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
    echo -e "${Default}[${Cyan}p1ka.eu${Default}]${Yellow} No addons.yml found, creating default..."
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

if [[ -f "$CONFIG_YML" ]]; then
    if ! command -v yq &>/dev/null; then
        echo -e "${Default}[${Cyan}p1ka.eu${Default}]${Red} addons.yml found but 'yq' is not installed to parse it."
        exit 1
    fi

    if ! command -v jq &>/dev/null; then
        echo -e "${Default}[${Cyan}p1ka.eu${Default}]${Red} 'jq' is required but not installed."
        exit 1
    fi

    ADDONS_JSON=$(yq -o=json '.' "$CONFIG_YML")
    addon_count=$(echo "$ADDONS_JSON" | jq '.addons | length')

    for ((i = 0; i < addon_count; i++)); do
        addon=$(echo "$ADDONS_JSON" | jq -c ".addons[$i]")

        repo_url=$(echo "$addon" | jq -r '.url // empty')
        [[ -z "$repo_url" ]] && continue

        repo_name=$(echo "$addon" | jq -r '.name // empty')
        [[ -z "$repo_name" ]] && repo_name=$(echo "$repo_url" | sed -E 's#.*/([^/]+)\.git$#\1#')

        branch=$(echo "$addon" | jq -r '.branch // empty')
        auth_type=$(echo "$addon" | jq -r '.auth.type // "none"' | tr '[:upper:]' '[:lower:]')
        token_raw=$(echo "$addon" | jq -r '.auth.token // empty')
        username=$(echo "$addon" | jq -r '.auth.username // empty')

        # Token can be a literal value or "env:VAR_NAME" to pull from an env var
        token=""
        if [[ "$token_raw" == env:* ]]; then
            env_name="${token_raw#env:}"
            token="${!env_name}"
        else
            token="$token_raw"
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
                        echo -e "${Default}[${Cyan}p1ka.eu${Default}]${Yellow} Bitbucket auth for ${repo_name} needs 'username', skipping auth."
                    else
                        b64=$(printf '%s:%s' "$username" "$token" | base64 -w0)
                        extraheader=(-c "http.extraheader=Authorization: Basic ${b64}")
                    fi
                    ;;
                none) ;;
                *)
                    echo -e "${Default}[${Cyan}p1ka.eu${Default}]${Yellow} Unknown auth type '${auth_type}' for ${repo_name}, cloning without auth."
                    ;;
            esac
        fi

        echo -e "${Default}[${Cyan}p1ka.eu${Default}]${Green} Cloning ${repo_name}..."
        repo_path="/home/container/garrysmod/addons/${repo_name}"

        if [[ -d "$repo_path/.git" ]]; then
            cd "$repo_path" || continue
            git reset --hard
            git clean -fd
            git "${extraheader[@]}" pull
        else
            mkdir -p "$repo_path"
            git "${extraheader[@]}" clone ${branch:+--branch "$branch"} "$repo_url" "$repo_path"
            cd "$repo_path" || continue
        fi

        git submodule update --init --recursive
        cd /home/container || exit 1
    done
fi

bool() {
    if [ "$1" = "$2" ]; then
        echo true
    else
        echo false
    fi
}

get_github_asset_url() {
    repo_path="$1"
    file_name="$2"

    curl -fsSL "https://api.github.com/repos/${repo_path}/releases/latest" \
        | grep browser_download_url \
        | grep -m 1 -F "${file_name}" \
        | cut -d '"' -f 4
}

download_extract() {
    url="$1"
    dest="$2"

    echo -e "${Default}[${Cyan}p1ka.eu${Default}]${Green} Downloading '$url'..."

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
            echo -e "${Default}[${Cyan}p1ka.eu${Default}]${Green} Generated VDF for plugin '${name}' (reason: enabled as plugin)"
        fi
    elif [ -f "$vmf_path" ]; then
        echo -e "${Default}[${Cyan}p1ka.eu${Default}]${Yellow} Removing VDF for plugin '${name}' (reason: disabled/not_a_plugin)"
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

    if $is_enabled; then
        if [ -f "$file_path" ]; then
            echo -e "${Default}[${Cyan}p1ka.eu${Default}] Skipping '$name' module (reason: already installed)"
        else
            echo -e "${Default}[${Cyan}p1ka.eu${Default}]${Green} Installing '$name' module..."

            local download_name="gmsv_${name}_${ARCH}.${ext}"
            if [ -n "$download_name_override" ]; then
                download_name="$download_name_override"
            fi

            curl -L --fail \
                -o "$file_path" \
                "$(get_github_asset_url "$repo" "$download_name")"
        fi
    elif [ -f "$file_path" ]; then
        echo -e "${Default}[${Cyan}p1ka.eu${Default}]${Red} Purging '$name' module (reason: disabled)"
        rm -f "$file_path"
    fi

    install_vdf "$name" "$is_enabled" "$is_plugin"
}

# Rubikon via https://github.com/KabanFriends/vphysics-rubikon-shim
RUBIKON_DIR="/home/container/.rubikon"
RUBIKON_SHIM_DIR="${RUBIKON_DIR}/vphysics-rubikon-shim"
RUBIKON_SO="${RUBIKON_DIR}/tf2/bin/linux64/vphysics_rubikon.so"

rubikon_uninstall() {
    # Only act if a Rubikon install is present (the shim keeps an IVP backup).
    if [ -f "/home/container/bin/linux64/vphysics_srv_ivp.so" ] && [ -f "${RUBIKON_SHIM_DIR}/install.sh" ]; then
        echo -e "${Default}[${Cyan}p1ka.eu${Default}]${Yellow} Removing Rubikon, restoring IVP physics..."
        sh "${RUBIKON_SHIM_DIR}/install.sh" uninstall /home/container || true
    fi
}

rubikon_install() {
    if [ "$GMOD_BRANCH" != "dev" ]; then
        echo -e "${Default}[${Cyan}p1ka.eu${Default}]${Red} Rubikon needs the 'dev' game branch (current: ${GMOD_BRANCH}), keeping default physics."
        return 0
    fi

    echo -e "${Default}[${Cyan}p1ka.eu${Default}]${Green} Installing Rubikon Physics Engine..."
    mkdir -p "$RUBIKON_DIR"

    # Fetch vphysics_rubikon.so from the TF2 dedicated server.
    # Only downloads the library, not the whole server.
    if [ ! -f "$RUBIKON_SO" ] || [ "${AUTO_UPDATE}" = "1" ]; then
        echo 'regex:^bin/linux64/vphysics_rubikon\.so$' > "${RUBIKON_DIR}/filelist.txt"
        if ! DepotDownloader -app 232250 -os linux -osarch 64 \
            -filelist "${RUBIKON_DIR}/filelist.txt" \
            -dir "${RUBIKON_DIR}/tf2"; then
            echo -e "${Default}[${Cyan}p1ka.eu${Default}]${Yellow} Failed to download vphysics_rubikon.so from TF2."
        fi
    fi

    if [ ! -f "$RUBIKON_SO" ]; then
        echo -e "${Default}[${Cyan}p1ka.eu${Default}]${Red} vphysics_rubikon.so not found (you can place it manually at ${RUBIKON_SO}), keeping default physics."
        return 0
    fi

    # Fetch & build the shim.
    if [ -d "${RUBIKON_SHIM_DIR}/.git" ]; then
        git -C "$RUBIKON_SHIM_DIR" fetch --depth 1 origin \
            && git -C "$RUBIKON_SHIM_DIR" reset --hard FETCH_HEAD \
            || echo -e "${Default}[${Cyan}p1ka.eu${Default}]${Yellow} Could not update rubikon shim, using cached copy."
    else
        git clone --depth 1 https://github.com/KabanFriends/vphysics-rubikon-shim.git "$RUBIKON_SHIM_DIR" || return 0
    fi

    if ! make -C "$RUBIKON_SHIM_DIR"; then
        echo -e "${Default}[${Cyan}p1ka.eu${Default}]${Red} Failed to build rubikon shim, keeping default physics."
        return 0
    fi

    # Install. Safe to re-run every boot; re-applies after steamcmd restores IVP.
    sh "${RUBIKON_SHIM_DIR}/install.sh" install /home/container "$RUBIKON_SO" \
        || echo -e "${Default}[${Cyan}p1ka.eu${Default}]${Red} Rubikon install failed, keeping default physics."
}

if [ "${GMOD_PHYSICS_ENGINE}" = "rubikon" ]; then
    rubikon_install
else
    rubikon_uninstall
fi

# https://github.com/RaphaelIT7/VPhysics-Jolt
if [ "${GMOD_PHYSICS_ENGINE}" = "jolt" ]; then
    echo -e "${Default}[${Cyan}p1ka.eu${Default}]${Green} Installing Jolt Physics Engine..."

    if [ "$GMOD_BRANCH" = "x86-64" ]; then
        download_extract "$(get_github_asset_url "RaphaelIT7/VPhysics-Jolt" "linux64.zip")" "/home/container"
    else
        download_extract "$(get_github_asset_url "RaphaelIT7/VPhysics-Jolt" "linux32.zip")" "/home/container"
    fi

# https://github.com/Asphaltian/VPhysics-Box3D
elif [ "${GMOD_PHYSICS_ENGINE}" = "box3d" ]; then
    echo -e "${Default}[${Cyan}p1ka.eu${Default}]${Green} Installing Box3D Physics Engine..."

    if [ "$GMOD_BRANCH" = "x86-64" ]; then
        download_extract "$(get_github_asset_url "Asphaltian/VPhysics-Box3D" "gmod-linux-x64-dedicated.zip")" "/home/container/bin/linux64"
    else
        download_extract "$(get_github_asset_url "Asphaltian/VPhysics-Box3D" "gmod-linux-x86-dedicated.zip")" "/home/container/bin"
    fi
fi

# https://github.com/timschumi/gmod-chttp
install_module \
    "chttp" \
    "timschumi/gmod-chttp" \
    "$(bool "${GMOD_HTTP_CLIENT}" "chttp")" \
    false

# https://github.com/WilliamVenner/gmsv_reqwest
install_module \
    "reqwest" \
    "WilliamVenner/gmsv_reqwest" \
    "$(bool "${GMOD_HTTP_CLIENT}" "reqwest")" \
    false

# https://github.com/RaphaelIT7/gmod-holylib
install_module \
    "holylib" \
    "RaphaelIT7/gmod-holylib" \
    "$(bool "${GMOD_HOLYLIB}" "1")" \
    true

# https://github.com/ncgst/gm_passlogpatch
install_module \
    "passlogpatch" \
    "ncgst/gm_passlogpatch" \
    "$(bool "${GMOD_MODULE_PASSLOGPATCH}" "1")" \
    false

# https://github.com/shockpast/gm_tungstenite
install_module \
    "tungstenite" \
    "shockpast/gm_tungstenite" \
    "$(bool "${GMOD_MODULE_TUNGSTENITE}" "1")" \
    false

# https://github.com/wrefgtzweve/gm_getregistry
install_module \
    "getregistry" \
    "wrefgtzweve/gm_getregistry" \
    "$(bool "${GMOD_MODULE_GETREGISTRY}" "1")" \
    false

# https://github.com/FredyH/GWSockets
install_module \
    "gwsockets" \
    "FredyH/GWSockets" \
    "$(bool "${GMOD_MODULE_GWSOCKETS}" "1")" \
    false

# https://github.com/WilliamVenner/gmsv_workshop
install_module \
    "workshop" \
    "WilliamVenner/gmsv_workshop" \
    "$(bool "${GMOD_MODULE_WORKSHOP}" "1")" \
    false

# https://github.com/Pika-Software/gmsv_async_postgres
install_module \
    "async_postgres" \
    "Pika-Software/gmsv_async_postgres" \
    "$(bool "${GMOD_MODULE_POSTGRES}" "1")" \
    false

# https://github.com/Pika-Software/gm_asyncio
install_module \
    "asyncio" \
    "Pika-Software/gm_asyncio" \
    "$(bool "${GMOD_MODULE_ASYNC_IO}" "1")" \
    false

# https://github.com/Pika-Software/gm_efsw
install_module \
    "efsw" \
    "Pika-Software/gm_efsw" \
    "$(bool "${GMOD_MODULE_EFSW}" "1")" \
    false

# https://github.com/WilliamVenner/gmsv_serverstat
install_module \
    "serverstat" \
    "WilliamVenner/gmsv_serverstat" \
    "$(bool "${GMOD_MODULE_SERVERSTAT}" "1")" \
    false

# https://github.com/blueshank-gh/plugin_crashcapture
if [ "$GMOD_BRANCH" = "x86-64" ]; then
    crashcapture_asset="plugin_crashcapture64_sv.so"
else
    crashcapture_asset="plugin_crashcapture86_sv.so"
fi

install_module \
    "crashcapture" \
    "blueshank-gh/plugin_crashcapture" \
    "$(bool "${GMOD_MODULE_CRASHCAPTURE}" "1")" \
    true \
    "$crashcapture_asset"

# Switch to the container's working directory
cd /home/container || exit 1

# Display the command we're running in the output, and then execute it with the env
# from the container itself.
printf "\033[1m\033[33mcontainer@p1ka.eu~ \033[0m%s\n" "$PARSED"

# shellcheck disable=SC2086
exec env ${PARSED}
