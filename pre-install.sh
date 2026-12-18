#!/bin/bash

# -------------------
# Include helper functions
# -------------------
source "./helpers.sh"


# -------------------
# Common variables
# -------------------
set_common_variables () {
    set -a
    SCRIPT_DIR=$PWD
    REPO_URL="https://github.com/immich-app/base-images"
    APP_REPO_URL="https://github.com/immich-app/immich"
    BASE_IMG_REPO_DIR=$SCRIPT_DIR/base-images
    SOURCE_DIR=$SCRIPT_DIR/image-source
    LD_LIBRARY_PATH=/usr/local/lib
    # pct exec / minimal root shells have no /usr/local/bin, where mise, magick and vips land
    PATH="/usr/local/sbin:/usr/local/bin:$PATH"
    # Sources are cloned as $USER_TO_RUN but patched/submodule-updated as root: without this,
    # git aborts with "detected dubious ownership". Scoped to this script (env, not ~/.gitconfig).
    GIT_CONFIG_COUNT=1
    GIT_CONFIG_KEY_0=safe.directory
    GIT_CONFIG_VALUE_0='*'
    LD_RUN_PATH=/usr/local/lib
    REVISION_FILE=/root/.immich_library_revisions
    set_user_to_run
    set +a
}


# -------------------
# Pin base-images to the revision the Immich release was built with
# (REPO_TAG from .env -> server/Dockerfile base-server-dev:<tag>), so the
# libraries match the server/native code. Falls back to main.
# -------------------

resolve_base_images_ref () {
    BASE_IMG_REF=main
    local repo_tag=""
    if [ -f "$SCRIPT_DIR/.env" ]; then
        repo_tag="$(sed -n 's/^REPO_TAG=//p' "$SCRIPT_DIR/.env" | tail -1 | tr -d "\"' ")"
    fi
    if [ -n "$repo_tag" ]; then
        local tag
        tag="$(curl -fsSL --retry 3 "https://raw.githubusercontent.com/immich-app/immich/${repo_tag}/server/Dockerfile" \
            | grep -oP '(?<=immich-app/base-server-dev:)[0-9]+' | head -1)" || true
        if [ -n "$tag" ]; then
            BASE_IMG_REF="$tag"
        fi
    fi
    echo "Using base-images ref $BASE_IMG_REF (Immich ${repo_tag:-unknown})"
}


# -------------------
# Remove build folder function
# -------------------

function remove_build_folder () {
    cd "$1"
    if [ -d "build" ]; then
        rm -r build
    fi
}

# -------------------
# Install runtime component
# -------------------

install_runtime_component () {
    cd "$SCRIPT_DIR"

    apt install --no-install-recommends -y \
        redis
}


# -------------------
# Install build dependency
# -------------------

install_build_dependency () {
    cd "$SCRIPT_DIR"

    if [ -f /etc/os-release ]; then
        . /etc/os-release
    else
        echo "Error: /etc/os-release not found."
        exit 1
    fi

    ## Install common tools
    apt-get install --no-install-recommends -y \
        curl git python3-venv python3-dev unzip

    ## Install common build components
    apt-get install --no-install-recommends -y \
        autoconf \
        automake \
        build-essential \
        ccache \
        cmake \
        jq \
        libbrotli-dev \
        libde265-dev \
        libexif-dev \
        libexpat1-dev \
        libglib2.0-dev \
        libgsf-1-dev \
        liblcms2-2 \
        libspng-dev \
        librsvg2-dev \
        meson \
        nasm \
        ninja-build \
        pkg-config \
        wget \
        zlib1g \
        cpanminus

    # Install for imagick & sharp
    apt-get install --no-install-recommends -y \
        libtool \
        libltdl-dev \
        liblqr-1-0-dev \
        libopenjp2-7-dev \
        libaom-dev \
        libx265-dev \
        libgif-dev \
        libhwy-dev \
        libpango1.0-dev \
        libjpeg-dev \
        libpng-dev \
        libtiff-dev \
        liblcms2-dev \
        libxml2-dev \
        libfftw3-dev \
        libopenexr-dev \
        libzip-dev \
        libssl-dev \
        g++ \
        libimagequant-dev \
        libfontconfig1-dev \
        libcairo2-dev

    # Enable ccache for faster rebuilds
    export PATH="/usr/lib/ccache:$PATH"

    case "$ID" in
        ubuntu)
            echo "Detected Ubuntu. Running Ubuntu-specific script..."
            ./dep-ubuntu.sh
            JPEGLI_LIBJPEG_LIBRARY_SOVERSION="8"
            JPEGLI_LIBJPEG_LIBRARY_VERSION="8.2.2"
            ;;
        debian)
            echo "Detected Debian. Running Debian-specific script..."
            ./dep-debian.sh
            JPEGLI_LIBJPEG_LIBRARY_SOVERSION="62"
            JPEGLI_LIBJPEG_LIBRARY_VERSION="62.3.0"
            ;;
        *)
            echo "Unsupported OS ID: $ID"
            exit 1
            ;;
    esac
}


