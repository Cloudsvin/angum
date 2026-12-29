#!/bin/bash
# =============================================================================
# Angum Installer & Updater (Ubuntu)
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/Cloudsvin/angum/main/install.sh | sudo bash
# Optional env overrides:
#   ANGUM_REPO="user/repo" ANGUM_TAG="v4.10.0" sudo -E bash install.sh
# =============================================================================
set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

ANGUM_REPO="${ANGUM_REPO:-Cloudsvin/angum}"
ANGUM_TAG="${ANGUM_TAG:-}"
ANGUM_INSTALL_BASE="/usr/local/lib/angum"
ANGUM_RELEASES_DIR="${ANGUM_INSTALL_BASE}/releases"
ANGUM_CURRENT_LINK="${ANGUM_INSTALL_BASE}/current"
SHORTCUT_BIN="/usr/local/bin/angum"

if [ "$EUID" -ne 0 ]; then
    echo -e "${RED}Ошибка: запустите установщик от имени root (sudo).${NC}" >&2
    exit 1
fi

if [ ! -f /etc/os-release ] || ! grep -qiE '^ID="?ubuntu"?$' /etc/os-release; then
    echo -e "${RED}Ошибка: поддерживается только ОС Ubuntu.${NC}" >&2
    exit 1
fi

if [[ "$ANGUM_REPO" == *"YOUR_GITHUB_USER"* ]]; then
    echo -e "${RED}Ошибка: не задан репозиторий ANGUM_REPO.${NC}" >&2
    echo -e "Укажите: ${YELLOW}ANGUM_REPO=\"ваш_ник/angum\" bash install.sh${NC}" >&2
    exit 1
fi

for cmd in curl tar sha256sum; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        DEBIAN_FRONTEND=noninteractive apt-get update -q >/dev/null 2>&1 || true
        DEBIAN_FRONTEND=noninteractive apt-get install -y curl tar coreutils ca-certificates >/dev/null 2>&1
        break
    fi
done

