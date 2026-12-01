#!/usr/bin/env bash
set -euo pipefail

CONFIG_DIR="$HOME/.config/mw4-metal-fix"
CACHE_DIR="$HOME/Library/Caches/mw4-metal-fix"
CLEAR_CACHE=0
SP26_ARG=""

for arg in "$@"; do
  if [ "$arg" = "--clear-cache" ]; then
    CLEAR_CACHE=1
  else
    SP26_ARG="$arg"
  fi
done

STOCK_DYLIB=""
if [ -n "$SP26_ARG" ]; then
  SP26_DIR="$(cd "$SP26_ARG" && pwd)"
  STOCK_DYLIB="$SP26_DIR/sp26.dylib.stock-v1"
elif [ -f "$CONFIG_DIR/config" ]; then
  STOCK_DYLIB="$(grep '^STOCK_DYLIB=' "$CONFIG_DIR/config" | cut -d= -f2- || true)"
fi

if [ -z "$STOCK_DYLIB" ] || [ ! -f "$STOCK_DYLIB" ]; then
  echo "ERROR: Could not locate sp26.dylib.stock-v1."
  echo "Usage: ./uninstall.sh \"/path/to/sp26\" [--clear-cache]"
  exit 1
fi

TARGET_DYLIB="${STOCK_DYLIB%.stock-v1}"
echo "Restoring $STOCK_DYLIB -> $TARGET_DYLIB"
cp -p "$STOCK_DYLIB" "$TARGET_DYLIB"
codesign --verify --strict "$TARGET_DYLIB" 2>/dev/null || true

if [ "$CLEAR_CACHE" -eq 1 ]; then
  rm -rf "$CACHE_DIR"
  echo "Cleared shader cache: $CACHE_DIR"
fi

echo "Uninstalled cleanly! Original stock sp26.dylib restored."