# -------------------
# Install ffmpeg automatically
# -------------------

retry() {
    local attempts=$1 delay=$2 n=1
    shift 2
    until "$@"; do
        if (( n >= attempts )); then
            echo "Command failed after $attempts attempts: $*" >&2
            return 1
        fi
        echo "Attempt $n/$attempts failed, retrying in ${delay}s: $*" >&2
        n=$((n + 1))
        sleep "$delay"
    done
}

install_ffmpeg () {
    # Major version of jellyfin-ffmpeg used by the upstream image (7 for Immich v3, 8 for v4)
    local major=7
    if [ -f "$BASE_IMG_REPO_DIR/server/packages/ffmpeg.json" ]; then
        major="$(jq -r '.version' "$BASE_IMG_REPO_DIR/server/packages/ffmpeg.json" | cut -d. -f1)"
    fi
    local pkg="jellyfin-ffmpeg${major}"

    if dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q "install ok installed"; then
        echo "Skipping ffmpeg installation, $pkg is already installed"
    else
        if ! apt-cache show "$pkg" &> /dev/null; then
            export SKIP_CONFIRM=true
            retry 4 5 bash -c 'set -o pipefail; curl -fsSL --retry 3 https://repo.jellyfin.org/install-debuntu.sh | sed "/apt install --yes jellyfin/,\$d" | bash'
            unset SKIP_CONFIRM
        fi
        # jellyfin-ffmpeg<N> conflicts with/replaces older majors, so this is also the upgrade path
        retry 4 10 apt-get install -y "$pkg"
    fi
    ln -sf /usr/lib/jellyfin-ffmpeg/ffmpeg  /usr/bin/ffmpeg
    ln -sf /usr/lib/jellyfin-ffmpeg/ffprobe /usr/bin/ffprobe
}


# -------------------
# Install PostgreSQL with VectorChord
# -------------------

install_postgresql () {
    if ! command -v psql &> /dev/null; then
        apt install -y postgresql-common
        /usr/share/postgresql-common/pgdg/apt.postgresql.org.sh -y
        apt install -y postgresql-17 postgresql-17-pgvector

        # VectorChord
        VCHORD_VERSION="1.1.1"
        PG_VC_FILE_NAME="postgresql-17-vchord_${VCHORD_VERSION}-1_$(dpkg --print-architecture).deb"
        if [ ! -f "/root/$PG_VC_FILE_NAME" ]; then
            wget -P /root/ "https://github.com/tensorchord/VectorChord/releases/download/${VCHORD_VERSION}/${PG_VC_FILE_NAME}"
        fi
        apt install -y "/root/$PG_VC_FILE_NAME"

        # Track VectorChord version
        echo "$VCHORD_VERSION" > /root/.vectorchord_version

        runuser -u postgres -- psql -c 'ALTER SYSTEM SET shared_preload_libraries = "vchord"'
        systemctl restart postgresql.service
        sleep 3
        runuser -u postgres -- psql -c 'CREATE EXTENSION IF NOT EXISTS vchord CASCADE'
    else
        echo "PostgreSQL is already installed. Verifying/updating VectorChord..."
        update_vectorchord
    fi
}


# -------------------
# Update VectorChord if needed
# -------------------

update_vectorchord () {
    local VCHORD_VERSION="1.1.1"
    local CURRENT_VERSION=""

    if [[ -f /root/.vectorchord_version ]]; then
        CURRENT_VERSION="$(cat /root/.vectorchord_version)"
    fi

    local PG_VERSION
    PG_VERSION=$(ls /etc/postgresql/ 2>/dev/null | sort -V | tail -1)
    PG_VERSION=${PG_VERSION:-17}

    if [[ "$CURRENT_VERSION" != "$VCHORD_VERSION" ]]; then
        echo "Updating VectorChord from ${CURRENT_VERSION:-unknown} to $VCHORD_VERSION (PG $PG_VERSION)..."

        # Vacuum dead tuples before upgrade (prevents #15588 "missing chunk ... for toast value" during reindex)
        runuser -u postgres -- psql -d immich -c "VACUUM (ANALYZE) smart_search;" 2>/dev/null || true
        runuser -u postgres -- psql -d immich -c "VACUUM (ANALYZE) face_search;" 2>/dev/null || true

        local PG_VC_FILE_NAME="postgresql-${PG_VERSION}-vchord_${VCHORD_VERSION}-1_$(dpkg --print-architecture).deb"
        if [ ! -f "/root/$PG_VC_FILE_NAME" ]; then
            wget -P /root/ "https://github.com/tensorchord/VectorChord/releases/download/${VCHORD_VERSION}/${PG_VC_FILE_NAME}"
        fi
        apt install -y "/root/$PG_VC_FILE_NAME"

        systemctl restart postgresql.service
        sleep 3
    fi

    # Always ensure the extension in the immich database is updated to the installed package version
    if runuser -u postgres -- psql -lqt 2>/dev/null | cut -d \| -f 1 | grep -qw immich; then
        echo "Ensuring VectorChord extension is updated in immich database..."
        runuser -u postgres -- psql -d immich -c "ALTER EXTENSION vector UPDATE;" 2>/dev/null || true
        runuser -u postgres -- psql -d immich -c "ALTER EXTENSION vchord UPDATE;" 2>/dev/null || true
        runuser -u postgres -- psql -d immich -c "REINDEX INDEX face_index;" 2>/dev/null || true
        runuser -u postgres -- psql -d immich -c "REINDEX INDEX clip_index;" 2>/dev/null || true
    fi

    echo "$VCHORD_VERSION" > /root/.vectorchord_version
    echo "VectorChord is at $VCHORD_VERSION"
}


