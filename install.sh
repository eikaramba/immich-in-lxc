#!/bin/bash

# -------------------
# Include helper functions
# -------------------
source "./helpers.sh"


# -------------------
# Check services are off
# -------------------

check_services_off() {
    local services=(
        "immich-web.service"
        "immich-ml.service"
    )

    for svc in "${services[@]}"; do
        if systemctl list-unit-files --type=service 2>/dev/null | grep -q "^${svc}"; then
            if systemctl is-active --quiet "$svc"; then
                echo "Service $svc is RUNNING — expected OFF."
                echo "To stop services (as root):"
                echo "systemctl stop $svc"
                return 1
            else
                echo "Service $svc exists and is OFF."
            fi
        else
            echo "Service $svc does not exist yet — treating as OFF."
        fi
    done

    return 0
}

# -------------------
# Check current user
# -------------------

check_user_id () {
    if [ "$EUID" -eq 0 ]; then
        echo "Error: This script should NOT be run as root."
        exit 1
    fi
}


# -------------------
# Create env file if it does not exist
# -------------------
SCRIPT_DIR=$PWD

create_install_env_file () {
    if [ ! -f "$SCRIPT_DIR/.env" ]; then
        echo "Error: .env file not found"
        echo "Create one by modifying an example file example.env"
        echo "cp example.env .env"
        exit 1
    fi
}


# -------------------
# Load environment variables from env file
# -------------------

load_environment_variables () {
    cd "$SCRIPT_DIR"
    set -a
    . ./.env
    set +a
}


# -------------------
# Common variables
# -------------------
set_common_variables () {
    set -a
    INSTALL_DIR_src=$INSTALL_DIR/source
    INSTALL_DIR_app=$INSTALL_DIR/app
    INSTALL_DIR_ml=$INSTALL_DIR_app/machine-learning
    INSTALL_DIR_geo=$INSTALL_DIR/geodata
    TMP_DIR=/tmp/$(whoami)/immich-in-lxc/
    REPO_URL="https://github.com/immich-app/immich"
    NODE_OPTIONS="--max-old-space-size=4096"
    set +a
}


# -------------------
# Review environment variables
# -------------------

review_install_information () {
    echo "------------------Installation Configuration from .env------------------"
    echo "Desired version: $REPO_TAG"
    echo "Install Location: $INSTALL_DIR"
    echo "Upload Location: $UPLOAD_DIR"
    echo "isCUDA: $isCUDA"
    echo "PROXY_NPM: $PROXY_NPM"
    echo "PROXY_NPM_DIST: $PROXY_NPM_DIST"
    echo "PROXY_POETRY: $PROXY_POETRY"
    echo
}


# -------------------
# Check if node is installed
# -------------------

install_node () {
    # Node version the release is built for (.nvmrc: 24.x for Immich v3, 26.x for v4)
    local NODE_VERSION="24"
    if [[ -f "$INSTALL_DIR_src/.nvmrc" ]]; then
        NODE_VERSION="$(tr -d '[:space:]v' < "$INSTALL_DIR_src/.nvmrc")"
    fi

    # pct exec / systemd do not load nvm: source it instead of trusting "command -v node"
    export NVM_DIR="$HOME/.nvm"
    if [ ! -s "$NVM_DIR/nvm.sh" ]; then
        echo "Installing nvm for current user"
        curl -o- https://raw.githubusercontent.com/nvm-sh/nvm/v0.40.3/install.sh | bash
    fi
    # nvm.sh is not "set -u" safe
    set +u
    \. "$NVM_DIR/nvm.sh"
    if [ -n "${PROXY_NPM_DIST:-}" ]; then
        export NVM_NODEJS_ORG_MIRROR=$PROXY_NPM_DIST
    fi
    nvm install "$NODE_VERSION"
    nvm use "$NODE_VERSION"
    # Pin a concrete version: an "lts/*" default drifts to a newer, uninstalled major
    # and the services then fail with "exec: node: not found" (start.sh uses the default).
    nvm alias default "$(nvm current)"
    set -u

    # Get required pnpm version from source package.json if available
    local PNPM_VERSION="11"
    if [[ -f "$INSTALL_DIR_src/package.json" ]]; then
        local PKG_PNPM
        PKG_PNPM="$(jq -r '.packageManager // empty' "$INSTALL_DIR_src/package.json" | grep -oP '[\d.]+')" || true
        if [[ -n "$PKG_PNPM" ]]; then
            PNPM_VERSION="$PKG_PNPM"
        fi
    fi

    # Global npm packages are per Node version under nvm, so a new Node has no pnpm yet
    if ! command -v pnpm &> /dev/null || [[ "$(pnpm -v 2>/dev/null)" != "$PNPM_VERSION"* ]]; then
        echo "Installing pnpm@${PNPM_VERSION}"
        npm install -g "pnpm@${PNPM_VERSION}"
    fi

    # Allow pnpm build scripts without interactive prompts
    pnpm config set --global dangerouslyAllowAllBuilds true 2>/dev/null || true

    echo "------------------Current versions------------------"
    echo "npm version: $(npm -v)"
    echo "node version: $(node -v)"
    echo "pnpm version: $(pnpm -v)"
    echo
}


