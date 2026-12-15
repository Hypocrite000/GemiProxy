#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DIST_DIR="$ROOT_DIR/dist"
BUILD_MODE="native"
MAKE_DMG=false

usage() {
    cat <<EOF
Usage: $0 [--arm64 | --intel | --x86_64 | --all | --universal] [--dmg]

Options:
  (default)     Build for the current host architecture -> dist/GemiProxy.app (+ dist/GemiProxy.dmg)
  --arm64       Build Apple Silicon (arm64) only        -> dist/arm64/GemiProxy.app (+ dist/GemiProxy-arm64.dmg)
  --intel       Build Intel (x86_64) only               -> dist/x86_64/GemiProxy.app (+ dist/GemiProxy-x86_64.dmg)
  --x86_64      Alias for --intel
  --all         Build Apple Silicon & Intel separately  -> dist/GemiProxy-arm64.dmg & dist/GemiProxy-x86_64.dmg
  --universal   Build a single Universal Binary         -> dist/GemiProxy.app (+ dist/GemiProxy.dmg)
  --dmg         Package each built .app into a .dmg
EOF
}

for arg in "$@"; do
    case "$arg" in
        --arm64|--apple-silicon) BUILD_MODE="arm64" ;;
        --intel|--x86_64)        BUILD_MODE="x86_64" ;;
        --all|--split)           BUILD_MODE="all" ;;
        --universal)             BUILD_MODE="universal" ;;
        --dmg)                   MAKE_DMG=true ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            usage
            exit 1
            ;;
    esac
done

if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "Error: build.sh must be run on macOS (Darwin)."
    exit 1
fi

SWIFT_SOURCES=(
    "$ROOT_DIR/app/Sources/IPCClient.swift"
    "$ROOT_DIR/app/Sources/ServiceInstaller.swift"
    "$ROOT_DIR/app/Sources/StatusIcon.swift"
    "$ROOT_DIR/app/Sources/AgySsdGuard.swift"
    "$ROOT_DIR/app/Sources/main.swift"
)

ensure_rust_target() {
    local target="$1"
    if command -v rustup >/dev/null 2>&1; then
        if ! rustup target list --installed | grep -qx "$target"; then
            echo "==> Installing Rust target: $target..."
            rustup target add "$target"
        fi
    else
        echo "Warning: rustup not found in PATH; assuming Rust target '$target' is available."
    fi
}