# -------------------
# Change lock file permission
# -------------------

change_permission () {
    chmod 666 "$BASE_IMG_REPO_DIR"/server/sources/*.json
}


# -------------------
# Setup folders
# -------------------

setup_folders () {
    cd "$SCRIPT_DIR"

    if [ ! -d "$SOURCE_DIR" ]; then
        mkdir "$SOURCE_DIR"
    fi
    chown -R "$USER_TO_RUN":"$USER_TO_RUN" "$SOURCE_DIR"
}


# -------------------
# Change locale
# -------------------

change_locale () {
    if [ -f /etc/locale.gen ]; then
        sed -i 's/# en_US.UTF-8 UTF-8/en_US.UTF-8 UTF-8/' /etc/locale.gen
        locale-gen
    else
        echo "Creating locale.gen for container environment..."
        mkdir -p /etc
        echo "en_US.UTF-8 UTF-8" > /etc/locale.gen
        locale-gen || echo "locale-gen not available, skipping"
    fi
}


# -------------------
# Install mise from GitHub release
# (the apt repo keeps one version and its cached index often points at a
#  deleted deb; see community-scripts/ProxmoxVE#18099)
# -------------------

install_mise () {
    # Drop the legacy apt repo so it cannot break "apt update" later
    rm -f /etc/apt/sources.list.d/mise.list /etc/apt/keyrings/mise-archive-keyring.pub

    if ! command -v mise &> /dev/null; then
        echo "Installing mise from GitHub release..."
        local arch tag
        case "$(uname -m)" in
            x86_64)  arch="x64" ;;
            aarch64) arch="arm64" ;;
            *) echo "Unsupported architecture for mise: $(uname -m)" >&2; return 1 ;;
        esac
        tag=$(retry 3 5 curl -fsSLI -o /dev/null -w '%{url_effective}' https://github.com/jdx/mise/releases/latest)
        tag=${tag##*/}
        retry 3 5 curl -fsSL -o /usr/local/bin/mise \
            "https://github.com/jdx/mise/releases/download/${tag}/mise-${tag}-linux-${arch}"
        chmod +x /usr/local/bin/mise
        mise --version
    else
        echo "mise is already installed, skipping"
    fi
}


# -------------------
# Install uv (fast Python package manager)
# -------------------

install_uv () {
    if ! command -v uv &> /dev/null; then
        echo "Installing uv..."
        curl -LsSf https://astral.sh/uv/install.sh | sh
        # Source the env so uv is available in this session
        export PATH="$HOME/.local/bin:$PATH"
    else
        echo "uv is already installed, skipping"
    fi
    # Also make uv available to the immich user
    if id immich &>/dev/null; then
        su - immich -c 'curl -LsSf https://astral.sh/uv/install.sh | sh' 2>/dev/null || true
    fi
}


# -------------------
# Install extism-js and binaryen (needed for Immich plugins)
# -------------------

install_extism_tools () {
    if ! command -v extism-js &> /dev/null || ! command -v wasm-merge &> /dev/null; then
        echo "Installing extism-js and binaryen for Immich core plugins..."
        curl -fsSL https://raw.githubusercontent.com/extism/js-pdk/main/install.sh | bash
    else
        echo "extism-js and binaryen are already installed, skipping"
    fi

    # Ensure extism-js is in /usr/local/bin so non-root users (like 'immich') can execute it
    if [ -f /root/.local/bin/extism-js ] && [ ! -f /usr/local/bin/extism-js ]; then
        cp -a /root/.local/bin/extism-js /usr/local/bin/extism-js
        chmod 755 /usr/local/bin/extism-js
    elif [ -f /usr/local/bin/extism-js ]; then
        chmod 755 /usr/local/bin/extism-js
    fi
}


# -------------------
# Build jpegli
# -------------------