resolve_latest_tag() {
    local eff_url tag=""
    eff_url=$(curl -fsSLI -o /dev/null -w '%{url_effective}' --connect-timeout 8 --max-time 15 \
        "https://github.com/${ANGUM_REPO}/releases/latest" 2>/dev/null || true)
    if [[ "$eff_url" =~ /releases/tag/(v?[0-9]+\.[0-9]+\.[0-9]+[^/?#]*) ]]; then
        tag="${BASH_REMATCH[1]}"
    fi
    if [ -z "$tag" ]; then
        tag=$(curl -fsSL --connect-timeout 8 --max-time 15 \
            "https://api.github.com/repos/${ANGUM_REPO}/releases/latest" 2>/dev/null | \
            sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1 || true)
    fi
    echo "$tag"
}

if [ -z "$ANGUM_TAG" ]; then
    echo -e "${CYAN}Определение последнего релиза github.com/${ANGUM_REPO}...${NC}"
    ANGUM_TAG=$(resolve_latest_tag)
fi

if [ -z "$ANGUM_TAG" ]; then
    echo -e "${RED}Ошибка: не удалось определить последний релиз на github.com/${ANGUM_REPO}!${NC}" >&2
    exit 1
fi

TMP_DIR=$(mktemp -d "/tmp/angum-install.XXXXXX")
trap 'rm -rf "$TMP_DIR"' EXIT

ARCHIVE_NAME="angum-${ANGUM_TAG}.tar.gz"
DL_BASE="https://github.com/${ANGUM_REPO}/releases/download/${ANGUM_TAG}"

echo -e "${CYAN}Загрузка ${YELLOW}${ARCHIVE_NAME}${CYAN}...${NC}"
curl -fsSL --connect-timeout 10 --max-time 120 "${DL_BASE}/${ARCHIVE_NAME}" -o "${TMP_DIR}/${ARCHIVE_NAME}"

SHA_VERIFIED=0
if curl -fsSL --connect-timeout 8 --max-time 20 "${DL_BASE}/SHA256SUMS" -o "${TMP_DIR}/SHA256SUMS" 2>/dev/null; then
    EXPECTED_SHA=$(awk -v f="$ARCHIVE_NAME" '$2 == f || $2 == ("*" f) {print $1; exit}' "${TMP_DIR}/SHA256SUMS")
    if [ -n "$EXPECTED_SHA" ]; then
        ACTUAL_SHA=$(sha256sum "${TMP_DIR}/${ARCHIVE_NAME}" | awk '{print $1}')
        if [ "$ACTUAL_SHA" != "$EXPECTED_SHA" ]; then
            echo -e "${RED}[SECURITY] Контрольная сумма SHA-256 не совпала! Установка прервана.${NC}" >&2
            exit 1
        fi
        SHA_VERIFIED=1
        echo -e "${GREEN}[OK]${NC} Контрольная сумма SHA-256 подтверждена"
    fi
fi
if [ "$SHA_VERIFIED" -ne 1 ]; then
    if [ "${ANGUM_ALLOW_UNVERIFIED:-0}" = "1" ]; then
        echo -e "${YELLOW}[WARN]${NC} SHA256SUMS недоступен — продолжено по ANGUM_ALLOW_UNVERIFIED=1"
    else
        echo -e "${RED}[SECURITY] Файл SHA256SUMS отсутствует или не содержит хэш для ${ARCHIVE_NAME}! Установка прервана.${NC}" >&2
        echo -e "${YELLOW}Для принудительного обхода задайте ANGUM_ALLOW_UNVERIFIED=1.${NC}" >&2
        exit 1
    fi
fi

if tar -tzf "${TMP_DIR}/${ARCHIVE_NAME}" | grep -qE '(^/|(^|/)\.\.(/|$))'; then
    echo -e "${RED}[SECURITY] Архив содержит небезопасные пути! Установка прервана.${NC}" >&2
    exit 1
fi

mkdir -p "${TMP_DIR}/stage"
tar -xzf "${TMP_DIR}/${ARCHIVE_NAME}" -C "${TMP_DIR}/stage" --no-same-owner

REL_SRC="${TMP_DIR}/stage"
if [ ! -f "${REL_SRC}/angum.sh" ]; then
    FOUND=$(find "${TMP_DIR}/stage" -maxdepth 2 -name "angum.sh" | head -n 1)
    [ -n "$FOUND" ] && REL_SRC="$(dirname "$FOUND")"
fi

if [ ! -f "${REL_SRC}/angum.sh" ] || [ ! -d "${REL_SRC}/lib" ]; then
    echo -e "${RED}Ошибка: в архиве не найдена структура Angum (angum.sh + lib/)!${NC}" >&2
    exit 1
fi

for f_sh in "${REL_SRC}/angum.sh" "${REL_SRC}"/lib/*.sh; do
    bash -n "$f_sh"
done

mkdir -p "$ANGUM_RELEASES_DIR"
chmod 755 "$ANGUM_INSTALL_BASE" "$ANGUM_RELEASES_DIR"

TARGET_DIR="${ANGUM_RELEASES_DIR}/${ANGUM_TAG}"
rm -rf "$TARGET_DIR"
mv "$REL_SRC" "$TARGET_DIR"
chmod 755 "$TARGET_DIR" "${TARGET_DIR}/angum.sh"
[ -d "${TARGET_DIR}/py" ] && chmod 700 "${TARGET_DIR}"/py/*.py 2>/dev/null || true
[ -d "${TARGET_DIR}/py/angum" ] && chmod 755 "${TARGET_DIR}/py/angum" && chmod 644 "${TARGET_DIR}"/py/angum/*.py 2>/dev/null || true

ln -sfn "$TARGET_DIR" "${ANGUM_CURRENT_LINK}.tmp.$$"
mv -Tf "${ANGUM_CURRENT_LINK}.tmp.$$" "$ANGUM_CURRENT_LINK"
ln -sfn "${ANGUM_CURRENT_LINK}/angum.sh" "$SHORTCUT_BIN"

# Сохраняем источник репозитория для angum --self-update
printf 'ANGUM_REPO="%s"\n' "$ANGUM_REPO" > /etc/angum-repo.conf
chmod 644 /etc/angum-repo.conf

# Синхронизируем Python-хелперы, если рабочая папка /opt/angum уже создана
if [ -d /opt/angum ]; then
    [ -f "${TARGET_DIR}/py/vpn_gen.py" ] && cp -f "${TARGET_DIR}/py/vpn_gen.py" /opt/angum/vpn_gen.py && chmod 700 /opt/angum/vpn_gen.py
    [ -f "${TARGET_DIR}/py/decoy_personalize.py" ] && cp -f "${TARGET_DIR}/py/decoy_personalize.py" /opt/angum/decoy_personalize.py && chmod 700 /opt/angum/decoy_personalize.py
fi

if systemctl is-active --quiet angum-bot.service 2>/dev/null; then
    systemctl restart angum-bot.service >/dev/null 2>&1 || true
fi

# Храним только 2 последних релиза (текущий + предыдущий для angum --rollback)
CUR_REAL=$(readlink -f "$ANGUM_CURRENT_LINK" 2>/dev/null || true)
KEPT=0
while IFS= read -r d_rel; do
    [ -z "$d_rel" ] && continue
    d_real=$(readlink -f "${ANGUM_RELEASES_DIR}/${d_rel}" 2>/dev/null || true)
    [ "$d_real" = "$CUR_REAL" ] && continue
    KEPT=$((KEPT + 1))
    if [ "$KEPT" -gt 1 ]; then
        rm -rf "${ANGUM_RELEASES_DIR}/${d_rel}" 2>/dev/null || true
    fi
done < <(find "$ANGUM_RELEASES_DIR" -mindepth 1 -maxdepth 1 -type d -printf '%T@ %f\n' 2>/dev/null | sort -rn | awk '{print $2}')

rm -rf "$TMP_DIR"
trap - EXIT

if [ "${ANGUM_NO_LAUNCH:-0}" != "1" ] && [ -r /dev/tty ]; then
    exec "$SHORTCUT_BIN" </dev/tty
else
    echo -e "${GREEN}Angum ${ANGUM_TAG} установлен. Запустите командой: ${YELLOW}angum${NC}"
fi
