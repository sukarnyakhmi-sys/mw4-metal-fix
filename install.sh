#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_DIR="$HOME/.config/mw4-metal-fix"
CACHE_DIR="$HOME/Library/Caches/mw4-metal-fix"

if [ $# -lt 1 ]; then
  echo "Usage: ./install.sh \"/path/to/Call of Duty - Modern Warfare 4 (2026)/sp26\""
  exit 1
fi

SP26_DIR="$(cd "$1" && pwd)"
TARGET_DYLIB="$SP26_DIR/sp26.dylib"
STOCK_DYLIB="$SP26_DIR/sp26.dylib.stock-v1"

echo "=== MW4 Apple Silicon Metal 4 Fix — Installer ==="
echo "Target sp26 directory: $SP26_DIR"

# 1. Verify target sp26.dylib exists
if [ ! -f "$TARGET_DYLIB" ] && [ ! -f "$STOCK_DYLIB" ]; then
  echo "ERROR: Could not find sp26.dylib in '$SP26_DIR'."
  echo "Make sure you have the base MW4 Mac Compatibility kit installed in your sp26 folder first."
  exit 1
fi

# 2. Verify clang, python3, and Apple Metal Toolchain (metal-opt, air-as, metal-readobj)
if ! command -v clang >/dev/null 2>&1; then
  echo "ERROR: clang not found. Install Xcode Command Line Tools: xcode-select --install"
  exit 1
fi

PYTHON_BIN="$(command -v python3 || true)"
if [ -z "$PYTHON_BIN" ]; then
  echo "ERROR: python3 not found."
  exit 1
fi

METAL_PATH="$(/usr/bin/xcrun --find metal 2>/dev/null || true)"
if [ -z "$METAL_PATH" ]; then
  echo "ERROR: Apple Metal compiler toolchain not found."
  echo "Fix: Install Xcode (or run: xcodebuild -downloadComponent MetalToolchain) and re-run ./install.sh."
  exit 1
fi
METAL_BIN="$(dirname "$METAL_PATH")"
for tool in metal-opt air-as metal-readobj; do
  if [ ! -x "$METAL_BIN/$tool" ]; then
    echo "ERROR: Missing '$tool' in $METAL_BIN."
    echo "Run: xcodebuild -downloadComponent MetalToolchain"
    exit 1
  fi
done
echo "Found Metal toolchain: $METAL_BIN"
echo "Found Python 3:        $PYTHON_BIN"

# 3. Back up stock sp26.dylib once (NEVER overwrite an existing stock backup)
if [ ! -f "$STOCK_DYLIB" ]; then
  if strings "$TARGET_DYLIB" 2>/dev/null | grep -q "MW4 Metal 4 Universal Fix"; then
    echo "ERROR: $TARGET_DYLIB is already patched, and $STOCK_DYLIB backup is missing."
    exit 1
  fi
  echo "Backing up original sp26.dylib -> sp26.dylib.stock-v1"
  cp -p "$TARGET_DYLIB" "$STOCK_DYLIB"
else
  echo "Keeping existing stock backup: $STOCK_DYLIB"
fi

# 4. Install JIT shader patcher & write dynamic user config
mkdir -p "$CONFIG_DIR" "$CACHE_DIR"
cp "$SCRIPT_DIR/src/mw4_patch_shader.py" "$CONFIG_DIR/mw4_patch_shader.py"
chmod +x "$CONFIG_DIR/mw4_patch_shader.py"

cat > "$CONFIG_DIR/config" <<EOF
STOCK_DYLIB=$STOCK_DYLIB
PATCHER_PY=$CONFIG_DIR/mw4_patch_shader.py
PYTHON_BIN=$PYTHON_BIN
METAL_BIN=$METAL_BIN
CACHE_DIR=$CACHE_DIR
EOF
echo "Wrote config: $CONFIG_DIR/config"

# 5. Compile & ad-hoc sign x86_64 sp26.dylib wrapper
TMP_DYLIB="$CONFIG_DIR/sp26_shader_fix.dylib"
echo "Compiling sp26.dylib (x86_64 Mach-O for CrossOver/Rosetta 2)..."
clang -arch x86_64 -O2 -Wall -Wextra -dynamiclib -fobjc-arc \
  -install_name @rpath/sp26.dylib \
  -framework Foundation -framework Metal \
  "$SCRIPT_DIR/src/sp26_shader_fix.m" -o "$TMP_DYLIB"

codesign --force --sign - "$TMP_DYLIB"
codesign --verify --strict "$TMP_DYLIB"

cp -p "$TMP_DYLIB" "$TARGET_DYLIB"
codesign --verify --strict "$TARGET_DYLIB"

echo ""
echo "=== INSTALL COMPLETE ==="
echo "  Installed: $TARGET_DYLIB"
echo "  Backup:    $STOCK_DYLIB"
echo "  Cache:     $CACHE_DIR"
echo "  Log:       $HOME/Library/Logs/mw4-metal-fix.log"
echo ""
echo "Launch MW4 via CrossOver Preview 27 / D3DMetal 4 as usual."
echo "Note: The first time a mission loads a new fog/lighting shader, there is a one-time ~100ms"
echo "JIT patch pause; every launch after that loads instantaneously from cache."