build_jpegli () {
    cd "$SCRIPT_DIR"

    SOURCE="$SOURCE_DIR/jpegli"

    JPEGLI_LIBJPEG_LIBRARY_SOVERSION="${JPEGLI_LIBJPEG_LIBRARY_SOVERSION:-62}"
    JPEGLI_LIBJPEG_LIBRARY_VERSION="${JPEGLI_LIBJPEG_LIBRARY_VERSION:-62.3.0}"

    if [ ! -f "$BASE_IMG_REPO_DIR/server/sources/jpegli.json" ]; then
        echo "jpegli.json not found in base-images, skipping separate jpegli build."
        return 0
    fi

    : "${JPEGLI_REVISION:=$(jq -cr '.revision' "$BASE_IMG_REPO_DIR/server/sources/jpegli.json")}"
    # Rebuild when upstream adds/changes a patch, not only when the revision moves
    local patch_hash=""
    if compgen -G "$BASE_IMG_REPO_DIR/server/sources/jpegli-patches/*.patch" > /dev/null; then
        patch_hash="+$(cat "$BASE_IMG_REPO_DIR"/server/sources/jpegli-patches/*.patch | sha256sum | cut -c1-12)"
    fi
    local tracked="${JPEGLI_REVISION}${patch_hash}"

    if ! needs_recompile "jpegli" "$tracked" && [ -e /usr/local/lib/libjpeg.so.62 ] \
        && [ "$(pkg-config --variable=libdir libjpeg 2>/dev/null)" = "/usr/local/lib" ]; then
        echo "jpegli is already at revision $JPEGLI_REVISION, skipping build."
        return 0
    fi

    echo "Building jpegli at revision $JPEGLI_REVISION..."
    [[ -d "$SOURCE" ]] && rm -rf "$SOURCE"

    safe_git_checkout https://github.com/google/jpegli.git "$SOURCE" "$JPEGLI_REVISION"

    cd "$SOURCE"
    git submodule update --init --depth 1 --recommend-shallow third_party/libjpeg-turbo

    local patch
    for patch in "$BASE_IMG_REPO_DIR"/server/sources/jpegli-patches/*.patch; do
        [ -f "$patch" ] || continue
        echo "Applying $(basename "$patch")"
        git apply -3 "$patch"
    done

    mkdir -p build
    cd build
    cmake \
        -DCMAKE_BUILD_TYPE=Release \
        -DBUILD_TESTING=OFF \
        -DJPEGLI_ENABLE_DOXYGEN=OFF \
        -DJPEGLI_ENABLE_MANPAGES=OFF \
        -DJPEGLI_ENABLE_BENCHMARK=OFF \
        -DJPEGLI_ENABLE_TOOLS=OFF \
        -DJPEGLI_ENABLE_DEVTOOLS=OFF \
        -DJPEGLI_ENABLE_FUZZERS=OFF \
        -DJPEGLI_ENABLE_JNI=OFF \
        -DJPEGLI_ENABLE_OPENEXR=OFF \
        -DJPEGLI_ENABLE_SJPEG=OFF \
        -DJPEGLI_ENABLE_SKCMS=OFF \
        -DJPEGLI_FORCE_SYSTEM_HWY=ON \
        -DJPEGLI_FORCE_SYSTEM_LCMS2=ON \
        -DJPEGLI_ENABLE_JPEGLI_LIBJPEG=ON \
        -DJPEGLI_INSTALL_JPEGLI_LIBJPEG=ON \
        -DJPEGLI_ENABLE_HWY_AVX3=ON \
        -DJPEGLI_ENABLE_HWY_AVX3_ZEN4=ON \
        -DJPEGLI_ENABLE_HWY_SVE=OFF \
        -DJPEGLI_ENABLE_HWY_SVE2=OFF \
        -DJPEGLI_ENABLE_HWY_SVE2_128=ON \
        -DJPEGLI_LIBJPEG_LIBRARY_SOVERSION="${JPEGLI_LIBJPEG_LIBRARY_SOVERSION}" \
        -DJPEGLI_LIBJPEG_LIBRARY_VERSION="${JPEGLI_LIBJPEG_LIBRARY_VERSION}" \
        -DLIBJPEG_TURBO_VERSION_NUMBER=2001005 \
        ..

    echo "Building jpegli using $(nproc) threads"
    cmake --build . -- -j"$(nproc)"
    cmake --install .

    ldconfig /usr/local/lib

    # Ubuntu ships libjpeg-turbo8 (soname 8, API 80), while upstream's Debian image has
    # libjpeg62-turbo (soname 62), so there jpegli replaces the system library at runtime.
    # Here jpegli's v62 jpeglib.h lands in /usr/local/include, but Ubuntu's libjpeg.pc makes
    # meson link the system /usr/lib/x86_64-linux-gnu/libjpeg.so (v8): libvips would then
    # compile against v62 headers and link a v8 library (ABI mismatch). Shadow the .pc so
    # headers and library both come from jpegli. Both libraries can be loaded in one process
    # (versioned symbols LIBJPEG_6.2 vs LIBJPEG_8.0).
    if [ "$JPEGLI_LIBJPEG_LIBRARY_SOVERSION" = "62" ]; then
        mkdir -p /usr/local/lib/pkgconfig
        cat > /usr/local/lib/pkgconfig/libjpeg.pc <<'PC'
prefix=/usr/local
exec_prefix=${prefix}
libdir=${exec_prefix}/lib
includedir=${prefix}/include

Name: libjpeg
Description: jpegli libjpeg-6.2 compatible library (Immich)
Version: 6.2.0
Libs: -L${libdir} -ljpeg
Cflags: -I${includedir}
PC
    fi
    if [ ! -e /usr/local/lib/libjpeg.so.62 ] || [ "$(pkg-config --variable=libdir libjpeg)" != "/usr/local/lib" ]; then
        echo "ERROR: jpegli is not installed as /usr/local/lib/libjpeg.so.62 / libjpeg.pc." >&2
        exit 1
    fi

    make clean
    remove_build_folder "$SOURCE"

    set_tracked_revision "jpegli" "$tracked"
}


# -------------------
# Build libjxl
# -------------------

build_libjxl () {
    cd "$SCRIPT_DIR"

    SOURCE="$SOURCE_DIR/libjxl"

    : "${LIBJXL_REVISION:=$(jq -cr '.revision' "$BASE_IMG_REPO_DIR/server/sources/libjxl.json")}"

    # Check if recompile is needed
    if ! needs_recompile "libjxl" "$LIBJXL_REVISION" && pkg-config --exists libjxl libjxl_threads; then
        echo "libjxl is already at revision $LIBJXL_REVISION, skipping build."
        return 0
    fi

    echo "Building libjxl at revision $LIBJXL_REVISION..."

    # Clean previous source if exists
    [[ -d "$SOURCE" ]] && rm -rf "$SOURCE"

    safe_git_checkout https://github.com/libjxl/libjxl.git "$SOURCE" "$LIBJXL_REVISION"

    cd "$SOURCE"

    git submodule update --init --recursive --depth 1 --recommend-shallow

    # Apply patches if legacy libjxl-patches exist
    if [ -f "$BASE_IMG_REPO_DIR/server/sources/libjxl-patches/jpegli-empty-dht-marker.patch" ]; then
        git apply "$BASE_IMG_REPO_DIR/server/sources/libjxl-patches/jpegli-empty-dht-marker.patch" || true
    fi
    if [ -f "$BASE_IMG_REPO_DIR/server/sources/libjxl-patches/jpegli-icc-warning.patch" ]; then
        git apply "$BASE_IMG_REPO_DIR/server/sources/libjxl-patches/jpegli-icc-warning.patch" || true
    fi

    remove_build_folder "$SOURCE"

    mkdir build
    cd build
    cmake \
        -DCMAKE_BUILD_TYPE=Release \
        -DBUILD_TESTING=OFF \
        -DJPEGXL_ENABLE_DOXYGEN=OFF \
        -DJPEGXL_ENABLE_MANPAGES=OFF \
        -DJPEGXL_ENABLE_PLUGIN_GIMP210=OFF \
        -DJPEGXL_ENABLE_BENCHMARK=OFF \
        -DJPEGXL_ENABLE_EXAMPLES=OFF \
        -DJPEGXL_FORCE_SYSTEM_BROTLI=ON \
        -DJPEGXL_FORCE_SYSTEM_HWY=ON \
        -DJPEGXL_ENABLE_HWY_AVX3=ON \
        -DJPEGXL_ENABLE_HWY_AVX3_ZEN4=ON \
        -DJPEGXL_ENABLE_HWY_SVE=OFF \
        -DJPEGXL_ENABLE_HWY_SVE2=OFF \
        -DJPEGXL_ENABLE_HWY_SVE2_128=ON \
        -DJPEGXL_ENABLE_PLUGINS=ON \
        ..
    echo "Building libjxl using $(nproc) threads"
    cmake --build . -- -j"$(nproc)"
    cmake --install .

    ldconfig /usr/local/lib

    if ! pkg-config --exists libjxl libjxl_threads; then
        echo "ERROR: libjxl was built but pkg-config cannot find libjxl/libjxl_threads." >&2
        exit 1
    fi

    make clean
    remove_build_folder "$SOURCE"
    rm -rf "$SOURCE/third_party/"

    set_tracked_revision "libjxl" "$LIBJXL_REVISION"
}


# -------------------
# Build libheif
# -------------------

build_libheif () {
    cd "$SCRIPT_DIR"

    SOURCE="$SOURCE_DIR/libheif"

    : "${LIBHEIF_REVISION:=$(jq -cr '.revision' "$BASE_IMG_REPO_DIR/server/sources/libheif.json")}"

    if ! needs_recompile "libheif" "$LIBHEIF_REVISION"; then
        echo "libheif is already at revision $LIBHEIF_REVISION, skipping build."
        return 0
    fi

    echo "Building libheif at revision $LIBHEIF_REVISION..."
    [[ -d "$SOURCE" ]] && rm -rf "$SOURCE"

    safe_git_checkout https://github.com/strukturag/libheif.git "$SOURCE" "$LIBHEIF_REVISION"

    cd "$SOURCE"

    remove_build_folder "$SOURCE"

    mkdir build
    cd build
    cmake --preset=release-noplugins \
        -DWITH_DAV1D=ON \
        -DENABLE_PARALLEL_TILE_DECODING=ON \
        -DWITH_LIBSHARPYUV=ON \
        -DWITH_LIBDE265=ON \
        -DWITH_AOM_DECODER=OFF \
        -DWITH_AOM_ENCODER=ON \
        -DWITH_X265=OFF \
        -DWITH_EXAMPLES=OFF \
        ..
    make install -j "$(nproc)"
    ldconfig /usr/local/lib

    make clean
    remove_build_folder "$SOURCE"

    set_tracked_revision "libheif" "$LIBHEIF_REVISION"
}


# -------------------
# Build libraw
# -------------------

build_libraw() {
    cd "$SCRIPT_DIR"

    SOURCE="$SOURCE_DIR/libraw"

    : "${LIBRAW_REVISION:=$(jq -cr '.revision' "$BASE_IMG_REPO_DIR/server/sources/libraw.json")}"

    # Check the library is really installed: a failed build used to record its revision anyway.
    if ! needs_recompile "libraw" "$LIBRAW_REVISION" && pkg-config --exists libraw_r; then
        echo "libraw is already at revision $LIBRAW_REVISION, skipping build."
        return 0
    fi

    echo "Building libraw at revision $LIBRAW_REVISION..."
    [[ -d "$SOURCE" ]] && rm -rf "$SOURCE"

    safe_git_checkout "https://github.com/libraw/libraw.git" "$SOURCE" "$LIBRAW_REVISION"

    cd "$SOURCE"
    # Without an install-sh here, autoconf searches ../.. for an aux dir and picks this repo
    # (it accepts "install.sh"), so libtoolize writes ltmain.sh there and automake fails with
    # "required file './ltmain.sh' not found". Seed install-sh to keep the aux dir in-tree.
    if [ ! -e install-sh ]; then
        cp "$(ls -d /usr/share/automake-*/ | sort -V | tail -1)install-sh" ./install-sh
    fi
    autoreconf --install

    mkdir -p build
    cd build

    ../configure --disable-examples
    echo "Building libraw using $(nproc) threads"
    make -j"$(nproc)"
    make install
    ldconfig /usr/local/lib

    if ! pkg-config --exists libraw_r; then
        echo "ERROR: libraw was built but pkg-config cannot find libraw_r." >&2
        exit 1
    fi

    make clean
    cd ..
    remove_build_folder "$SOURCE"

    set_tracked_revision "libraw" "$LIBRAW_REVISION"
}


