#!/bin/bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
VER_RAW="$(tr -d ' \t\r\n' < "$ROOT_DIR/VERSION")"
TAG="${1:-v${VER_RAW}}"
OUT_DIR="${ROOT_DIR}/dist"
ARCHIVE_NAME="angum-${TAG}.tar.gz"

mkdir -p "$OUT_DIR"
rm -f "${OUT_DIR}/${ARCHIVE_NAME}" "${OUT_DIR}/SHA256SUMS"

# Preflight & L1 Simulation Release Gate before packaging
"$ROOT_DIR/scripts/preflight-check.sh" "$ROOT_DIR"
if [ ! -f "$ROOT_DIR/scripts/angum-sim.py" ]; then
    echo "[FAIL] Missing simulation runner: $ROOT_DIR/scripts/angum-sim.py" >&2
    exit 1
fi
python3 "$ROOT_DIR/scripts/angum-sim.py" --root "$ROOT_DIR" --level l1 --skip-preflight

STAGE_DIR=$(mktemp -d "/tmp/angum-release-build.XXXXXX")
trap 'rm -rf "$STAGE_DIR"' EXIT

PKG_DIR="${STAGE_DIR}/angum-${TAG}"
mkdir -p "$PKG_DIR"

cp -a "$ROOT_DIR/VERSION" "$ROOT_DIR/angum.sh" "$ROOT_DIR/lib" "$ROOT_DIR/py" "$ROOT_DIR/decoy" "$ROOT_DIR/client-routing" "$ROOT_DIR/guides" "$PKG_DIR/"
find "$PKG_DIR" -name "__pycache__" -type d -exec rm -rf {} + 2>/dev/null || true
chmod 755 "$PKG_DIR/angum.sh"
chmod 700 "$PKG_DIR"/py/*.py
[ -d "$PKG_DIR/py/angum" ] && chmod 755 "$PKG_DIR/py/angum" && chmod 644 "$PKG_DIR"/py/angum/*.py

tar -czf "${OUT_DIR}/${ARCHIVE_NAME}" -C "$STAGE_DIR" "angum-${TAG}"
(
    cd "$OUT_DIR"
    sha256sum "$ARCHIVE_NAME" > SHA256SUMS
)

echo "Built release artifact:"
echo "  ${OUT_DIR}/${ARCHIVE_NAME} ($(du -h "${OUT_DIR}/${ARCHIVE_NAME}" | awk '{print $1}'))"
echo "  ${OUT_DIR}/SHA256SUMS"
cat "${OUT_DIR}/SHA256SUMS"
