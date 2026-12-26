#!/bin/sh
# ブリッジを Developer ID Application 証明書でコード署名する。
#
# 使い方:
#   scripts/sign.sh "Developer ID Application: 名前 (TeamID)"
#   CODESIGN_IDENTITY="Developer ID Application: 名前 (TeamID)" scripts/sign.sh
#
# 証明書名は `security find-identity -v -p codesigning` で確認できる。
# ヘッドレスモードの恒常許可（mcp-server approve --always）は
# 署名済みエージェントが条件のため、ビルドのたびに署名し直すこと。
set -eu

IDENTITY="${1:-${CODESIGN_IDENTITY:-}}"
if [ -z "$IDENTITY" ]; then
    echo "証明書名を指定してください:" >&2
    echo "  scripts/sign.sh \"Developer ID Application: 名前 (TeamID)\"" >&2
    echo "候補:" >&2
    security find-identity -v -p codesigning >&2 || true
    exit 2
fi

cd "$(dirname "$0")/.."

swift build -c release
BIN=".build/release/xcode-mcp-http-bridge"

codesign --force --options runtime --timestamp \
    --sign "$IDENTITY" \
    "$BIN"
codesign --verify --verbose "$BIN"
codesign -dv "$BIN" 2>&1 | grep -E '^(Identifier|TeamIdentifier|Authority)=' || true

echo "署名完了: $BIN"