# -------------------
# Build libultrahdr (Immich v4+, used by libvips >= 8.19 for UltraHDR gain maps)
# -------------------

build_libultrahdr () {
    cd "$SCRIPT_DIR"

    SOURCE="$SOURCE_DIR/libultrahdr"

    if [ ! -f "$BASE_IMG_REPO_DIR/server/sources/libultrahdr.json" ]; then
        echo "libultrahdr.json not found in base-images, skipping libultrahdr build."
        return 0
    fi

    : "${LIBULTRAHDR_REVISION:=$(jq -cr '.revision' "$BASE_IMG_REPO_DIR/server/sources/libultrahdr.json")}"

    if ! needs_recompile "libultrahdr" "$LIBULTRAHDR_REVISION" && pkg-config --exists libuhdr; then
        echo "libultrahdr is already at revision $LIBULTRAHDR_REVISION, skipping build."
        return 0
    fi

    echo "Building libultrahdr at revision $LIBULTRAHDR_REVISION..."
    [[ -d "$SOURCE" ]] && rm -rf "$SOURCE"

    safe_git_checkout https://github.com/google/libultrahdr.git "$SOURCE" "$LIBULTRAHDR_REVISION"

    cd "$SOURCE"
    remove_build_folder "$SOURCE"

    # Use the same libjpeg as libvips: jpegli (soname 62) when installed, see build_jpegli.
    local jpeg_args=()
    if [ -e /usr/local/lib/libjpeg.so.62 ] && [ -f /usr/local/include/jpeglib.h ]; then
        jpeg_args=(-DJPEG_INCLUDE_DIR=/usr/local/include -DJPEG_LIBRARY=/usr/local/lib/libjpeg.so)
    fi

    mkdir build
    cd build
    cmake \
        -DCMAKE_BUILD_TYPE=Release \
        -DUHDR_BUILD_EXAMPLES=OFF \
        -DUHDR_BUILD_TESTS=OFF \
        -DUHDR_BUILD_BENCHMARK=OFF \
        -DUHDR_BUILD_FUZZERS=OFF \
        -DUHDR_BUILD_JAVA=OFF \
        -DUHDR_ENABLE_HEIF=OFF \
        "${jpeg_args[@]}" \
        ..
    echo "Building libultrahdr using $(nproc) threads"
    cmake --build . -- -j"$(nproc)"
    cmake --install .
    rm -f /usr/local/lib/libuhdr.a
    ldconfig /usr/local/lib

    if ! pkg-config --exists libuhdr; then
        echo "ERROR: libultrahdr was built but pkg-config cannot find libuhdr." >&2
        exit 1
    fi

    remove_build_folder "$SOURCE"

    set_tracked_revision "libultrahdr" "$LIBULTRAHDR_REVISION"
}


