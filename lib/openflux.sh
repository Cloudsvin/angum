#!/bin/bash
# Angum — OpenFlux Protocol (Whitelist Reserve)

ensure_openflux_stats_nft() {
    local helper="$WORKDIR/openflux_stats_nft.sh"
    mkdir -p "$WORKDIR" && chmod 700 "$WORKDIR"
    if [ ! -x "$helper" ] || ! grep -q "angum_of_stats" "$helper" 2>/dev/null; then
        write_atomic "$helper" 700 << 'EOF'
#!/bin/bash
OF_DIR="/var/lib/angum-openflux"
OF_CLIENTS="$OF_DIR/clients"
SRV_CONF="$OF_DIR/server.conf"

[ -d "$OF_CLIENTS" ] || { nft delete table ip angum_of_stats 2>/dev/null || true; exit 0; }

rmode="skuid"
if [ -f "$SRV_CONF" ]; then
    rv=$(grep -m1 "^OPENFLUX_ROUTE_MODE=" "$SRV_CONF" 2>/dev/null | cut -d'=' -f2- | tr -d '"\r\n ')
    [ -n "$rv" ] && rmode="$rv"
fi

python3 - "$OF_CLIENTS" "$rmode" << 'PY_OF_NFT' 2>/dev/null || true
import sys, os, re, hashlib, subprocess

clients_dir, rmode = sys.argv[1], sys.argv[2]
rules_in, rules_out, counters = [], [], []

for entry in sorted(os.listdir(clients_dir)):
    if not re.match(r"^[a-zA-Z0-9_-]+$", entry):
        continue
    if not os.path.isfile(os.path.join(clients_dir, entry, "client.conf")):
        continue
    unit = f"angum-openflux@{entry}.service"
    try:
        raw = subprocess.check_output(
            ["systemctl", "show", unit, "-p", "ActiveState", "-p", "ControlGroup"],
            stderr=subprocess.DEVNULL, text=True
        )
    except Exception:
        continue
    props = dict(ln.split("=", 1) for ln in raw.splitlines() if "=" in ln)
    if props.get("ActiveState", "").strip() != "active":
        continue
    cg = props.get("ControlGroup", "").strip().lstrip("/")
    if not cg:
        continue
    lvl = len(cg.split("/"))
    hid = hashlib.md5(entry.encode("utf-8")).hexdigest()[:10]
    c_dl = f"of_{hid}_dl"
    c_ul = f"of_{hid}_ul"
    counters.append(f"    counter {c_dl} {{}}")
    counters.append(f"    counter {c_ul} {{}}")
    if rmode == "socks5":
        rules_in.append(f'        iifname "lo" tcp sport 10881 socket cgroupv2 level {lvl} "{cg}" counter name "{c_dl}"')
        rules_out.append(f'        oifname "lo" tcp dport 10881 socket cgroupv2 level {lvl} "{cg}" counter name "{c_ul}"')
    else:
        rules_in.append(f'        iifname "sb0" socket cgroupv2 level {lvl} "{cg}" counter name "{c_dl}"')
        rules_out.append(f'        meta mark 111 socket cgroupv2 level {lvl} "{cg}" counter name "{c_ul}"')

if not counters:
    subprocess.run(["nft", "delete", "table", "ip", "angum_of_stats"], stderr=subprocess.DEVNULL)
    sys.exit(0)

# Preserve existing table counters if cgroup paths did not change
existing = subprocess.run(["nft", "list", "table", "ip", "angum_of_stats"], capture_output=True, text=True)
if existing.returncode == 0:
    same = True
    for r in rules_in + rules_out:
        if r.strip() not in existing.stdout:
            same = False
            break
    if same and existing.stdout.count("counter name ") == len(rules_in) + len(rules_out):
        sys.exit(0)

script = "\n".join([
    "table ip angum_of_stats {",
    *counters,
    "    chain of_in {",
    "        type filter hook input priority -150; policy accept;",
    *rules_in,
    "    }",
    "    chain of_out {",
    "        type filter hook output priority -100; policy accept;",
    *rules_out,
    "    }",
    "}",
    ""
])
subprocess.run(["nft", "delete", "table", "ip", "angum_of_stats"], stderr=subprocess.DEVNULL)
p = subprocess.run(["nft", "-f", "-"], input=script, text=True, stderr=subprocess.DEVNULL)
if p.returncode != 0:
    subprocess.run(["nft", "delete", "table", "ip", "angum_of_stats"], stderr=subprocess.DEVNULL)
PY_OF_NFT
EOF
    fi
    "$helper" >/dev/null 2>&1 || true
}

_ensure_openflux_user() {
    if ! id -u "$OPENFLUX_USER" >/dev/null 2>&1; then
        useradd -r -s /usr/sbin/nologin -M -d "$OPENFLUX_DIR" "$OPENFLUX_USER" >/dev/null 2>&1 || return 1
    fi
    mkdir -p "$OPENFLUX_DIR" "$OPENFLUX_CLIENTS_DIR"
    chown "$OPENFLUX_USER:$OPENFLUX_USER" "$OPENFLUX_DIR" "$OPENFLUX_CLIENTS_DIR"
    chmod 700 "$OPENFLUX_DIR" "$OPENFLUX_CLIENTS_DIR"
}

_openflux_supports_exit_socks5() {
    [ -x "$OPENFLUX_BIN" ] && "$OPENFLUX_BIN" --help 2>&1 | grep -q -- "exit-socks5"
}