# -------------------
# Install Rust (Immich v4+: native/ addon @immich/native-core, built with napi-rs)
# -------------------

install_rust () {
    if [[ ! -d "$INSTALL_DIR_src/native" ]]; then
        echo "No native/ directory in this release, skipping Rust."
        return 0
    fi

    # Toolchain version from the root mise.toml ("rust = { version = ... }"), same as upstream's Dockerfile
    local RUST_VERSION
    RUST_VERSION="$(grep -oP '^rust = \{ version = "\K[0-9.]+' "$INSTALL_DIR_src/mise.toml" 2>/dev/null || true)"
    if [[ -z "$RUST_VERSION" ]]; then
        RUST_VERSION="$(grep -oP '^channel = "\K[^"]+' "$INSTALL_DIR_src/native/crates/native_core_ffi/rust-toolchain.toml" 2>/dev/null || echo stable)"
    fi

    export CARGO_HOME="$HOME/.cargo"
    export RUSTUP_HOME="$HOME/.rustup"
    export PATH="$CARGO_HOME/bin:$PATH"

    if ! command -v rustup &> /dev/null; then
        echo "Installing rustup with Rust $RUST_VERSION"
        curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs \
            | sh -s -- -y --no-modify-path --profile minimal --default-toolchain "$RUST_VERSION"
    fi
    rustup toolchain install "$RUST_VERSION" --profile minimal
    # Ignore rust-toolchain.toml files (native_core_ffi lists Android/iOS/Windows targets)
    export RUSTUP_TOOLCHAIN="$RUST_VERSION"

    if ! command -v nasm &> /dev/null; then
        echo "ERROR: nasm is not installed (needed by rav1d in the native addon). Run pre-install.sh as root."
        exit 1
    fi
    if ! pkg-config --atleast-version=8.19 vips; then
        echo "ERROR: libvips >= 8.19 is required by Immich $REPO_TAG (found: $(pkg-config --modversion vips 2>/dev/null || echo none))."
        echo "Run pre-install.sh as root first."
        exit 1
    fi

    echo "rustc: $(rustc --version)"
}


# -------------------
# Check if dependencies are met
# -------------------

review_dependency () {
    if ! command -v ffmpeg &> /dev/null; then
        echo "ERROR: ffmpeg is not installed."
        echo "Please run pre-install.sh first"
        exit 1
    fi

    if ! command -v node &> /dev/null; then
        echo "ERROR: Node.js is not installed."
        exit 1
    fi

    if ! command -v python3 &> /dev/null; then
        echo "ERROR: Python is not installed."
        exit 1
    fi

    if ! command -v git &> /dev/null; then
        echo "ERROR: Git is not installed."
        exit 1
    fi

    # Check for uv
    if ! command -v uv &> /dev/null; then
        # Try sourcing the path
        export PATH="$HOME/.local/bin:$PATH"
        if ! command -v uv &> /dev/null; then
            echo "WARNING: uv is not installed. Falling back to poetry for ML install."
            echo "Install uv for faster ML dependency resolution: curl -LsSf https://astral.sh/uv/install.sh | sh"
        fi
    fi

    if [ "$isCUDA" = true ]; then
        if ! nvidia-smi &> /dev/null; then
            echo "ERROR: Nvidia driver is not installed, and isCUDA is set to true"
            exit 1
        fi
    fi

    echo "Dependency check passed!"
}


# -------------------
# Enable maintenance mode if upgrading
# -------------------

enable_maintenance_mode () {
    if [[ -f "$INSTALL_DIR_app/bin/immich-admin" && -f "$INSTALL_DIR/runtime.env" ]]; then
        echo "Enabling maintenance mode..."
        (
            set -a
            . "$INSTALL_DIR/runtime.env"
            set +a
            cd "$INSTALL_DIR_app/bin"
            ./immich-admin enable-maintenance-mode 2>/dev/null || true
        )
        export MAINT_MODE=1
    else
        echo "Skipping maintenance mode (first install or runtime.env not found)."
    fi
}



# -------------------
# Disable maintenance mode after upgrade
# -------------------

disable_maintenance_mode () {
    if [[ "${MAINT_MODE:-0}" == "1" && -f "$INSTALL_DIR_app/bin/immich-admin" && -f "$INSTALL_DIR/runtime.env" ]]; then
        echo "Disabling maintenance mode..."
        (
            set -a
            . "$INSTALL_DIR/runtime.env"
            set +a
            cd "$INSTALL_DIR_app/bin"
            ./immich-admin disable-maintenance-mode 2>/dev/null || true
        )
        unset MAINT_MODE
    fi
}



# -------------------
# Clean previous build
# -------------------

clean_previous_build () {
    confirm_destruction "$INSTALL_DIR_app"
    rm -rf "$INSTALL_DIR_app"
}


# -------------------
# Create folders
# -------------------

create_folders () {
    mkdir -p "$INSTALL_DIR_app"

    if [ ! -d "$UPLOAD_DIR" ]; then
        echo "$UPLOAD_DIR does not exist, creating one"
        mkdir -p "$UPLOAD_DIR"
    else
        echo "$UPLOAD_DIR already exists, skip creation"
    fi

    mkdir -p "$INSTALL_DIR_geo"
    mkdir -p "$TMP_DIR"
}

# -------------------
# Apply version specific git patches
# -------------------

git_patch () {
    if [ -d "$SCRIPT_DIR/git-patches/$REPO_TAG" ]; then
        (
            cd "$INSTALL_DIR_src"
            git apply "$SCRIPT_DIR/git-patches/$REPO_TAG"/*.patch
        )
    fi
}

# -------------------
# Remove mise tools that we do not need for server install
# -------------------
mise_local_override() {
    cd "$INSTALL_DIR_src"

    cat > mise.local.toml <<'EOF'
[settings]
disable_tools = [
  "flutter",
  "java",
  "rust",
  "opentofu",
  "terragrunt"
]
EOF
}

# -------------------
# Install immich-web-server
# -------------------

install_immich_web_server_pnpm () {
    cd "$INSTALL_DIR_src"

    # Set mirror for pnpm (if needed)
    if [ -n "${PROXY_NPM}" ]; then
        pnpm config set registry="$PROXY_NPM"
    fi

    # Enable corepack for consistent pnpm version
    export COREPACK_ENABLE_DOWNLOAD_PROMPT=0
    export CI=1
    corepack enable 2>/dev/null || true

    # Ensure pnpm allows builds without prompts
    pnpm config set --global dangerouslyAllowAllBuilds true 2>/dev/null || true

    # Increase Node.js heap size for Vite/Svelte web build
    export NODE_OPTIONS="--max-old-space-size=8192"

    # Install dependencies
    pnpm install --frozen-lockfile

    # --- Phase 1: Build base SDKs, native addon & server ---
    pnpm --filter @immich/sdk build
    pnpm --filter @immich/plugin-sdk build

    # Immich v4: image processing moved from sharp to a Rust addon that links the
    # system libvips (>= 8.19) through pkg-config. It must exist before the server build.
    if [[ -f native/crates/native_core_node/package.json ]]; then
        echo "Building native addon (@immich/native-core)..."
        pnpm --filter @immich/native-core build
        if ! compgen -G "native/crates/native_core_node/dist/*.node" > /dev/null; then
            echo "ERROR: native addon build produced no .node file"
            exit 1
        fi
    fi

    local USES_SHARP=false
    if jq -e '.dependencies.sharp' server/package.json > /dev/null; then
        USES_SHARP=true
    fi

    if [[ "$USES_SHARP" == true ]]; then
        export SHARP_IGNORE_GLOBAL_LIBVIPS=true
    fi
    pnpm --filter immich build
    unset SHARP_IGNORE_GLOBAL_LIBVIPS

    # --- Phase 2: Deploy server ---
    pnpm --filter immich --prod --frozen-lockfile --no-optional deploy "$INSTALL_DIR_app"

    if [[ "$USES_SHARP" == true ]]; then
        # Immich <= v3: rebuild sharp in the deployed directory against system libvips
        echo "Building Sharp against system libvips..."
        SHARP_FORCE_GLOBAL_LIBVIPS=true pnpm --config.verify-deps-before-run=false --dir "$INSTALL_DIR_app/node_modules/sharp" exec npm run build
    fi

    if [[ -f native/crates/native_core_node/package.json ]]; then
        # Load the deployed addon once: fails here (not at service start) on a libvips/ABI problem
        local addon_dir="$INSTALL_DIR_app/node_modules/@immich/native-core"
        if ! compgen -G "$addon_dir/dist/*.node" > /dev/null; then
            echo "ERROR: @immich/native-core was not deployed with its .node binary ($addon_dir/dist)"
            exit 1
        fi
        node --input-type=module -e "const m = await import('$addon_dir/dist/index.js'); console.log('native-core loaded, exports:', Object.keys(m).length)"
    fi

    # --- Phase 3: Build Web UI & CLI ---
    pnpm --filter immich-web build
    cp -a web/build "$INSTALL_DIR_app/www"

    pnpm --filter @immich/cli build
    pnpm --filter @immich/cli --frozen-lockfile --prod --no-optional deploy "$INSTALL_DIR_app/cli"
    mkdir -p "$INSTALL_DIR_app/bin"
    ln -sf ../cli/bin/immich "$INSTALL_DIR_app/bin/immich"

    # --- Phase 4: Build plugins (Immich v3 uses packages/plugin-core) ---
    export PATH="$HOME/.local/bin:$PATH"
    if ! command -v extism-js &> /dev/null || ! command -v wasm-merge &> /dev/null; then
        echo "extism-js or wasm-merge not found in PATH — installing..."
        curl -fsSL https://raw.githubusercontent.com/extism/js-pdk/main/install.sh | bash || true
        export PATH="$HOME/.local/bin:/usr/local/bin:$PATH"
    fi

    if [ -d "packages/plugin-core" ]; then
        echo "Building core plugin (@immich/plugin-core)..."
        pnpm --filter @immich/plugin-core build
        mkdir -p "$INSTALL_DIR_app/plugins/immich-plugin-core"
        cp -a packages/plugin-core/dist "$INSTALL_DIR_app/plugins/immich-plugin-core/"
        cp -a packages/plugin-core/manifest.json "$INSTALL_DIR_app/plugins/immich-plugin-core/"
        ln -sfn "$INSTALL_DIR_app/plugins/immich-plugin-core" "$INSTALL_DIR_app/corePlugin"
        echo "Core plugin build completed."
    elif [ -d "plugins" ]; then
        # Legacy fallback for older Immich versions
        (
            cd plugins
            pnpm install
            pnpm run build 2>/dev/null || true
        )
        mkdir -p "$INSTALL_DIR_app/corePlugin"
        if [ -d "./plugins/dist" ]; then
            cp -a ./plugins/dist "$INSTALL_DIR_app/corePlugin/"
            cp -a ./plugins/manifest.json "$INSTALL_DIR_app/corePlugin/manifest.json"
        fi
    else
        echo "Plugin directory not found — skipping plugin build."
    fi

    # Copy files
    cp -a LICENSE "$INSTALL_DIR_app/"
    cp -a i18n "$INSTALL_DIR/"
    cp -a server/bin/get-cpus.sh server/bin/start.sh "$INSTALL_DIR_app/" 2>/dev/null || true
    cp -a server/bin/immich-admin "$INSTALL_DIR_app/bin/" 2>/dev/null || true

    # Copy package.json to bin for immich-admin
    cp "$INSTALL_DIR_app/package.json" "$INSTALL_DIR_app/bin/" 2>/dev/null || true

    # Fix immich-admin path
    if [[ -f "$INSTALL_DIR_app/bin/immich-admin" ]]; then
        sed -i "s|^start|${INSTALL_DIR_app}/bin/start|" "$INSTALL_DIR_app/bin/immich-admin" 2>/dev/null || true
        chmod +x "$INSTALL_DIR_app/bin/immich-admin"
    fi

    # Hotfix for Sharp pixel limit during large image/HEIC metadata extraction
    local MEDIA_REPO_JS="$INSTALL_DIR_app/dist/repositories/media.repository.js"
    if [[ -f "$MEDIA_REPO_JS" ]]; then
        python3 - "$MEDIA_REPO_JS" <<'PY'
import sys
from pathlib import Path
p = Path(sys.argv[1])
if p.exists():
    s = p.read_text()
    old = "(0, sharp_1.default)(input).metadata()"
    new = "(0, sharp_1.default)(input, { unlimited: true, limitInputPixels: false }).metadata()"
    if new in s:
        print("Sharp pixel limit patch already present.")
    elif old in s:
        p.write_text(s.replace(old, new, 1))
        print("Sharp pixel limit patch applied.")
PY
    fi

    # Unset mirror for pnpm (if it was set)
    if [ -n "${PROXY_NPM}" ]; then
        pnpm config delete registry
    fi

    # Clean up NODE_OPTIONS after build is done
    unset NODE_OPTIONS
}


# -------------------
# Generate build-lock
# -------------------

generate_build_lock () {
    cd "$SCRIPT_DIR"

    REPO_URL_BASE_IMG="https://github.com/immich-app/base-images"

    tag=$(grep -oP '(?<=immich-app/base-server-dev:)[0-9]+' "$INSTALL_DIR_src/server/Dockerfile" 2>/dev/null | head -1 || echo "")

    if [[ -z "$tag" ]]; then
        echo "WARNING: Could not extract base-server-dev tag from server/Dockerfile. Trying 'main'..."
        tag="main"
    fi

    if [ -d base-images/.git ]; then
        echo "Updating existing base-images repo..."
        git -C base-images fetch --tags
        git -C base-images checkout "$tag" || {
            git -C base-images fetch origin "refs/tags/$tag:refs/tags/$tag"
            git -C base-images checkout "$tag"
        }
    else
        echo "Cloning fresh base-images repo at tag $tag..."
        safe_git_checkout "$REPO_URL_BASE_IMG" base-images "$tag"
    fi

    cd base-images/server/

    jq -s '.' packages/*.json > "$TMP_DIR/packages.json"
    jq -s '.' sources/*.json > "$TMP_DIR/sources.json"
    jq -n \
        --slurpfile sources "$TMP_DIR/sources.json" \
        --slurpfile packages "$TMP_DIR/packages.json" \
        '{sources: $sources[0], packages: $packages[0]}' \
        > "$INSTALL_DIR_app/build-lock.json"
}


# -------------------
# Install Immich-machine-learning (using uv if available, fallback to poetry)
# -------------------

install_immich_machine_learning () {
    cd "$INSTALL_DIR_src/machine-learning"

    # Ensure uv is in PATH
    export PATH="$HOME/.local/bin:$PATH"

    if command -v uv &> /dev/null; then
        install_ml_with_uv
    else
        echo "uv not found, falling back to poetry..."
        install_ml_with_poetry
    fi

    # Copy results
    cd "$INSTALL_DIR_src"
    cp -a machine-learning/ann machine-learning/immich_ml "$INSTALL_DIR_ml/"
}


install_ml_with_uv () {
    echo "Installing ML dependencies with uv..."
    cd "$INSTALL_DIR_src/machine-learning"

    export VIRTUAL_ENV="$INSTALL_DIR_ml/venv"
    mkdir -p "$INSTALL_DIR_ml"

    # Determine Python version
    local PYTHON_VERSION
    PYTHON_VERSION="$(python3 --version 2>&1 | awk '{print $2}' | cut -d. -f1,2)"

    if [ "$isCUDA" = true ]; then
        uv sync --extra cuda --no-dev --active --link-mode copy -n -p "python${PYTHON_VERSION}"
    elif [ "$isCUDA" = "rocm" ]; then
        # Source ROCm environment
        if [[ -f /etc/profile.d/rocm.sh ]]; then
            # shellcheck disable=SC1091
            source /etc/profile.d/rocm.sh
        fi

        # Install base ML dependencies (this installs CPU onnxruntime)
        uv sync --extra cpu --no-dev --active --link-mode copy -n -p "python${PYTHON_VERSION}"

        # Replace CPU onnxruntime with MIGraphX version inside the venv
        (
            # Activate venv and unset PYTHONPATH to avoid leaks
            unset PYTHONPATH
            . "$VIRTUAL_ENV/bin/activate"

            # Make sure we're using the venv's python, not user-local
            hash -r

            # Ensure pip is available inside the uv-created venv
            python3 -m ensurepip --upgrade 2>/dev/null || uv pip install pip

            # Step 1: Remove any user-local installs that could shadow the venv
            rm -rf "$HOME/.local/lib/python${PYTHON_VERSION}/site-packages/onnxruntime"
            rm -rf "$HOME/.local/lib/python${PYTHON_VERSION}/site-packages"/onnxruntime-*.dist-info
            rm -rf "$HOME/.local/lib/python${PYTHON_VERSION}/site-packages"/onnxruntime_migraphx*

            # Step 2: Uninstall both possible variants from the venv
            python3 -m pip uninstall -y onnxruntime 2>/dev/null || true
            python3 -m pip uninstall -y onnxruntime-migraphx 2>/dev/null || true

            # Step 3: Aggressively clean up leftover namespace dirs and metadata in the venv
            local site_pkgs
            site_pkgs="$(python3 -c 'import site; print(site.getsitepackages()[0])')"
            rm -rf "$site_pkgs/onnxruntime"
            rm -rf "$site_pkgs"/onnxruntime-*.dist-info
            rm -rf "$site_pkgs"/onnxruntime_migraphx*
            rm -rf "$site_pkgs"/onnxruntime_migraphx-*.dist-info

            # Step 4: Install onnxruntime-migraphx from AMD repo (force-reinstall to bypass any cached metadata)
            python3 -m pip install --no-cache-dir --force-reinstall --no-deps \
                onnxruntime-migraphx \
                -f https://repo.radeon.com/rocm/manylinux/rocm-rel-7.2.4/ \
                -f https://repo.radeon.com/rocm/manylinux/rocm-rel-7.2/

            # Re-install dependencies that --no-deps skipped
            python3 -m pip install --no-cache-dir \
                flatbuffers protobuf sympy coloredlogs

            # Step 5: Match upstream NumPy requirements (current MIGraphX supports NumPy 2).
            python3 -m pip install --force-reinstall "$(python3 -c 'import sys, tomllib; deps=tomllib.load(open(sys.argv[1], "rb"))["project"]["dependencies"]; print(next(d for d in deps if d.startswith("numpy")))' "$INSTALL_DIR_src/machine-learning/pyproject.toml")"

            # Step 6: Verify install location AND provider availability
            echo "Verifying ROCm ML setup..."
            python3 <<PYEOF
import sys
import onnxruntime as ort

ort_path = ort.__file__
expected_prefix = "$VIRTUAL_ENV"
if not ort_path.startswith(expected_prefix):
    print(f"FAIL: onnxruntime loaded from wrong location: {ort_path}")
    print(f"      Expected prefix: {expected_prefix}")
    sys.exit(1)

providers = ort.get_available_providers()
print(f'onnxruntime location: {ort_path}')
print(f'Available providers:  {providers}')

if 'MIGraphXExecutionProvider' not in providers:
    print('FAIL: MIGraphXExecutionProvider not found!')
    sys.exit(1)

print('SUCCESS: MIGraphX provider is available in the venv')
PYEOF
        )
    else
        uv sync --extra cpu --no-dev --active --link-mode copy -n -p "python${PYTHON_VERSION}"
    fi
}





install_ml_with_poetry () {
    echo "Installing ML dependencies with poetry..."
    cd "$INSTALL_DIR_src/machine-learning"

    python3 -m venv "$INSTALL_DIR_ml/venv"
    (
        unset PYTHONPATH
        . "$INSTALL_DIR_ml/venv/bin/activate"
        hash -r

        if [ -z "${PROXY_POETRY}" ]; then
            PROXY_POETRY=https://pypi.org/simple/
        fi
        python3 -m pip install poetry -i "$PROXY_POETRY"

        if [ -n "${PROXY_POETRY}" ]; then
            poetry source add --priority=primary langsam "$PROXY_POETRY"
        fi

        python3_version=$(python3 --version 2>&1 | awk -F' ' '{print $2}' | awk -F'.' '{print $2}')
        if [ "$python3_version" = 12 ]; then
            sed -i -e 's/<3.12/<4/g' pyproject.toml
            poetry update
        fi

        if [ "$isCUDA" = true ]; then
            poetry install --no-root --extras cuda
        elif [ "$isCUDA" = "rocm" ]; then
            if [[ -f /etc/profile.d/rocm.sh ]]; then
                # shellcheck disable=SC1091
                source /etc/profile.d/rocm.sh
            fi

            poetry install --no-root --extras cpu

            local PY_VER
            PY_VER="$(python3 --version 2>&1 | awk '{print $2}' | cut -d. -f1,2)"

            # Clean user-local shadows
            rm -rf "$HOME/.local/lib/python${PY_VER}/site-packages/onnxruntime"
            rm -rf "$HOME/.local/lib/python${PY_VER}/site-packages"/onnxruntime-*.dist-info
            rm -rf "$HOME/.local/lib/python${PY_VER}/site-packages"/onnxruntime_migraphx*

            # Uninstall both variants
            python3 -m pip uninstall -y onnxruntime 2>/dev/null || true
            python3 -m pip uninstall -y onnxruntime-migraphx 2>/dev/null || true

            # Clean venv site-packages
            local site_pkgs
            site_pkgs="$(python3 -c 'import site; print(site.getsitepackages()[0])')"
            rm -rf "$site_pkgs/onnxruntime"
            rm -rf "$site_pkgs"/onnxruntime-*.dist-info
            rm -rf "$site_pkgs"/onnxruntime_migraphx*
            rm -rf "$site_pkgs"/onnxruntime_migraphx-*.dist-info

            # Force-install MIGraphX
            python3 -m pip install --no-cache-dir --force-reinstall --no-deps \
                onnxruntime-migraphx \
                -f https://repo.radeon.com/rocm/manylinux/rocm-rel-7.2/

            python3 -m pip install --no-cache-dir flatbuffers protobuf sympy coloredlogs
            python3 -m pip install --force-reinstall "$(python3 -c 'import sys, tomllib; deps=tomllib.load(open(sys.argv[1], "rb"))["project"]["dependencies"]; print(next(d for d in deps if d.startswith("numpy")))' "$INSTALL_DIR_src/machine-learning/pyproject.toml")"

            # Verify
            python3 <<PYEOF
import sys
import onnxruntime as ort
ort_path = ort.__file__
expected_prefix = "$INSTALL_DIR_ml/venv"
if not ort_path.startswith(expected_prefix):
    print(f"FAIL: onnxruntime loaded from wrong location: {ort_path}")
    sys.exit(1)
providers = ort.get_available_providers()
print(f'onnxruntime location: {ort_path}')
print(f'Available providers:  {providers}')
if 'MIGraphXExecutionProvider' not in providers:
    print('FAIL: MIGraphXExecutionProvider not found!')
    sys.exit(1)
print('SUCCESS: MIGraphX provider is available in the venv')
PYEOF
        else
            poetry install --no-root --extras cpu
        fi

        if [ -n "${PROXY_POETRY}" ]; then
            poetry source remove langsam
        fi
    )
}





# -------------------
# Replace /usr/src
# -------------------

replace_usr_src () {
    cd "$INSTALL_DIR_app"
    # Never sed native binaries (*.node, e.g. the v4 Rust addon): a different-length string corrupts them
    grep -Rl --exclude='*.node' --exclude='*.so*' /usr/src | xargs -r -n1 sed -i -e "s@/usr/src@$INSTALL_DIR@g"
    ln -sf "$INSTALL_DIR_app/resources" "$INSTALL_DIR/"
    mkdir -p "$INSTALL_DIR/cache"

    sed -i -e "s@\"/cache\"@\"$INSTALL_DIR/cache\"@g" "$INSTALL_DIR_ml/immich_ml/config.py"

    grep -RlE --exclude='*.node' --exclude='*.so*' "\"/build\"|'/build'" | xargs -r -n1 sed -i \
        -e "s@\"/build\"@\"$INSTALL_DIR_app\"@g" \
        -e "s@'/build'@'$INSTALL_DIR_app'@g"
}


# -------------------
# Setup upload directory
# -------------------

setup_upload_folder () {
    ln -sf "$UPLOAD_DIR" "$INSTALL_DIR_app/upload"
    ln -sf "$UPLOAD_DIR" "$INSTALL_DIR_ml/upload"
}


# -------------------
# Download GeoNames
# -------------------

download_geonames () {
    cd "$INSTALL_DIR_geo"
    if [ ! -f "cities500.zip" ] || [ ! -f "admin1CodesASCII.txt" ] || [ ! -f "admin2Codes.txt" ] || [ ! -f "countryInfo.txt" ] || [ ! -f "ne_10m_admin_0_countries.geojson" ]; then
        echo "Incomplete geodata, start downloading"
        wget -o - https://download.geonames.org/export/dump/admin1CodesASCII.txt &
        wget -o - https://download.geonames.org/export/dump/admin2Codes.txt &
        wget -o - https://download.geonames.org/export/dump/countryInfo.txt &
        wget -o - https://download.geonames.org/export/dump/cities500.zip &
        wget -o - https://raw.githubusercontent.com/nvkelso/natural-earth-vector/v5.1.2/geojson/ne_10m_admin_0_countries.geojson &
        wait
        unzip -o cities500.zip
        date --iso-8601=seconds | tr -d "\n" > geodata-date.txt
    else
        echo "Geodata exists, skip downloading"
    fi

    cd "$INSTALL_DIR"
    ln -sf "$INSTALL_DIR_geo" "$INSTALL_DIR_app/"
}


# -------------------
# Create custom start.sh script
# -------------------

create_custom_start_script () {
    # Immich web and microservices
    cat <<EOF > "$INSTALL_DIR_app/start.sh"
#!/bin/bash

export NVM_DIR="$HOME/.nvm"
[ -s "\$NVM_DIR/nvm.sh" ] && \\. "\$NVM_DIR/nvm.sh"

export PATH=/usr/lib/jellyfin-ffmpeg:\$HOME/.local/bin:\$PATH

set -a
. $INSTALL_DIR/runtime.env
set +a

cd $INSTALL_DIR_app
entry=$INSTALL_DIR_app/dist/main.js
[ -f "\$entry" ] || entry=$INSTALL_DIR_app/dist/main
exec node "\$entry" "\$@"
EOF

    chmod 775 "$INSTALL_DIR_app/start.sh"

    # Also make start.sh available inside bin/ for immich-admin
    mkdir -p "$INSTALL_DIR_app/bin"
    cp -a "$INSTALL_DIR_app/start.sh" "$INSTALL_DIR_app/bin/start.sh"

    # Machine learning (standard upstream entrypoint via python -m immich_ml)
    cat <<EOF > "$INSTALL_DIR_ml/start.sh"
#!/bin/bash

export PATH=/usr/lib/jellyfin-ffmpeg:\$HOME/.local/bin:\$PATH

set -a
. $INSTALL_DIR/runtime.env
set +a

# Source ROCm environment if available
if [[ -f /etc/profile.d/rocm.sh ]]; then
    # shellcheck disable=SC1091
    source /etc/profile.d/rocm.sh
fi

cd $INSTALL_DIR_ml
. venv/bin/activate

exec python3 -m immich_ml
EOF

    chmod 775 "$INSTALL_DIR_ml/start.sh"
}


# -------------------
# Create runtime environment file
# -------------------

create_runtime_env_file () {
    cd "$INSTALL_DIR"
    if [ ! -f runtime.env ]; then
        if [ -f "$SCRIPT_DIR/runtime.env" ]; then
            cp "$SCRIPT_DIR/runtime.env" runtime.env
            echo "New runtime.env file created from the template"
        else
            echo "runtime.env not found, please clone the entire repo, exiting"
            exit 1
        fi
    fi
}


# -------------------
# Create symlinks for CLI tools
# -------------------

create_cli_symlinks () {
    # immich CLI
    if [[ -f "$INSTALL_DIR_app/cli/bin/immich" ]]; then
        ln -sf "$INSTALL_DIR_app/cli/bin/immich" "$INSTALL_DIR_app/bin/immich"
        echo "immich CLI symlink created"
    fi

    # immich-admin
    if [[ -f "$INSTALL_DIR_app/bin/immich-admin" ]]; then
        echo "immich-admin is available at: $INSTALL_DIR_app/bin/immich-admin"
        echo "To make it system-wide, run as root:"
        echo "  ln -sf $INSTALL_DIR_app/bin/immich-admin /usr/bin/immich-admin"
    fi
}


# -------------------
# Helper function that checks user consent
# -------------------

confirm_destruction() {
    local target="${1:-}"

    if [[ -z "$target" ]]; then
        echo "Error: no target path provided to confirm_destruction()" >&2
        exit 1
    fi

    echo "⚠️  WARNING: This operation would permanently DELETE everything under:"
    echo "    $target"
    echo
    read -rp "Are you sure you want to continue? Type 'Y' to proceed: " confirm

    if [[ "$confirm" != "Y" ]]; then
        echo "Aborted. Nothing will be deleted."
        exit 1
    fi
    return 0
}

set -euo pipefail
# set -x # Print each command (Debugging)

check_user_id
check_services_off
create_install_env_file
load_environment_variables
set_common_variables
review_install_information

# Check out the source and verify the toolchain/libraries it needs (Node from .nvmrc,
# Rust + libvips >= 8.19 for v4) BEFORE the old app is deleted: a missing dependency
# then aborts with the previous install still intact.
mkdir -p "$INSTALL_DIR"
safe_git_checkout "$REPO_URL" "$INSTALL_DIR_src" "$REPO_TAG"
install_node
install_rust
review_dependency
enable_maintenance_mode
clean_previous_build
create_folders
mise_local_override
git_patch
install_immich_web_server_pnpm
generate_build_lock
install_immich_machine_learning
replace_usr_src
setup_upload_folder
download_geonames
create_custom_start_script
create_runtime_env_file
create_cli_symlinks
disable_maintenance_mode

echo "================================================================"
echo "Installation/Upgrade Completed"
echo "================================================================"
echo "If this was first installation - run post-install.sh as root."
echo "  ./post-install.sh"
echo "================================================================"
echo "If this was an update, restart the services (as root):"
echo "  systemctl restart immich-web immich-ml"
echo "================================================================"