# -------------------
# Build image magick
# -------------------

build_image_magick () {
    cd "$SCRIPT_DIR"

    SOURCE="$SOURCE_DIR/image-magick"

    : "${IMAGEMAGICK_REVISION:=$(jq -cr '.revision' "$BASE_IMG_REPO_DIR/server/sources/imagemagick.json")}"
    # The jxl/heic/dng coders link libjxl/libheif/libraw. libjxl changes its soname per
    # minor release (0.12 -> 0.13), and two libjxl versions in one process (IM coder +
    # vips-jxl) clash, so rebuild ImageMagick whenever one of those libraries moves.
    local deps_key
    deps_key="$(printf '%s ' "$(get_tracked_revision libjxl)" "$(get_tracked_revision libheif)" "$(get_tracked_revision libraw)" | sha256sum | cut -c1-12)"
    local tracked="${IMAGEMAGICK_REVISION}+${deps_key}"

    if ! needs_recompile "imagemagick" "$tracked" && pkg-config --exists MagickCore-7.Q16HDRI; then
        echo "ImageMagick is already at revision $IMAGEMAGICK_REVISION, skipping build."
        return 0
    fi

    echo "Building ImageMagick at revision $IMAGEMAGICK_REVISION..."
    [[ -d "$SOURCE" ]] && rm -rf "$SOURCE"

    safe_git_checkout https://github.com/ImageMagick/ImageMagick.git "$SOURCE" "$IMAGEMAGICK_REVISION"

    cd "$SOURCE"

    ./configure --with-modules CPPFLAGS="-DMAGICK_LIBRAW_VERSION_TAIL=202502"
    echo "Building ImageMagick using $(nproc) threads"
    make -j"$(nproc)"
    make install
    ldconfig /usr/local/lib

    # --with-modules: libraw/libjxl are linked by the coder modules, not by the magick binary
    local coders
    coders="$(ls -d /usr/local/lib/ImageMagick-7*/modules-*/coders | tail -1)"
    if ! ldd "$coders/dng.so" | grep -q libraw_r; then
        echo "ERROR: ImageMagick dng coder is not linked against libraw_r." >&2
        exit 1
    fi
    if pkg-config --exists libjxl && ! ldd "$coders/jxl.so" | grep -q "libjxl.so.$(pkg-config --modversion libjxl | cut -d. -f1,2)"; then
        echo "ERROR: ImageMagick jxl coder does not link the installed libjxl $(pkg-config --modversion libjxl)." >&2
        exit 1
    fi
    if ! pkg-config --exists MagickCore-7.Q16HDRI; then
        echo "ERROR: ImageMagick was built but pkg-config cannot find MagickCore-7.Q16HDRI." >&2
        exit 1
    fi

    # Same restrictive policy as the upstream Immich image (no delegates/URL/MSL coders).
    if [ -f "$BASE_IMG_REPO_DIR/server/policy.xml" ]; then
        install -m 644 "$BASE_IMG_REPO_DIR/server/policy.xml" /usr/local/etc/ImageMagick-7/policy.xml
    fi

    make clean

    set_tracked_revision "imagemagick" "$tracked"
}