_openflux_transport_info() {
    local tr="${1:-${OPENFLUX_TRANSPORT:-yandex}}"
    local u="${2:-}"
    local label="" default_url="" probe_url=""

    case "$tr" in
        yandex)     label="Яндекс Документы"; default_url="https://docs.yandex.ru/" ;;
        mailru)     label="Облако Mail.ru";   default_url="https://cloud.mail.ru/" ;;
        cupsonline) label="Cups.online";      default_url="https://cups.online/" ;;
        vyandex)    label="Яндекс (Volga)";   default_url="https://yandex.ru/" ;;
        boards)     label="Яндекс Доски";     default_url="https://boards.yandex.ru/" ;;
        avito)      label="Avito Code";       default_url="https://code.avito.ru/" ;;
        telemost)   label="Яндекс Телемост";  default_url="https://telemost.yandex.ru/" ;;
        oneme)      label="MAX / OneMe";      default_url="https://max.ru/" ;;
        *)          label="Релей (${tr})";    default_url="" ;;
    esac

    if [[ "$u" =~ ^https?:// ]]; then
        probe_url="$u"
    else
        probe_url="$default_url"
    fi
    printf '%s|%s\n' "$label" "$probe_url"
}

_of_list_clients() {
    [ -d "$OPENFLUX_CLIENTS_DIR" ] || return 0
    local d c
    shopt -s nullglob
    for d in "$OPENFLUX_CLIENTS_DIR"/*; do
        [ -f "$d/client.conf" ] || continue
        c=$(basename "$d")
        [[ "$c" =~ ^[a-zA-Z0-9_-]+$ ]] && printf '%s\n' "$c"
    done
    shopt -u nullglob
}

_of_read_client_conf() {
    local c_name="$1"
    local c_conf="$OPENFLUX_CLIENTS_DIR/$c_name/client.conf"
    OF_C_TRANSPORT="${OPENFLUX_TRANSPORT:-yandex}"
    OF_C_URL=""
    OF_C_ONEME_TOKEN=""
    OF_C_ONEME_UID=""
    OF_C_COOKIES_FILE=""
    OF_C_PAUSED="0"

    [ -f "$c_conf" ] || return 1
    local line key val
    while IFS= read -r line || [ -n "$line" ]; do
        [[ -z "$line" || "$line" =~ ^[[:space:]]*# || "$line" != *=* ]] && continue
        key="${line%%=*}"; key="${key//[[:space:]]/}"
        val="${line#*=}";  val="${val%$'\r'}"; val="${val#\"}"; val="${val%\"}"
        case "$key" in
            OPENFLUX_TRANSPORT)    OF_C_TRANSPORT="$val" ;;
            OPENFLUX_URL)          OF_C_URL="$val" ;;
            OPENFLUX_ONEME_TOKEN)  OF_C_ONEME_TOKEN="$val" ;;
            OPENFLUX_ONEME_UID)    OF_C_ONEME_UID="$val" ;;
            OPENFLUX_COOKIES_FILE) OF_C_COOKIES_FILE="$val" ;;
            OPENFLUX_PAUSED)       OF_C_PAUSED="$val" ;;
        esac
    done < "$c_conf"
    return 0
}

_of_write_client_conf() {
    local c_name="$1"
    local c_dir="$OPENFLUX_CLIENTS_DIR/$c_name"
    mkdir -p "$c_dir"
    write_atomic "$c_dir/client.conf" 600 <<EOF
OPENFLUX_TRANSPORT="${OF_C_TRANSPORT:-yandex}"
OPENFLUX_URL="${OF_C_URL:-}"
OPENFLUX_ONEME_TOKEN="${OF_C_ONEME_TOKEN:-}"
OPENFLUX_ONEME_UID="${OF_C_ONEME_UID:-}"
OPENFLUX_COOKIES_FILE="${OF_C_COOKIES_FILE:-}"
OPENFLUX_PAUSED="${OF_C_PAUSED:-0}"
EOF
    chown -R "$OPENFLUX_USER:$OPENFLUX_USER" "$c_dir"
    chmod 700 "$c_dir"
}

_of_active_instances_count() {
    local cnt=0 c
    while IFS= read -r c; do
        [ -n "$c" ] && systemctl is-active --quiet "angum-openflux@${c}.service" 2>/dev/null && ((cnt++))
    done < <(_of_list_clients)
    echo "$cnt"
}

get_openflux_clients_counts() {
    local total=0 paused=0 online=0
    local c
    while IFS= read -r c; do
        [ -z "$c" ] && continue
        ((total++))
        _of_read_client_conf "$c" || continue
        [ "$OF_C_PAUSED" = "1" ] && ((paused++))
    done < <(_of_list_clients)

    if [ -f "$WORKDIR/client_traffic.json" ] && (( total > 0 )); then
        online=$(python3 - "$WORKDIR/client_traffic.json" << 'PY_EOF' 2>/dev/null || echo 0
import sys, json, time
with open(sys.argv[1], "r", encoding="utf-8") as f:
    db = json.load(f)
now_ts = int(time.time())
cnt = 0
for rec in db.get("clients", {}).values():
    if int(rec.get("of_active", 0) or 0) > 0 or (now_ts - int(rec.get("of_last_seen", 0) or 0)) <= 180:
        cnt += 1
print(cnt)
PY_EOF
        )
    fi
    echo "${total}|${online}|${paused}"
}

ensure_openflux_bin() {
    local force="${1:-0}"
    if [ -x "$OPENFLUX_BIN" ] && [ "$force" != "1" ]; then
        return 0
    fi

    local arch of_arch
    arch=$(uname -m)
    case "$arch" in
        x86_64)        of_arch="amd64" ;;
        aarch64|arm64) of_arch="arm64" ;;
        *)
            echo -e " ${RED}Ошибка: Архитектура $arch не поддерживается OpenFlux.${NC}"
            return 1
            ;;
    esac

    local remote_tag=""
    remote_tag=$(get_remote_github_tag "p1neappleXpress/OpenFlux")

    local rel_json parse_out dl_url asset_name tag_name
    rel_json=$(curl -fsSL --connect-timeout 8 --max-time 15 \
        "https://api.github.com/repos/p1neappleXpress/OpenFlux/releases/latest" 2>/dev/null || true)

    if [ -n "$rel_json" ]; then
        parse_out=$(python3 -c '
import sys, json
arch = sys.argv[1]
rel = json.loads(sys.stdin.read())
tag = rel.get("tag_name", "")
url, name = "", ""
for a in rel.get("assets", []):
    n = a.get("name", "").lower()
    u = a.get("browser_download_url", "")
    if "linux" in n and arch in n and not any(x in n for x in ("android", "desktop", ".sha256", ".sig", ".txt")):
        url, name = u, a.get("name", "")
        break
print(f"{tag}|{name}|{url}")
' "$of_arch" <<< "$rel_json" 2>/dev/null)
        IFS='|' read -r tag_name asset_name dl_url <<< "$parse_out"
        [ -n "$tag_name" ] && remote_tag="$tag_name"
    fi

    if [ -n "$dl_url" ]; then
        echo -e " ${CYAN}Загрузка релиза OpenFlux (${remote_tag:-latest} | ${of_arch})...${NC}"
        local tmp_dl tmp_bin="${OPENFLUX_BIN}.tmp.$$"
        tmp_dl=$(mktemp "$SESSION_TMP/openflux-dl.XXXXXX") || return 1
        if curl -fsSL --connect-timeout 10 --max-time 120 "$dl_url" -o "$tmp_dl"; then
            if [[ "$asset_name" == *.tar.gz || "$asset_name" == *.tgz ]]; then
                local ext_dir found_bin
                ext_dir=$(mktemp -d "$SESSION_TMP/openflux-ext.XXXXXX")
                tar -xzf "$tmp_dl" -C "$ext_dir" 2>/dev/null || true
                found_bin=$(find "$ext_dir" -type f -name "openflux*" ! -name "*.sig" | head -n 1)
                [ -n "$found_bin" ] && cp -f "$found_bin" "$tmp_bin"
                rm -rf "$ext_dir"
            elif [[ "$asset_name" == *.zip ]]; then
                python3 - "$tmp_dl" "$tmp_bin" << 'PY_OF_ZIP' 2>/dev/null || true
import zipfile, sys, shutil, os
with zipfile.ZipFile(sys.argv[1], "r") as z:
    for name in z.namelist():
        base = os.path.basename(name).lower()
        if base.startswith("openflux") and not name.endswith("/") and not base.endswith((".sig", ".txt", ".sha256")):
            with z.open(name) as src, open(sys.argv[2], "wb") as dst:
                shutil.copyfileobj(src, dst)
            break
PY_OF_ZIP
            else
                cp -f "$tmp_dl" "$tmp_bin"
            fi
            rm -f "$tmp_dl"
            if [ -s "$tmp_bin" ]; then
                chmod 755 "$tmp_bin"
                if "$tmp_bin" --help 2>&1 | grep -qi "role"; then
                    mv -f "$tmp_bin" "$OPENFLUX_BIN"
                    set_resource_version "OPENFLUX_VER" "${remote_tag:-release}"
                    echo -e " ${GREEN}OpenFlux (${remote_tag:-OK}) успешно установлен!${NC}"
                    return 0
                fi
                rm -f "$tmp_bin"
            fi
        else
            rm -f "$tmp_dl"
        fi
    fi

    echo -e " ${CYAN}Сборка OpenFlux из исходников GitHub (p1neappleXpress/OpenFlux)...${NC}"
    apt_safe install -y golang-go git ca-certificates >> "$LOG_FILE" 2>&1 || {
        echo -e " ${RED}Ошибка установки golang-go / git!${NC}"
        return 1
    }

    local avail_mb=0 temp_swap="/tmp/angum_build.swap" created_swap=0
    avail_mb=$(awk '/^(MemAvailable|SwapFree):/ {sum += $2} END {print int(sum / 1024)}' /proc/meminfo 2>/dev/null || echo 2048)
    if (( avail_mb < 1800 )); then
        echo -e " ${YELLOW}Доступно ОЗУ: ${avail_mb} МБ. Создание временного swap (1.5 ГБ) для сборки Go...${NC}"
        if dd if=/dev/zero of="$temp_swap" bs=1M count=1536 status=none 2>/dev/null && \
           chmod 600 "$temp_swap" && mkswap "$temp_swap" >/dev/null 2>&1 && swapon "$temp_swap" 2>/dev/null; then
            created_swap=1
        else
            rm -f "$temp_swap" 2>/dev/null || true
        fi
    fi

    local tmp_dir
    tmp_dir=$(mktemp -d "$SESSION_TMP/openflux-build.XXXXXX") || {
        [ "$created_swap" -eq 1 ] && { swapoff "$temp_swap" 2>/dev/null || true; rm -f "$temp_swap"; }
        return 1
    }

    echo -e " ${CYAN}[1/2]${NC} Клонирование репозитория OpenFlux..."
    if ! git clone --depth 1 "https://github.com/p1neappleXpress/OpenFlux.git" "$tmp_dir/src" >> "$LOG_FILE" 2>&1; then
        rm -rf "$tmp_dir"
        [ "$created_swap" -eq 1 ] && { swapoff "$temp_swap" 2>/dev/null || true; rm -f "$temp_swap"; }
        echo -e " ${RED}Ошибка клонирования p1neappleXpress/OpenFlux! Проверьте $LOG_FILE${NC}"
        return 1
    fi

    local built_ver
    built_ver="${remote_tag:-$(git -C "$tmp_dir/src" rev-parse --short=7 HEAD 2>/dev/null || echo "source-built")}"

    echo -e " ${CYAN}[2/2]${NC} Компиляция бинарника OpenFlux (1–2 мин)..."
    export GOPATH="$tmp_dir/go"
    export GOCACHE="$tmp_dir/gocache"
    export GOTOOLCHAIN=auto

    if ( cd "$tmp_dir/src" && go mod tidy >> "$LOG_FILE" 2>&1 && go build -o "${OPENFLUX_BIN}.tmp.$$" . >> "$LOG_FILE" 2>&1 ); then
        chmod 755 "${OPENFLUX_BIN}.tmp.$$"
        mv -f "${OPENFLUX_BIN}.tmp.$$" "$OPENFLUX_BIN"
        rm -rf "$tmp_dir"
        [ "$created_swap" -eq 1 ] && { swapoff "$temp_swap" 2>/dev/null || true; rm -f "$temp_swap"; }
        set_resource_version "OPENFLUX_VER" "$built_ver"
        echo -e " ${GREEN}OpenFlux (${built_ver}) успешно собран!${NC}"
        return 0
    fi

    rm -rf "$tmp_dir"
    [ "$created_swap" -eq 1 ] && { swapoff "$temp_swap" 2>/dev/null || true; rm -f "$temp_swap"; }
    echo -e " ${RED}Ошибка компиляции OpenFlux! Проверьте $LOG_FILE${NC}"
    return 1
}

rebuild_openflux_template() {
    load_settings 2>/dev/null || true
    _ensure_openflux_user || return 1

    if _openflux_supports_exit_socks5; then
        OPENFLUX_ROUTE_MODE="socks5"
    else
        OPENFLUX_ROUTE_MODE="skuid"
    fi
    save_settings

    write_atomic "$OPENFLUX_CONF" 600 <<EOF
OPENFLUX_DEFAULT_TRANSPORT="${OPENFLUX_TRANSPORT:-yandex}"
OPENFLUX_ROUTE_MODE="${OPENFLUX_ROUTE_MODE}"
EOF
    chown "$OPENFLUX_USER:$OPENFLUX_USER" "$OPENFLUX_CONF"

    write_atomic "$OPENFLUX_RUNNER" 750 << 'EOF'
#!/bin/bash
set -u
CLIENT="${1:-}"
[[ "$CLIENT" =~ ^[a-zA-Z0-9_-]+$ ]] || exit 1

OPENFLUX_DIR="/var/lib/angum-openflux"
C_DIR="$OPENFLUX_DIR/clients/$CLIENT"
C_CONF="$C_DIR/client.conf"
C_KEY="$C_DIR/encryption.key"
SRV_CONF="$OPENFLUX_DIR/server.conf"
BIN="/usr/local/bin/openflux"

[ -x "$BIN" ] && [ -f "$C_CONF" ] && [ -s "$C_KEY" ] || exit 1

TR="yandex"; URL=""; TOK=""; UID_V=""; CK=""; RMODE="skuid"
while IFS= read -r line || [ -n "$line" ]; do
    [[ -z "$line" || "$line" =~ ^[[:space:]]*# || "$line" != *=* ]] && continue
    k="${line%%=*}"; k="${k//[[:space:]]/}"
    v="${line#*=}";  v="${v%$'\r'}"; v="${v#\"}"; v="${v%\"}"
    case "$k" in
        OPENFLUX_TRANSPORT)    TR="$v" ;;
        OPENFLUX_URL)          URL="$v" ;;
        OPENFLUX_ONEME_TOKEN)  TOK="$v" ;;
        OPENFLUX_ONEME_UID)    UID_V="$v" ;;
        OPENFLUX_COOKIES_FILE) CK="$v" ;;
    esac
done < "$C_CONF"

if [ -f "$SRV_CONF" ]; then
    rm_v=$(grep -m1 "^OPENFLUX_ROUTE_MODE=" "$SRV_CONF" 2>/dev/null | cut -d'=' -f2- | tr -d '"\r\n ')
    [ -n "$rm_v" ] && RMODE="$rm_v"
fi

ARGS=(
    "--role=exit"
    "--mode=l4"
    "--transport=${TR}"
    "--encryption-key-file=${C_KEY}"
    "--negotiate"
    "--share"
)
if [ "$TR" = "oneme" ]; then
    [ -n "$TOK" ]   && ARGS+=("--oneme-token=${TOK}")
    [ -n "$UID_V" ] && ARGS+=("--oneme-uid=${UID_V}")
else
    [ -n "$URL" ]   && ARGS+=("--url=${URL}")
fi
if [ "$TR" = "vyandex" ] && [ -n "$CK" ] && [ -f "$CK" ]; then
    ARGS+=("--yandex-cookies-file=${CK}")
fi
if [ "$RMODE" = "socks5" ]; then
    ARGS+=("--exit-socks5=127.0.0.1:10881")
fi

exec "$BIN" "${ARGS[@]}"
EOF
    chown "root:$OPENFLUX_USER" "$OPENFLUX_RUNNER"

    cat << EOF > "$OPENFLUX_SVC_TPL"
[Unit]
Description=OpenFlux Exit Node for client %i (Sing-box Routed)
After=network-online.target angum-singbox.service
Wants=network-online.target angum-singbox.service

[Service]
Type=simple
User=$OPENFLUX_USER
Group=$OPENFLUX_USER
WorkingDirectory=$OPENFLUX_CLIENTS_DIR/%i
ExecStart=$OPENFLUX_RUNNER %i
ExecStartPost=+-/bin/bash -c '[ -x /opt/angum/openflux_stats_nft.sh ] && /opt/angum/openflux_stats_nft.sh >/dev/null 2>&1 || true'
ExecStopPost=+-/bin/bash -c '[ -x /opt/angum/traffic_flush.sh ] && /opt/angum/traffic_flush.sh >/dev/null 2>&1 || true'
IPAccounting=yes
Restart=always
RestartSec=5
LimitNOFILE=65535
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload 2>/dev/null || true
}

_of_refresh_client_link() {
    local c_name="$1"
    local c_dir="$OPENFLUX_CLIENTS_DIR/$c_name"
    local c_key="$c_dir/encryption.key"
    local c_link="$c_dir/share.link"
    [ -x "$OPENFLUX_BIN" ] && [ -s "$c_key" ] || return 1
    _of_read_client_conf "$c_name" || return 1

    local link=""
    if [ "$OF_C_TRANSPORT" != "cupsonline" ] || [ -n "$OF_C_URL" ]; then
        if "$OPENFLUX_BIN" --help 2>&1 | grep -q -- "make-link"; then
            local args=("--role=exit" "--mode=l4" "--transport=${OF_C_TRANSPORT}" "--encryption-key-file=${c_key}" "--negotiate")
            if [ "$OF_C_TRANSPORT" = "oneme" ]; then
                [ -n "$OF_C_ONEME_TOKEN" ] && args+=("--oneme-token=${OF_C_ONEME_TOKEN}")
                [ -n "$OF_C_ONEME_UID" ]   && args+=("--oneme-uid=${OF_C_ONEME_UID}")
            else
                [ -n "$OF_C_URL" ] && args+=("--url=${OF_C_URL}")
            fi
            [ "$OF_C_TRANSPORT" = "vyandex" ] && [ -n "$OF_C_COOKIES_FILE" ] && [ -f "$OF_C_COOKIES_FILE" ] && \
                args+=("--yandex-cookies-file=${OF_C_COOKIES_FILE}")
            link=$("$OPENFLUX_BIN" "${args[@]}" --make-link 2>/dev/null | grep -oE 'openflux://[^[:space:]]+' | head -n 1 || true)
        fi
    fi

    if [ -z "$link" ] && systemctl is-active --quiet "angum-openflux@${c_name}.service" 2>/dev/null; then
        local inv_id
        inv_id=$(systemctl show -p InvocationID --value "angum-openflux@${c_name}.service" 2>/dev/null || true)
        if [ -n "$inv_id" ]; then
            link=$(journalctl -u "angum-openflux@${c_name}.service" "_SYSTEMD_INVOCATION_ID=${inv_id}" -n 100 --no-pager 2>/dev/null | grep -oE 'openflux://[^[:space:]]+' | tail -n 1 || true)
        else
            link=$(journalctl -u "angum-openflux@${c_name}.service" -n 100 --no-pager 2>/dev/null | grep -oE 'openflux://[^[:space:]]+' | tail -n 1 || true)
        fi
    fi

    if [ -n "$link" ]; then
        printf '%s\n' "$link" | write_atomic "$c_link" 600
        chown "$OPENFLUX_USER:$OPENFLUX_USER" "$c_link" 2>/dev/null || true
        return 0
    fi
    return 1
}

check_openflux_relay_status() {
    local force="${1:-0}"
    load_settings 2>/dev/null || true

    local cache_file="/run/angum-openflux-relay.cache"
    local active_cnt
    active_cnt=$(_of_active_instances_count)

    # Определяем целевой транспорт и URL для проверки (приоритет: первый активный клиент, иначе транспорт по умолчанию)
    local probe_tr="${OPENFLUX_TRANSPORT:-yandex}"
    local probe_url_raw=""
    local probe_client=""
    local c
    while IFS= read -r c; do
        [ -z "$c" ] && continue
        _of_read_client_conf "$c" || continue
        if [ "$OF_C_PAUSED" != "1" ]; then
            probe_tr="$OF_C_TRANSPORT"
            probe_url_raw="$OF_C_URL"
            probe_client="$c"
            systemctl is-active --quiet "angum-openflux@${c}.service" 2>/dev/null && break
        fi
    done < <(_of_list_clients)

    local sig="${probe_tr}|${probe_url_raw}|${active_cnt}|${OPENFLUX_ENABLED:-off}"
    local now_ts
    now_ts=$(date +%s)

    if [ "$force" != "1" ] && [ -f "$cache_file" ]; then
        local c_ts c_sig c_res
        IFS='#' read -r c_ts c_sig c_res < "$cache_file" 2>/dev/null || true
        if [[ "$c_ts" =~ ^[0-9]+$ ]] && [ "$c_sig" = "$sig" ] && [ -n "$c_res" ] && (( now_ts - c_ts < 15 )); then
            echo "$c_res"
            return 0
        fi
    fi

    local tr_label probe_url
    IFS='|' read -r tr_label probe_url <<< "$(_openflux_transport_info "$probe_tr" "$probe_url_raw")"

    local wan_if http_code="000" rtt_ms="0"
    wan_if=$(get_wan_interface)

    if [ -n "$probe_url" ]; then
        local curl_out c_time=""
        curl_out=$(LC_ALL=C curl -s --interface "$wan_if" --ipv4 \
            -A "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36" \
            -o /dev/null -w "%{http_code} %{time_connect}" \
            --connect-timeout 3 --max-time 5 "$probe_url" 2>/dev/null || echo "000 0")
        read -r http_code c_time <<< "$curl_out"
        http_code="${http_code:-000}"
        rtt_ms=$(LC_ALL=C awk -v t="${c_time:-0}" 'BEGIN { v = int(t * 1000 + 0.5); print (v < 1 && t > 0) ? 1 : v }')
    fi

    # Проверяем живые внешние сокеты всех процессов OpenFlux и ошибки текущей сессии
    local socks_cnt=0 log_err=0
    if (( active_cnt > 0 )); then
        local of_pids=() p_id inv_id j_tail
        while IFS= read -r c; do
            [ -z "$c" ] && continue
            systemctl is-active --quiet "angum-openflux@${c}.service" 2>/dev/null || continue
            p_id=$(systemctl show -p MainPID --value "angum-openflux@${c}.service" 2>/dev/null || echo 0)
            [[ "$p_id" =~ ^[0-9]+$ ]] && (( p_id > 0 )) && of_pids+=("$p_id")
            if [ "$c" = "$probe_client" ] || [ -z "$probe_client" ]; then
                inv_id=$(systemctl show -p InvocationID --value "angum-openflux@${c}.service" 2>/dev/null || true)
                if [ -n "$inv_id" ]; then
                    j_tail=$(journalctl -u "angum-openflux@${c}.service" "_SYSTEMD_INVOCATION_ID=${inv_id}" -n 15 --no-pager 2>/dev/null || true)
                else
                    j_tail=$(journalctl -u "angum-openflux@${c}.service" -n 15 --no-pager 2>/dev/null || true)
                fi
                if echo "$j_tail" | tail -n 5 | grep -qiE "(fatal|error|failed|captcha|403|404|unauthorized|refused|timeout|invalid)"; then
                    log_err=1
                fi
            fi
        done < <(_of_list_clients)

        if [ ${#of_pids[@]} -gt 0 ]; then
            local pid_rx
            pid_rx=$(IFS='|'; echo "${of_pids[*]}")
            socks_cnt=$(ss -Htnup 2>/dev/null | awk -v rx="pid=(${pid_rx})([^0-9]|$)" '
                $0 ~ rx && $6 !~ /^(127\.0\.0\.1:|0\.0\.0\.0:|\[::1\]:|\*:)/ { c++ }
                END { print c + 0 }
            ')
        fi
    fi

    local state="FAIL" msg=""
    if [ -z "$probe_url" ]; then
        state="WARN"
        msg="${tr_label}: нет URL для проверки"
    elif [[ "$http_code" =~ ^(200|204|301|302|303|307|308|401|405)$ ]]; then
        if [ "${OPENFLUX_ENABLED:-off}" != "on" ] || (( active_cnt == 0 )); then
            state="IDLE"
            msg="${tr_label} доступен с VPS (HTTP ${http_code}, ${rtt_ms} мс) — каналы не запущены"
        elif [ "$log_err" -eq 1 ] && [ "$socks_cnt" -eq 0 ]; then
            state="WARN"
            msg="${tr_label} доступен (${rtt_ms} мс), но в логах ошибки сессии"
        else
            state="OK"
            if [ "$socks_cnt" -gt 0 ]; then
                msg="НА СВЯЗИ — ${tr_label} (HTTP ${http_code}, ${rtt_ms} мс | сокетов: ${socks_cnt})"
            else
                msg="НА СВЯЗИ — ${tr_label} (HTTP ${http_code}, ${rtt_ms} мс)"
            fi
        fi
    elif [[ "$http_code" =~ ^(403|429)$ ]]; then
        state="WARN"
        msg="${tr_label}: HTTP ${http_code} (${rtt_ms} мс) — возможна капча или блок IP VPS"
    elif [ "$http_code" = "404" ]; then
        state="WARN"
        msg="${tr_label}: HTTP 404 (${rtt_ms} мс) — проверьте URL документа/комнаты"
    elif [[ "$http_code" =~ ^5[0-9]{2}$ ]]; then
        state="WARN"
        msg="${tr_label}: ошибка релея HTTP ${http_code} (${rtt_ms} мс)"
    else
        state="FAIL"
        msg="НЕТ СВЯЗИ — ${tr_label} не отвечает с VPS (таймаут)"
    fi

    local res="${state}|${msg}"
    _write_cache_atomic "$cache_file" "${now_ts}#${sig}#${res}" || true
    echo "$res"
}

_prompt_openflux_client_transport() {
    local c_name="$1"
    OF_PROMPT_TR="" OF_PROMPT_URL="" OF_PROMPT_TOK="" OF_PROMPT_UID="" OF_PROMPT_CK=""

    echo -e " ${YELLOW}1.${NC} Yandex Docs (yandex)     ${YELLOW}5.${NC} Yandex Board (boards)"
    echo -e " ${YELLOW}2.${NC} Mail.ru Docs (mailru)    ${YELLOW}6.${NC} Avito Code (avito)"
    echo -e " ${YELLOW}3.${NC} Cups.online (cupsonline) ${YELLOW}7.${NC} Telemost (telemost)"
    echo -e " ${YELLOW}4.${NC} Yandex Volga (vyandex)   ${YELLOW}8.${NC} MAX / OneMe (oneme)"
    local t_opt
    read -r -p " Транспорт OpenFlux для '${c_name}' (1-8, Enter — ${OPENFLUX_TRANSPORT:-yandex}, 0 — пропустить): " t_opt
    [ "$t_opt" = "0" ] && return 1

    case "${t_opt:-}" in
        "") OF_PROMPT_TR="${OPENFLUX_TRANSPORT:-yandex}" ;;
        1)  OF_PROMPT_TR="yandex" ;;
        2)  OF_PROMPT_TR="mailru" ;;
        3)  OF_PROMPT_TR="cupsonline" ;;
        4)  OF_PROMPT_TR="vyandex" ;;
        5)  OF_PROMPT_TR="boards" ;;
        6)  OF_PROMPT_TR="avito" ;;
        7)  OF_PROMPT_TR="telemost" ;;
        8)  OF_PROMPT_TR="oneme" ;;
        *)  echo -e " ${RED}Неверный выбор!${NC}"; return 1 ;;
    esac

    if [ "$OF_PROMPT_TR" = "oneme" ]; then
        read -r -p " MAX auth token (--oneme-token): " OF_PROMPT_TOK
        read -r -p " MAX user ID (--oneme-uid): " OF_PROMPT_UID
        OF_PROMPT_TOK=$(echo "$OF_PROMPT_TOK" | tr -d ' \t\r\n')
        OF_PROMPT_UID=$(echo "$OF_PROMPT_UID" | tr -d ' \t\r\n')
        if [ -z "$OF_PROMPT_TOK" ] || [ -z "$OF_PROMPT_UID" ]; then
            echo -e " ${RED}Ошибка: token и uid не могут быть пустыми!${NC}"
            return 1
        fi
    elif [ "$OF_PROMPT_TR" = "cupsonline" ]; then
        echo -e " ${CYAN}Для Cups.online можно оставить URL пустым — exit-узел создаст комнаты сам.${NC}"
        read -r -p " URL комнат Cups.online (Enter — автосоздание): " OF_PROMPT_URL
        OF_PROMPT_URL=$(echo "$OF_PROMPT_URL" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
    else
        read -r -p " URL документа/комнаты для '${c_name}': " OF_PROMPT_URL
        OF_PROMPT_URL=$(echo "$OF_PROMPT_URL" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
        if [ -z "$OF_PROMPT_URL" ]; then
            echo -e " ${RED}Ошибка: URL не может быть пустым!${NC}"
            return 1
        fi
        if [ "$OF_PROMPT_TR" = "vyandex" ]; then
            read -r -p " Путь к Netscape cookies.txt (Enter — пропустить): " OF_PROMPT_CK
            OF_PROMPT_CK=$(echo "$OF_PROMPT_CK" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
            [ -n "$OF_PROMPT_CK" ] && [ ! -f "$OF_PROMPT_CK" ] && OF_PROMPT_CK=""
        fi
    fi
    return 0
}

_provision_openflux_for_client() {
    local CLIENT_NAME="$1"
    local mode="${2:-interactive}" # interactive | auto_only
    [ -f "$OPENFLUX_CONF" ] || return 1
    load_settings 2>/dev/null || true

    local c_dir="$OPENFLUX_CLIENTS_DIR/$CLIENT_NAME"
    if [ -f "$c_dir/client.conf" ]; then
        return 0
    fi

    local use_tr="${OPENFLUX_TRANSPORT:-yandex}"
    local use_url="" use_tok="" use_uid="" use_ck=""

    if [ "$mode" = "auto_only" ]; then
        [ "$use_tr" != "cupsonline" ] && return 0
    elif [ "$use_tr" = "cupsonline" ]; then
        local of_ans
        echo -e "\n ${CYAN}OpenFlux (транспорт по умолчанию: Cups.online — автокомната):${NC}"
        read -r -p " Создать канал OpenFlux для '${CLIENT_NAME}' автоматически? (Y/n, C — другой транспорт): " of_ans
        case "${of_ans:-y}" in
            n|N) return 0 ;;
            c|C)
                _prompt_openflux_client_transport "$CLIENT_NAME" || return 0
                use_tr="$OF_PROMPT_TR"; use_url="$OF_PROMPT_URL"
                use_tok="$OF_PROMPT_TOK"; use_uid="$OF_PROMPT_UID"; use_ck="$OF_PROMPT_CK"
                ;;
        esac
    else
        local of_ans
        echo -e "\n ${CYAN}OpenFlux (резервный канал под белые списки):${NC}"
        echo -e " Каждому клиенту на ${YELLOW}${use_tr}${NC} нужен отдельный URL документа/комнаты."
        read -r -p " Подключить OpenFlux для '${CLIENT_NAME}' сейчас? (y/N): " of_ans
        [[ ! "$of_ans" =~ ^[yY]$ ]] && return 0
        _prompt_openflux_client_transport "$CLIENT_NAME" || return 0
        use_tr="$OF_PROMPT_TR"; use_url="$OF_PROMPT_URL"
        use_tok="$OF_PROMPT_TOK"; use_uid="$OF_PROMPT_UID"; use_ck="$OF_PROMPT_CK"
    fi

    _ensure_openflux_user || return 1
    mkdir -p "$c_dir"
    head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' | write_atomic "$c_dir/encryption.key" 600
    if [ -n "$use_ck" ] && [ -f "$use_ck" ]; then
        cp -f "$use_ck" "$c_dir/yandex-cookies.txt"
        chmod 600 "$c_dir/yandex-cookies.txt"
        use_ck="$c_dir/yandex-cookies.txt"
    fi

    OF_C_TRANSPORT="$use_tr"
    OF_C_URL="$use_url"
    OF_C_ONEME_TOKEN="$use_tok"
    OF_C_ONEME_UID="$use_uid"
    OF_C_COOKIES_FILE="$use_ck"
    OF_C_PAUSED="0"
    _of_write_client_conf "$CLIENT_NAME"

    rebuild_openflux_template
    reload_active_singbox >/dev/null 2>&1 || true

    if [ "${OPENFLUX_ENABLED:-on}" = "on" ]; then
        systemctl enable --now "angum-openflux@${CLIENT_NAME}.service" >/dev/null 2>&1 || true
        sleep 2
        _of_refresh_client_link "$CLIENT_NAME" >/dev/null 2>&1 || true
    fi
    invalidate_exit_ip_cache
    return 0
}

toggle_openflux_service() {
    load_settings 2>/dev/null || true
    if [ ! -f "$OPENFLUX_CONF" ] && [ ! -f "$OPENFLUX_SVC_TPL" ]; then
        echo -e " ${RED}OpenFlux не установлен!${NC}"
        sleep 2
        return 1
    fi

    local c
    if [ "${OPENFLUX_ENABLED:-off}" = "on" ]; then
        local confirm
        echo -e "\n ${YELLOW}Внимание: ВСЕ каналы OpenFlux будут остановлены и сняты с автозапуска${NC}"
        echo -e " ${YELLOW}(правила маршрутизации Sing-box для OpenFlux также будут очищены).${NC}"
        read -r -p " Остановить протокол OpenFlux? (y/N): " confirm
        if [[ ! "$confirm" =~ ^[yY]$ ]]; then
            echo -e " ${CYAN}Отменено.${NC}"
            sleep 1
            return 0
        fi

        echo -e " ${YELLOW}Остановка всех экземпляров angum-openflux@*...${NC}"
        [ -x "$WORKDIR/traffic_flush.sh" ] && "$WORKDIR/traffic_flush.sh" >/dev/null 2>&1 || true
        while IFS= read -r c; do
            [ -n "$c" ] && systemctl disable --now "angum-openflux@${c}.service" >/dev/null 2>&1 || true
        done < <(_of_list_clients)

        OPENFLUX_ENABLED="off"
        save_settings

        if [ "${OPENFLUX_ROUTE_MODE:-skuid}" = "skuid" ] && systemctl is-active --quiet angum-singbox.service 2>/dev/null; then
            echo -e " ${CYAN}Очистка правил маршрутизации OpenFlux в Sing-box...${NC}"
            reload_active_singbox >/dev/null 2>&1 || true
            [ -x "$SINGBOX_UP" ] && "$SINGBOX_UP" >/dev/null 2>&1 || true
        fi

        invalidate_exit_ip_cache
        echo -e " ${YELLOW}Протокол OpenFlux остановлен и отключён от автозапуска.${NC}"
        read -r -p " Нажмите Enter, чтобы продолжить..."
        return 0
    else
        local start_ans
        echo -e "\n ${YELLOW}Протокол OpenFlux сейчас остановлен.${NC}"
        read -r -p " Запустить протокол OpenFlux и все активные (не на паузе) каналы? (y/n, Enter - y): " start_ans
        if [[ -n "$start_ans" && ! "$start_ans" =~ ^[yY]$ ]]; then
            return 0
        fi

        echo -e " ${CYAN}Запуск протокола OpenFlux...${NC}"
        _ensure_openflux_user || return 1
        ensure_openflux_bin "0" || return 1
        OPENFLUX_ENABLED="on"
        save_settings
        rebuild_openflux_template || return 1

        if [ "${OPENFLUX_ROUTE_MODE:-skuid}" = "skuid" ] && [ -f "$SINGBOX_SVC" ]; then
            setup_singbox_service >/dev/null 2>&1 || true
        fi

        local started=0
        while IFS= read -r c; do
            [ -z "$c" ] && continue
            _of_read_client_conf "$c" || continue
            if [ "$OF_C_PAUSED" != "1" ]; then
                rm -f "$OPENFLUX_CLIENTS_DIR/$c/share.link" 2>/dev/null || true
                systemctl enable --now "angum-openflux@${c}.service" >/dev/null 2>&1 || true
                ((started++))
            fi
        done < <(_of_list_clients)

        (( started > 0 )) && sleep 2
        while IFS= read -r c; do
            [ -n "$c" ] && systemctl is-active --quiet "angum-openflux@${c}.service" 2>/dev/null && \
                _of_refresh_client_link "$c" >/dev/null 2>&1 || true
        done < <(_of_list_clients)

        invalidate_exit_ip_cache
        local r_st r_msg
        IFS='|' read -r r_st r_msg <<< "$(check_openflux_relay_status "1")"
        echo -e " ${GREEN}Протокол OpenFlux запущен (активных каналов: $(_of_active_instances_count))!${NC}"
        case "$r_st" in
            OK)   echo -e " Связь с релеем: ${GREEN}${r_msg}${NC}" ;;
            IDLE) echo -e " Связь с релеем: ${CYAN}${r_msg}${NC}" ;;
            WARN) echo -e " Связь с релеем: ${YELLOW}${r_msg}${NC}" ;;
            *)    echo -e " Связь с релеем: ${RED}${r_msg}${NC}" ;;
        esac
        read -r -p " Нажмите Enter, чтобы продолжить..."
        return 0
    fi
}

install_openflux_server() {
    load_settings 2>/dev/null || true
    echo "=== Установка OpenFlux: $(date) ===" >> "$LOG_FILE"

    if [ -f "$OPENFLUX_CONF" ]; then
        echo -e " ${YELLOW}OpenFlux уже установлен. Открываем меню настроек...${NC}"
        sleep 1
        openflux_server_menu
        return $?
    fi

    echo -e "\n${CYAN}=========================================================${NC}"
    echo -e " Установка протокола OpenFlux (резерв под белые списки)"
    echo -e "${CYAN}=========================================================${NC}"
    echo -e " Архитектура:  ${GREEN}Поклиентские каналы (angum-openflux@client) + IPAccounting${NC}"
    echo -e " Режим выхода: ${GREEN}L4 (gVisor) -> маршрутизация через Sing-box${NC}"
    echo -e " Шифрование:   ${GREEN}AES-256-GCM (индивидуальный 32-байтный ключ на клиента)${NC}"
    echo -e "${CYAN}=========================================================${NC}"
    echo -e " Выберите транспорт по умолчанию для новых клиентов:"
    echo -e " ${YELLOW}1.${NC} Yandex Docs     (yandex)     — документ Яндекс с доступом по ссылке"
    echo -e " ${YELLOW}2.${NC} Mail.ru Docs    (mailru)     — документ Облака Mail.ru"
    echo -e " ${YELLOW}3.${NC} Cups.online     (cupsonline) — комнаты интервью (автосоздание)"
    echo -e " ${YELLOW}4.${NC} Yandex Volga    (vyandex)    — HTTP relay + WS"
    echo -e " ${YELLOW}5.${NC} Yandex Board    (boards)     — доски Яндекс"
    echo -e " ${YELLOW}6.${NC} Avito Code      (avito)      — комнаты code.avito.ru"
    echo -e " ${YELLOW}7.${NC} Yandex Telemost (telemost)   — конференция Телемост"
    echo -e " ${YELLOW}8.${NC} MAX / OneMe     (oneme)      — WebRTC (токен и UID)"
    echo -e " ${YELLOW}0.${NC} Отмена"
    echo -e "${CYAN}=========================================================${NC}"

    local t_opt
    read -r -p " Выберите транспорт по умолчанию (0-8, Enter - 1): " t_opt
    case "${t_opt:-1}" in
        1) OPENFLUX_TRANSPORT="yandex" ;;
        2) OPENFLUX_TRANSPORT="mailru" ;;
        3) OPENFLUX_TRANSPORT="cupsonline" ;;
        4) OPENFLUX_TRANSPORT="vyandex" ;;
        5) OPENFLUX_TRANSPORT="boards" ;;
        6) OPENFLUX_TRANSPORT="avito" ;;
        7) OPENFLUX_TRANSPORT="telemost" ;;
        8) OPENFLUX_TRANSPORT="oneme" ;;
        0) return 0 ;;
        *) echo -e " ${RED}Неверный выбор!${NC}"; sleep 1; return 1 ;;
    esac

    echo -e "\n ${CYAN}[1/4]${NC} Подготовка бинарника OpenFlux..."
    ensure_openflux_bin "0" || { read -r -p " Нажмите Enter..."; return 1; }

    echo -e " ${CYAN}[2/4]${NC} Настройка пользователя, шаблона systemd и учёта трафика..."
    OPENFLUX_ENABLED="on"
    save_settings
    rebuild_openflux_template || { read -r -p " Нажмите Enter..."; return 1; }
    setup_traffic_accounting "1"

    echo -e " ${CYAN}[3/4]${NC} Подключение маршрутизации через Sing-box (${OPENFLUX_ROUTE_MODE})..."
    prompt_default_tunnels_on_install

    echo -e " ${CYAN}[4/4]${NC} Проверка доступности релея с VPS..."
    local r_st r_msg
    IFS='|' read -r r_st r_msg <<< "$(check_openflux_relay_status "1")"
    case "$r_st" in
        OK|IDLE) echo -e " ${GREEN}${r_msg}${NC}" ;;
        WARN)    echo -e " ${YELLOW}${r_msg}${NC}" ;;
        *)       echo -e " ${RED}${r_msg}${NC}" ;;
    esac

    echo -e "\n ${GREEN}Протокол OpenFlux успешно установлен!${NC}"
    echo -e " Управление клиентами, QR-кодами и трафиком доступно в общем меню «Клиенты»."

    local add_now
    read -r -p " Подключить или создать первого клиента OpenFlux сейчас? (Y/n): " add_now
    if [[ -z "$add_now" || "$add_now" =~ ^[yY]$ ]]; then
        mapfile -t EX_CLIENTS < <(get_all_unified_clients)
        if [ ${#EX_CLIENTS[@]} -gt 0 ]; then
            echo " 1. Подключить OpenFlux существующему клиенту (из списка)"
            echo " 2. Создать нового клиента"
            local c_act
            read -r -p " Выбор (1-2, Enter - 1): " c_act
            if [ "${c_act:-1}" = "1" ]; then
                list_clients
            else
                create_client
            fi
        else
            create_client
        fi
    fi
}

_core_uninstall_openflux() {
    load_settings 2>/dev/null || true
    local c
    while IFS= read -r c; do
        [ -n "$c" ] && systemctl disable --now "angum-openflux@${c}.service" >/dev/null 2>&1 || true
    done < <(_of_list_clients)
    rm -f "$OPENFLUX_SVC_TPL" "$OPENFLUX_BIN" /run/angum-openflux-relay.cache
    rm -rf "$OPENFLUX_DIR"
    userdel "$OPENFLUX_USER" >/dev/null 2>&1 || true
    nft delete table ip angum_of_stats 2>/dev/null || true

    _modify_client_traffic_db "clear_openflux"
    [ -x "$WORKDIR/traffic_flush.sh" ] && "$WORKDIR/traffic_flush.sh" >/dev/null 2>&1 || true

    OPENFLUX_ENABLED="off"
    OPENFLUX_TRANSPORT="yandex"
    OPENFLUX_URL=""
    OPENFLUX_ONEME_TOKEN=""
    OPENFLUX_ONEME_UID=""
    OPENFLUX_COOKIES_FILE=""
    OPENFLUX_ROUTE_MODE="skuid"
    save_settings

    systemctl daemon-reload >/dev/null 2>&1 || true
    if [ -f "$SINGBOX_SVC" ] && systemctl is-active --quiet angum-singbox.service 2>/dev/null; then
        setup_singbox_service >/dev/null 2>&1 || true
    fi
    rebuild_client_subscriptions >/dev/null 2>&1 || true
    invalidate_exit_ip_cache
    return 0
}

uninstall_openflux_server() {
    if [ ! -f "$OPENFLUX_CONF" ] && [ ! -f "$OPENFLUX_SVC_TPL" ]; then
        echo -e " ${RED}OpenFlux не установлен!${NC}"
        sleep 2
        return 1
    fi

    if [ ! -f "$WG_CONF" ] && [ ! -f "$NAIVE_CADDYFILE" ]; then
        echo -e " ${YELLOW}Внимание: другие протоколы не установлены. Удаление OpenFlux приведет к полному удалению сервера.${NC}"
        uninstall
        return $?
    fi

    local confirm
    echo -e " Удалить протокол OpenFlux и все его клиентские каналы?"
    read -r -p "  (AWG 3.1, NaiveProxy и настройки Sing-box останутся нетронутыми) (y/N): " confirm
    [[ ! "$confirm" =~ ^[yY]$ ]] && return 0

    echo -e " ${YELLOW}Остановка и удаление OpenFlux...${NC}"
    _core_uninstall_openflux
    echo -e " ${GREEN}Протокол OpenFlux полностью удален.${NC}"
    sleep 1
}

openflux_server_menu() {
    if [ ! -f "$OPENFLUX_CONF" ] && [ ! -f "$OPENFLUX_SVC_TPL" ]; then
        install_openflux_server
        return $?
    fi

    local force_relay_probe=0
    while true; do
        load_settings 2>/dev/null || true
        clear

        local of_total of_online of_paused of_running
        IFS='|' read -r of_total of_online of_paused <<< "$(get_openflux_clients_counts)"
        of_running=$(_of_active_instances_count)

        local of_st="${RED}ОСТАНОВЛЕН${NC}"
        if [ "${OPENFLUX_ENABLED:-off}" != "on" ]; then
            of_st="${YELLOW}ОСТАНОВЛЕН ВРУЧНУЮ${NC}"
        elif (( of_running > 0 )); then
            of_st="${GREEN}РАБОТАЕТ (каналов: ${of_running}/${of_total})${NC}"
        elif (( of_total == 0 )); then
            of_st="${CYAN}ГОТОВ (клиенты OpenFlux не добавлены)${NC}"
        else
            of_st="${RED}ОСТАНОВЛЕН (0/${of_total})${NC}"
        fi

        local of_ver
        of_ver=$(get_resource_version "OPENFLUX_VER" "установлен")

        local tr_label _probe_u
        IFS='|' read -r tr_label _probe_u <<< "$(_openflux_transport_info "${OPENFLUX_TRANSPORT:-yandex}" "")"

        local relay_state relay_msg relay_line
        IFS='|' read -r relay_state relay_msg <<< "$(check_openflux_relay_status "$force_relay_probe")"
        force_relay_probe=0
        case "$relay_state" in
            OK)   relay_line="${GREEN}${relay_msg}${NC}" ;;
            IDLE) relay_line="${CYAN}${relay_msg}${NC}" ;;
            WARN) relay_line="${YELLOW}${relay_msg}${NC}" ;;
            *)    relay_line="${RED}${relay_msg}${NC}" ;;
        esac

        local rt_lbl="${RED}Sing-box ОСТАНОВЛЕН${NC}"
        if systemctl is-active --quiet angum-singbox.service 2>/dev/null; then
            if [ "${OPENFLUX_ROUTE_MODE:-skuid}" = "socks5" ]; then
                rt_lbl="${GREEN}Sing-box SOCKS5 (127.0.0.1:10881)${NC}"
            elif [ "${OPENFLUX_ENABLED:-off}" != "on" ]; then
                rt_lbl="${YELLOW}Отключён (правила skuid сняты)${NC}"
            elif nft list table ip angum_singbox 2>/dev/null | grep -q "meta skuid"; then
                rt_lbl="${GREEN}Sing-box TUN sb0 (nftables skuid)${NC}"
            else
                rt_lbl="${YELLOW}Требуется перезапуск Sing-box (правило skuid не активно)${NC}"
            fi
        fi

        echo -e "${CYAN}=========================================================${NC}"
        echo -e " Настройки и управление OpenFlux (${YELLOW}${of_ver}${NC})"
        echo -e "${CYAN}=========================================================${NC}"
        echo -e " Статус:         $of_st"
        echo -e " Клиенты OF:     Всего: ${YELLOW}${of_total}${NC} | Онлайн: ${GREEN}${of_online}${NC} | Пауза: ${YELLOW}${of_paused}${NC}"
        echo -e " По умолчанию:   ${YELLOW}${tr_label} (${OPENFLUX_TRANSPORT:-?})${NC}"
        echo -e " Связь с релеем: $relay_line"
        echo -e " Маршрут:        $rt_lbl"
        echo -e "${CYAN}=========================================================${NC}"
        echo " 1. Клиенты OpenFlux (ссылки openflux://, QR, URL, ключи)"
        echo " 2. Создать нового клиента"
        echo " 3. Изменить транспорт по умолчанию (для новых клиентов)"
        echo " 4. Перезапустить все активные каналы OpenFlux"
        if [ "${OPENFLUX_ENABLED:-off}" = "on" ]; then
            echo -e " 5. ${YELLOW}Остановить протокол OpenFlux (все каналы)${NC}"
        else
            echo -e " 5. ${GREEN}Запустить протокол OpenFlux${NC}"
        fi
        echo " 6. Показать логи канала клиента (journalctl)"
        echo " 7. Обновить / пересобрать бинарник OpenFlux"
        echo -e " 8. ${RED}Удалить протокол OpenFlux${NC}"
        echo " R. Перепроверить связь VPS <-> Релей"
        echo " 0. Назад"
        echo -e "${CYAN}=========================================================${NC}"

        local of_opt
        read -r -p " Выберите действие (0-8, R): " of_opt
        case "${of_opt:-0}" in
            1)
                list_clients
                force_relay_probe=1
                ;;
            2)
                create_client
                force_relay_probe=1
                ;;
            3)
                echo -e "\n Выберите новый транспорт по умолчанию:"
                echo -e " ${YELLOW}1.${NC} Yandex Docs (yandex)     ${YELLOW}5.${NC} Yandex Board (boards)"
                echo -e " ${YELLOW}2.${NC} Mail.ru Docs (mailru)    ${YELLOW}6.${NC} Avito Code (avito)"
                echo -e " ${YELLOW}3.${NC} Cups.online (cupsonline) ${YELLOW}7.${NC} Telemost (telemost)"
                echo -e " ${YELLOW}4.${NC} Yandex Volga (vyandex)   ${YELLOW}8.${NC} MAX / OneMe (oneme)"
                local d_tr
                read -r -p " Выбор (1-8, Enter — отмена): " d_tr
                case "$d_tr" in
                    1) OPENFLUX_TRANSPORT="yandex" ;;
                    2) OPENFLUX_TRANSPORT="mailru" ;;
                    3) OPENFLUX_TRANSPORT="cupsonline" ;;
                    4) OPENFLUX_TRANSPORT="vyandex" ;;
                    5) OPENFLUX_TRANSPORT="boards" ;;
                    6) OPENFLUX_TRANSPORT="avito" ;;
                    7) OPENFLUX_TRANSPORT="telemost" ;;
                    8) OPENFLUX_TRANSPORT="oneme" ;;
                    *) continue ;;
                esac
                save_settings
                rebuild_openflux_template
                invalidate_exit_ip_cache
                force_relay_probe=1
                echo -e " ${GREEN}Транспорт по умолчанию изменён на ${OPENFLUX_TRANSPORT}!${NC}"
                sleep 1
                ;;
            4)
                OPENFLUX_ENABLED="on"
                save_settings
                rebuild_openflux_template
                [ -f "$SINGBOX_SVC" ] && setup_singbox_service >/dev/null 2>&1 || true
                local c_r
                while IFS= read -r c_r; do
                    [ -z "$c_r" ] && continue
                    _of_read_client_conf "$c_r" || continue
                    if [ "$OF_C_PAUSED" != "1" ]; then
                        rm -f "$OPENFLUX_CLIENTS_DIR/$c_r/share.link" 2>/dev/null || true
                        systemctl enable --now "angum-openflux@${c_r}.service" >/dev/null 2>&1 || true
                        systemctl restart "angum-openflux@${c_r}.service" 2>/dev/null || true
                    fi
                done < <(_of_list_clients)
                sleep 2
                while IFS= read -r c_r; do
                    [ -n "$c_r" ] && systemctl is-active --quiet "angum-openflux@${c_r}.service" 2>/dev/null && \
                        _of_refresh_client_link "$c_r" >/dev/null 2>&1 || true
                done < <(_of_list_clients)
                invalidate_exit_ip_cache
                force_relay_probe=1
                echo -e " ${GREEN}Все активные каналы OpenFlux перезапущены!${NC}"
                sleep 1
                ;;
            5)
                toggle_openflux_service
                force_relay_probe=1
                ;;
            6)
                mapfile -t OF_CL < <(_of_list_clients)
                if [ ${#OF_CL[@]} -eq 0 ]; then
                    echo -e " ${YELLOW}Клиенты OpenFlux ещё не созданы.${NC}"
                    sleep 1
                else
                    local idx=1 lc
                    echo ""
                    for lc in "${OF_CL[@]}"; do
                        echo -e " ${YELLOW}${idx})${NC} ${lc}"
                        ((idx++))
                    done
                    local l_sel
                    read -r -p " Выберите клиента (1-${#OF_CL[@]}, Enter - 1): " l_sel
                    l_sel="${l_sel:-1}"
                    if [[ "$l_sel" =~ ^[0-9]+$ ]] && (( l_sel >= 1 && l_sel <= ${#OF_CL[@]} )); then
                        clear
                        journalctl -u "angum-openflux@${OF_CL[$((l_sel - 1))]}.service" -n 60 --no-pager
                        echo ""
                        read -r -p " Нажмите Enter..."
                    fi
                fi
                ;;
            7)
                if ensure_openflux_bin "1"; then
                    rebuild_openflux_template
                    if [ "${OPENFLUX_ENABLED:-off}" = "on" ]; then
                        setup_singbox_service >/dev/null 2>&1 || true
                        local c_u
                        while IFS= read -r c_u; do
                            [ -z "$c_u" ] && continue
                            _of_read_client_conf "$c_u" || continue
                            if [ "$OF_C_PAUSED" != "1" ]; then
                                rm -f "$OPENFLUX_CLIENTS_DIR/$c_u/share.link" 2>/dev/null || true
                                systemctl restart "angum-openflux@${c_u}.service" 2>/dev/null || true
                            fi
                        done < <(_of_list_clients)
                        sleep 2
                        while IFS= read -r c_u; do
                            [ -n "$c_u" ] && systemctl is-active --quiet "angum-openflux@${c_u}.service" 2>/dev/null && \
                                _of_refresh_client_link "$c_u" >/dev/null 2>&1 || true
                        done < <(_of_list_clients)
                    fi
                    force_relay_probe=1
                fi
                read -r -p " Нажмите Enter..."
                ;;
            8)
                uninstall_openflux_server
                [ ! -f "$OPENFLUX_CONF" ] && return
                ;;
            r|R)
                invalidate_exit_ip_cache
                force_relay_probe=1
                ;;
            0) return ;;
            *) echo -e " ${RED}Неверный выбор!${NC}"; sleep 1 ;;
        esac
    done
}
