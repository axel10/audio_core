#!/bin/bash

# FFmpeg source version comes from ffmpeg_version.env (FFMPEG_SRC_VERSION).
FFMPEG_SRC_VERSION_DEFAULT="9.1"

# URLs
FDK_AAC_URL="https://downloads.sourceforge.net/opencore-amr/fdk-aac-2.0.3.tar.gz"
OPUS_URL="https://downloads.xiph.org/releases/opus/opus-1.5.2.tar.gz"
LAME_GIT="https://github.com/axel10/lame-3.100"
RUST_FFMPEG_GIT="https://github.com/axel10/rust-ffmpeg"
VCPKG_GIT="https://github.com/microsoft/vcpkg.git"
VCPKG_PORT_NAME="ffmpeg-vibeflow-audio"
VCPKG_TRIPLET="x64-windows-audio"

# Root directory (script location)
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT_DIR"

# Central configuration
if [ -f "$ROOT_DIR/ffmpeg_version.env" ]; then
    # shellcheck source=/dev/null
    . "$ROOT_DIR/ffmpeg_version.env"
fi
FFMPEG_SRC_VERSION="${FFMPEG_SRC_VERSION:-$FFMPEG_SRC_VERSION_DEFAULT}"
FFMPEG_URL="https://ffmpeg.org/releases/ffmpeg-${FFMPEG_SRC_VERSION}.tar.xz"

echo "Downloading sources to $ROOT_DIR..."

is_windows_shell() {
    local uname_value
    uname_value="$(uname -s 2>/dev/null || true)"
    case "$uname_value" in
        MINGW*|MSYS*|CYGWIN*)
            return 0
            ;;
    esac
    case "$OS" in
        Windows_NT)
            return 0
            ;;
    esac
    return 1
}

dir_is_empty() {
    local dir_path="$1"
    [ -d "$dir_path" ] && [ -z "$(find "$dir_path" -mindepth 1 -maxdepth 1 -print -quit 2>/dev/null)" ]
}

ensure_vcpkg() {
    local vcpkg_root="${VCPKG_ROOT:-$ROOT_DIR/vcpkg}"
    local vcpkg_exe="$vcpkg_root/vcpkg.exe"

    if [ -x "$vcpkg_exe" ]; then
        echo "Using existing vcpkg at $vcpkg_root."
    else
        if [ ! -d "$vcpkg_root" ]; then
            echo "Cloning vcpkg from $VCPKG_GIT..."
            git clone "$VCPKG_GIT" "$vcpkg_root"
        else
            echo "vcpkg directory already exists, reusing $vcpkg_root."
        fi

        echo "Bootstrapping vcpkg..."
        (
            cd "$vcpkg_root" && \
            cmd.exe /c "bootstrap-vcpkg.bat -disableMetrics"
        )
    fi

    VCPKG_ROOT="$vcpkg_root"
}

if is_windows_shell; then
    if [ -d "$ROOT_DIR/windows/third_party/ffmpeg" ]; then
        echo "Prebuilt FFmpeg found at windows/third_party/ffmpeg. Skipping installation."
    else
        echo "Windows detected, downloading precompiled FFmpeg Windows libraries..."
        powershell -ExecutionPolicy Bypass -File "$ROOT_DIR/download-ffmpeg-windows.ps1"
    fi
else
    # 1. fdk-aac
    if [ ! -d "fdk-aac-2.0.3" ]; then
        echo "Downloading fdk-aac-2.0.3..."
        curl -L "$FDK_AAC_URL" -o fdk-aac-2.0.3.tar.gz
        tar -xzf fdk-aac-2.0.3.tar.gz
        rm fdk-aac-2.0.3.tar.gz
    else
        echo "fdk-aac-2.0.3 already exists, skipping."
    fi

    # 2. FFmpeg
    if [ ! -d "ffmpeg-${FFMPEG_SRC_VERSION}" ]; then
        echo "Downloading FFmpeg ${FFMPEG_SRC_VERSION}..."
        curl -L "$FFMPEG_URL" -o "ffmpeg-${FFMPEG_SRC_VERSION}.tar.xz"
        tar -xJf "ffmpeg-${FFMPEG_SRC_VERSION}.tar.xz"
        rm "ffmpeg-${FFMPEG_SRC_VERSION}.tar.xz"
    else
        echo "ffmpeg-${FFMPEG_SRC_VERSION} already exists, skipping."
    fi

    # 3. libopus
    if [ ! -d "opus-1.5.2" ]; then
        echo "Downloading libopus 1.5.2..."
        curl -L "$OPUS_URL" -o opus-1.5.2.tar.gz
        tar -xzf opus-1.5.2.tar.gz
        rm opus-1.5.2.tar.gz
    else
        echo "opus-1.5.2 already exists, skipping."
    fi

    # 4. LAME
    if [ ! -d "lame-3.100" ]; then
        echo "Cloning LAME from $LAME_GIT..."
        git clone "$LAME_GIT"
    else
        echo "lame-3.100 already exists, skipping."
    fi
fi

# 5. rust-ffmpeg
if [ ! -d "rust/rust-ffmpeg" ] || dir_is_empty "rust/rust-ffmpeg"; then
    echo "Cloning rust-ffmpeg from $RUST_FFMPEG_GIT..."
    rm -rf "rust/rust-ffmpeg"
    git clone "$RUST_FFMPEG_GIT" "rust/rust-ffmpeg"
else
    echo "rust/rust-ffmpeg already exists, skipping."
fi

echo "All sources are ready in $ROOT_DIR."