# -------------------
# Build libvips
# -------------------

build_libvips () {
    cd "$SCRIPT_DIR"

    SOURCE="$SOURCE_DIR/libvips"

    : "${LIBVIPS_REVISION:=$(jq -cr '.revision' "$BASE_IMG_REPO_DIR/server/sources/libvips.json")}"
    # libvips links all of these; rebuild it when any of them was rebuilt (soname changes)
    local deps_key lib
    deps_key="$(for lib in jpegli libjxl libheif libraw libultrahdr imagemagick; do get_tracked_revision "$lib"; done | sha256sum | cut -c1-12)"
    local tracked="${LIBVIPS_REVISION}+${deps_key}"

    if ! needs_recompile "libvips" "$tracked" \
        && compgen -G "/usr/local/lib/vips-modules-*/vips-jxl.so" > /dev/null \
        && compgen -G "/usr/local/lib/vips-modules-*/vips-magick.so" > /dev/null \
        && { ! pkg-config --exists libuhdr || ldd /usr/local/lib/libvips.so.42 | grep -q "libuhdr"; } \
        && /usr/local/bin/vips --vips-config 2>/dev/null | grep -q "RAW load with libraw.*: true" \
        && { [ ! -e /usr/local/lib/libjpeg.so.62 ] || ldd /usr/local/lib/libvips.so.42 | grep -q "libjpeg.so.62"; }; then
        echo "libvips is already at revision $LIBVIPS_REVISION, skipping build."
        return 0
    fi

    echo "Building libvips at revision $LIBVIPS_REVISION..."
    [[ -d "$SOURCE" ]] && rm -rf "$SOURCE"

    safe_git_checkout https://github.com/libvips/libvips.git "$SOURCE" "$LIBVIPS_REVISION"

    cd "$SOURCE"

    if [ -f "$BASE_IMG_REPO_DIR/server/sources/libvips-patches/0001-put-other-loaders-ahead-of-dcrawload.patch" ]; then
        git apply "$BASE_IMG_REPO_DIR/server/sources/libvips-patches/0001-put-other-loaders-ahead-of-dcrawload.patch" || true
    fi

    remove_build_folder "$SOURCE"

    meson setup build --buildtype=release --libdir=lib -Dintrospection=disabled -Dtiff=disabled
    local features=(HAVE_LIBJXL HAVE_HEIF HAVE_LIBRAW HAVE_MAGICK7)
    if pkg-config --exists libuhdr; then
        features+=(HAVE_UHDR)
    fi
    for feature in "${features[@]}"; do
        if ! grep -q "^#define $feature" build/config.h; then
            echo "ERROR: libvips was configured without $feature (JXL/HEIF/RAW/ImageMagick/UltraHDR). Check the matching library build." >&2
            exit 1
        fi
    done
    if [ -e /usr/local/lib/libjpeg.so.62 ] && ! grep -q "/usr/local/lib/libjpeg.so" build/build.ninja; then
        echo "ERROR: jpegli is installed but libvips would link a different libjpeg (header/library ABI mismatch)." >&2
        exit 1
    fi
    cd build
    ninja install
    ldconfig /usr/local/lib

    remove_build_folder "$SOURCE"

    set_tracked_revision "libvips" "$tracked"
}

