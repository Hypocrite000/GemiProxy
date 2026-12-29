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

SWIFT_SOURCES=()
while IFS= read -r src; do
    SWIFT_SOURCES+=("$src")
done < <(find "$ROOT_DIR/app/Sources" -type f -name '*.swift' | LC_ALL=C sort)

SWIFT_FRAMEWORKS=(
    -framework AppKit
    -framework SwiftUI
    -framework QuartzCore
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
            swiftc -O "${SWIFT_SOURCES[@]}" "${SWIFT_FRAMEWORKS[@]}" -o "$app_dir/Contents/MacOS/GemiProxy"
            ;;
        arm64)
            swiftc -O -target arm64-apple-macos13.0 "${SWIFT_SOURCES[@]}" "${SWIFT_FRAMEWORKS[@]}" -o "$app_dir/Contents/MacOS/GemiProxy"
            ;;
        x86_64)
            swiftc -O -target x86_64-apple-macos13.0 "${SWIFT_SOURCES[@]}" "${SWIFT_FRAMEWORKS[@]}" -o "$app_dir/Contents/MacOS/GemiProxy"
            ;;
        universal)
            swiftc -O -target arm64-apple-macos13.0 "${SWIFT_SOURCES[@]}" "${SWIFT_FRAMEWORKS[@]}" -o "$DIST_DIR/GemiProxy-arm64"
            swiftc -O -target x86_64-apple-macos13.0 "${SWIFT_SOURCES[@]}" "${SWIFT_FRAMEWORKS[@]}" -o "$DIST_DIR/GemiProxy-x86_64"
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

    # Copy Desktop Pet sprite packs if present
    if [[ -d "$ROOT_DIR/app/Resources/Packs" ]]; then
        cp -R "$ROOT_DIR/app/Resources/Packs" "$app_dir/Contents/Resources/Packs"
    fi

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
        create_pretty_dmg "$app_dir" "$dmg_path" "$mode"
    fi
}

create_pretty_dmg() {
    local app_dir="$1"
    local dmg_path="$2"
    local mode="$3"

    local vol_name="GemiProxy"
    local staging_dir="$DIST_DIR/.dmg-staging-$mode"
    local rw_dmg="$DIST_DIR/.GemiProxy-$mode-rw.dmg"
    local bg_tiff="$ROOT_DIR/assets/dmg-background.tiff"
    local bg_1x="$ROOT_DIR/assets/dmg-background.png"
    local bg_2x="$ROOT_DIR/assets/dmg-background@2x.png"
    local vol_icon="$app_dir/Contents/Resources/AppIcon.icns"

    # Window content size matches the 1x background dimensions (576x432);
    # macOS Finder window bounds include ~28px title bar height.
    local win_left=120
    local win_top=120
    local win_width=576
    local win_height=432
    local titlebar_height=28
    local win_right=$((win_left + win_width))
    local win_bottom=$((win_top + win_height + titlebar_height))

    echo "==> 4. Creating styled drag-to-install DMG ($dmg_path)..."

    rm -rf "$staging_dir" "$rw_dmg" "$dmg_path"
    mkdir -p "$staging_dir/.background"

    cp -R "$app_dir" "$staging_dir/GemiProxy.app"
    ln -s /Applications "$staging_dir/Applications"

    # Prepare Retina multi-resolution TIFF background if available
    local bg_filename=""
    if [[ -f "$bg_tiff" ]]; then
        cp "$bg_tiff" "$staging_dir/.background/background.tiff"
        bg_filename="background.tiff"
    elif [[ -f "$bg_1x" && -f "$bg_2x" ]]; then
        tiffutil -cathidpicheck "$bg_1x" "$bg_2x" -out "$staging_dir/.background/background.tiff" >/dev/null
        bg_filename="background.tiff"
    elif [[ -f "$bg_1x" ]]; then
        cp "$bg_1x" "$staging_dir/.background/background.png"
        bg_filename="background.png"
    fi

    if [[ -f "$vol_icon" ]]; then
        cp "$vol_icon" "$staging_dir/.VolumeIcon.icns"
    fi

    # Detach any leftover volume with the same name
    if [[ -d "/Volumes/$vol_name" ]]; then
        hdiutil detach "/Volumes/$vol_name" -force >/dev/null 2>&1 || true
    fi

    # Compute staging size + 32 MB headroom for HFS+ metadata & .DS_Store
    local staging_kb
    staging_kb=$(du -sk "$staging_dir" | awk '{print $1}')
    local dmg_size_mb=$(( (staging_kb / 1024) + 32 ))

    hdiutil create \
        -srcfolder "$staging_dir" \
        -volname "$vol_name" \
        -fs HFS+ \
        -fsargs "-c c=64,a=16,e=16" \
        -format UDRW \
        -size "${dmg_size_mb}m" \
        "$rw_dmg" >/dev/null

    local attach_out
    attach_out=$(hdiutil attach -readwrite -noverify -noautoopen "$rw_dmg")
    local device
    device=$(echo "$attach_out" | awk '/^\/dev\// {print $1; exit}')
    local mount_dir
    mount_dir=$(echo "$attach_out" | awk -F'\t' '/\/Volumes\// {print $NF; exit}')

    if [[ -z "$device" || -z "$mount_dir" ]]; then
        echo "Error: Failed to attach temporary DMG."
        rm -rf "$staging_dir" "$rw_dmg"
        exit 1
    fi

    # Apply custom volume icon attribute & hide .app extension if SetFile is present
    if command -v SetFile >/dev/null 2>&1; then
        if [[ -f "$mount_dir/.VolumeIcon.icns" ]]; then
            SetFile -a V "$mount_dir/.VolumeIcon.icns" || true
            SetFile -a C "$mount_dir" || true
        fi
        SetFile -a E "$mount_dir/GemiProxy.app" || true
    fi
    chflags hidden "$mount_dir/.background" 2>/dev/null || true

    # Configure Finder window appearance, Retina background, and icon positions
    local bg_applescript=""
    if [[ -n "$bg_filename" ]]; then
        bg_applescript="set background picture of viewOptions to file \".background:$bg_filename\""
    fi

    osascript <<EOF
tell application "Finder"
    tell disk "$vol_name"
        open
        set current view of container window to icon view
        set toolbar visible of container window to false
        set statusbar visible of container window to false
        set the bounds of container window to {$win_left, $win_top, $win_right, $win_bottom}
        set viewOptions to the icon view options of container window
        set arrangement of viewOptions to not arranged
        set icon size of viewOptions to 84
        set text size of viewOptions to 13
        $bg_applescript
        set position of item "GemiProxy.app" of container window to {224, 278}
        set position of item "Applications" of container window to {445, 278}
        close
        open
        update without registering applications
        delay 2
        close
    end tell
end tell
EOF

    # Ensure Finder flushes .DS_Store to disk before detaching
    sync
    sleep 1

    local detach_ok=false
    for _ in 1 2 3 4 5; do
        if hdiutil detach "$device" -quiet 2>/dev/null; then
            detach_ok=true
            break
        fi
        sleep 1
    done
    if [[ "$detach_ok" != "true" ]]; then
        hdiutil detach "$device" -force -quiet
    fi

    hdiutil convert "$rw_dmg" -format UDZO -imagekey zlib-level=9 -o "$dmg_path" >/dev/null
    rm -rf "$staging_dir" "$rw_dmg"
    echo "==> Created DMG: $dmg_path"
}

if [[ "$BUILD_MODE" == "all" ]]; then
    build_variant "arm64"
    build_variant "x86_64"
else
    build_variant "$BUILD_MODE"
fi