build_variant() {
    local mode="$1"
    local app_dir=""
    local dmg_path=""
    local daemon_bin=""

    case "$mode" in
        native)
            app_dir="$DIST_DIR/GemiProxy.app"
            dmg_path="$DIST_DIR/GemiProxy.dmg"
            ;;
        arm64)
            app_dir="$DIST_DIR/arm64/GemiProxy.app"
            dmg_path="$DIST_DIR/GemiProxy-arm64.dmg"
            ;;
        x86_64)
            app_dir="$DIST_DIR/x86_64/GemiProxy.app"
            dmg_path="$DIST_DIR/GemiProxy-x86_64.dmg"
            ;;
        universal)
            app_dir="$DIST_DIR/GemiProxy.app"
            dmg_path="$DIST_DIR/GemiProxy.dmg"
            ;;
        *)
            echo "Error: Unknown build mode '$mode'."
            exit 1
            ;;
    esac

    echo ""
    echo "============================================================"
    echo "==> Building GemiProxy [$mode]"
    echo "============================================================"

    echo "==> 1. Building Rust daemon (gemiproxyd) [$mode]..."
    pushd "$ROOT_DIR/daemon" >/dev/null
    case "$mode" in
        native)
            cargo build --release
            daemon_bin="$ROOT_DIR/daemon/target/release/gemiproxyd"
            ;;
        arm64)
            ensure_rust_target "aarch64-apple-darwin"
            cargo build --release --target aarch64-apple-darwin
            daemon_bin="$ROOT_DIR/daemon/target/aarch64-apple-darwin/release/gemiproxyd"
            ;;
        x86_64)
            ensure_rust_target "x86_64-apple-darwin"
            cargo build --release --target x86_64-apple-darwin
            daemon_bin="$ROOT_DIR/daemon/target/x86_64-apple-darwin/release/gemiproxyd"
            ;;
        universal)
            ensure_rust_target "aarch64-apple-darwin"
            ensure_rust_target "x86_64-apple-darwin"
            cargo build --release --target aarch64-apple-darwin
            cargo build --release --target x86_64-apple-darwin
            mkdir -p "$ROOT_DIR/daemon/target/universal"
            lipo -create \
                "$ROOT_DIR/daemon/target/aarch64-apple-darwin/release/gemiproxyd" \
                "$ROOT_DIR/daemon/target/x86_64-apple-darwin/release/gemiproxyd" \
                -output "$ROOT_DIR/daemon/target/universal/gemiproxyd"
            daemon_bin="$ROOT_DIR/daemon/target/universal/gemiproxyd"
            ;;
    esac
    popd >/dev/null

    echo "==> 2. Building Swift menu bar app (GemiProxy) [$mode]..."
    rm -rf "$app_dir"
    mkdir -p "$app_dir/Contents/MacOS" "$app_dir/Contents/Helpers" "$app_dir/Contents/Resources"

    case "$mode" in
        native)
            swiftc -O "${SWIFT_SOURCES[@]}" -framework AppKit -framework IOKit -o "$app_dir/Contents/MacOS/GemiProxy"
            ;;
        arm64)
            swiftc -O -target arm64-apple-macos13.0 "${SWIFT_SOURCES[@]}" -framework AppKit -framework IOKit -o "$app_dir/Contents/MacOS/GemiProxy"
            ;;
        x86_64)
            swiftc -O -target x86_64-apple-macos13.0 "${SWIFT_SOURCES[@]}" -framework AppKit -framework IOKit -o "$app_dir/Contents/MacOS/GemiProxy"
            ;;
        universal)
            swiftc -O -target arm64-apple-macos13.0 "${SWIFT_SOURCES[@]}" -framework AppKit -framework IOKit -o "$DIST_DIR/GemiProxy-arm64"
            swiftc -O -target x86_64-apple-macos13.0 "${SWIFT_SOURCES[@]}" -framework AppKit -framework IOKit -o "$DIST_DIR/GemiProxy-x86_64"
            lipo -create "$DIST_DIR/GemiProxy-arm64" "$DIST_DIR/GemiProxy-x86_64" -output "$app_dir/Contents/MacOS/GemiProxy"
            rm -f "$DIST_DIR/GemiProxy-arm64" "$DIST_DIR/GemiProxy-x86_64"
            ;;
    esac

    echo "==> 3. Assembling GemiProxy.app bundle [$mode]..."
    cp "$ROOT_DIR/app/Info.plist" "$app_dir/Contents/Info.plist"
    cp "$daemon_bin" "$app_dir/Contents/Helpers/gemiproxyd"
    chmod +x "$app_dir/Contents/MacOS/GemiProxy" "$app_dir/Contents/Helpers/gemiproxyd"

    # Copy menu bar tray template icons (@1x and @2x)
    cp "$ROOT_DIR/app/Resources/TrayIconTemplate.png" "$app_dir/Contents/Resources/" 2>/dev/null || true
    cp "$ROOT_DIR/app/Resources/TrayIconTemplate@2x.png" "$app_dir/Contents/Resources/" 2>/dev/null || true

    # Generate AppIcon.icns from AppIcon.png using native macOS sips + iconutil
    local icon_src="$ROOT_DIR/app/Resources/AppIcon.png"
    if [[ -f "$icon_src" ]]; then
        echo "==> 3.5. Building AppIcon.icns..."
        local iconset_dir="$DIST_DIR/AppIcon.iconset"
        rm -rf "$iconset_dir"
        mkdir -p "$iconset_dir"
        for size in 16 32 128 256 512; do
            sips -z "$size" "$size" "$icon_src" --out "$iconset_dir/icon_${size}x${size}.png" >/dev/null
            local size2=$((size * 2))
            sips -z "$size2" "$size2" "$icon_src" --out "$iconset_dir/icon_${size}x${size}@2x.png" >/dev/null
        done
        iconutil -c icns "$iconset_dir" -o "$app_dir/Contents/Resources/AppIcon.icns"
        rm -rf "$iconset_dir"
    fi

    # Ad-hoc sign so macOS allows local execution cleanly
    codesign --force --deep --sign - "$app_dir"

    echo "==> Built: $app_dir"
    du -sh "$app_dir"
    lipo -info "$app_dir/Contents/MacOS/GemiProxy" "$app_dir/Contents/Helpers/gemiproxyd"

    if [[ "$MAKE_DMG" == "true" ]]; then
        rm -f "$dmg_path"
        hdiutil create -volname "GemiProxy" -srcfolder "$app_dir" -ov -format UDZO "$dmg_path"
        echo "==> Created DMG: $dmg_path"
    fi
}

if [[ "$BUILD_MODE" == "all" ]]; then
    build_variant "arm64"
    build_variant "x86_64"
else
    build_variant "$BUILD_MODE"
fi