# -------------------
# Remove build dependency (conservative — keep what sharp needs)
# -------------------

remove_build_dependency () {
    # Only remove packages that are NOT needed by sharp/node-gyp at build time.
    # sharp requires pkg-config to find vips and all its dependencies' .pc files.
    # We keep: libexpat1-dev, libexif-dev, libspng-dev, libglib2.0-dev, librsvg2-dev,
    #          liblcms2-dev, libgsf-1-dev, libpango1.0-dev, libcairo2-dev, libfontconfig1-dev,
    #          and other -dev packages that vips.pc references.
    apt-get remove -y \
        libheif-dev \
        libvips-dev \
        2>/dev/null || true

    # NOTE: If you want to reclaim more space after install.sh has completed,
    # you can manually remove additional -dev packages. But do NOT remove them
    # before running install.sh, or sharp will fail to build.
}


# -------------------
# Add runtime dependency
# -------------------

add_runtime_dependency () {
    apt-get install --no-install-recommends -yqq \
        libde265-0 \
        libexif12 \
        libexpat1 \
        libgcc-s1 \
        libglib2.0-0 \
        libgomp1 \
        libgsf-1-114 \
        liblcms2-2 \
        liblqr-1-0 \
        libltdl7 \
        libmimalloc2.0 \
        libopenexr-3-1-30 \
        libopenjp2-7 \
        librsvg2-2 \
        libspng0 \
        migraphx \
        mesa-utils \
        mesa-va-drivers \
        mesa-vulkan-drivers \
        tini \
        wget \
        zlib1g \
        ocl-icd-libopencl1
    apt-get install --no-install-recommends -y \
        libio-compress-brotli-perl \
        libwebp7 \
        libwebpdemux2 \
        libwebpmux3 \
        libhwy1t64
}

set -xeuo pipefail

set_common_variables
init_revision_tracking
resolve_base_images_ref
safe_git_checkout "$REPO_URL" "$BASE_IMG_REPO_DIR" "$BASE_IMG_REF"
install_runtime_component
install_build_dependency
install_ffmpeg
install_postgresql
install_mise
install_uv
install_extism_tools
change_permission
setup_folders
change_locale
build_jpegli
build_libjxl
build_libheif
build_libraw
build_libultrahdr
build_image_magick
build_libvips
remove_build_dependency
add_runtime_dependency

echo "================================================================"
echo "Pre-install completed successfully!"
echo "Library revisions tracked in: $REVISION_FILE"
cat "$REVISION_FILE"
echo "================================================================"
