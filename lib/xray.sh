#!/bin/bash
# Angum — Xray-core (VLESS + XHTTP Direct & CDN behind Caddy :443 -> Sing-box :10881)

_xray_generate_uuid() {
    python3 -c 'import uuid; print(str(uuid.uuid4()))' 2>/dev/null || cat /proc/sys/kernel/random/uuid
}

_xray_generate_path() {
    local prefix="${1:-sync}"
    local rnd
    rnd=$(head -c 6 /dev/urandom | od -An -tx1 | tr -d ' \n')
    echo "/api/v2/${prefix}-${rnd}"
}

_xray_generate_origin_key() {
    head -c 24 /dev/urandom | base64 | tr -dc 'a-zA-Z0-9' | head -c 28
}

_xray_validate_domain_fmt() {
    local d="${1:-}"
    [[ -n "$d" && "$d" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?(\.[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?)+$ && ${#d} -le 253 ]]
}

_xray_build_client_uri() {
    local c_name="$1"
    local c_uuid="$2"
    local domain="$3"
    local port="${4:-443}"
    local path="$5"
    local mode="${6:-packet-up}"
    local xmux_on="${7:-on}"
    local kind="${8:-direct}"
    local node_label="${9:-}"

    [ -n "$c_uuid" ] && [ -n "$domain" ] && [ -n "$path" ] || return 0
    python3 - "$c_name" "$c_uuid" "$domain" "$port" "$path" "$mode" "$xmux_on" "$kind" "$node_label" << 'PY_XRAY_URI'
import json, sys, urllib.parse

c_name, c_uuid, dom, port, path, mode, xmux_on, kind, nlbl = sys.argv[1:10]
if not (c_uuid and dom and path):
    sys.exit(0)

if not path.startswith("/"):
    path = "/" + path

use_mode = "packet-up" if kind == "cdn" else (mode if mode in ("packet-up", "auto", "stream-up", "stream-one") else "packet-up")
alpn = "h2,http/1.1" if kind == "cdn" else "h2"

extra = {
    "xPaddingBytes": "100-1000",
    "scMaxEachPostBytes": 1000000,
    "scMinPostsIntervalMs": 30,
    "scMaxBufferedPosts": 30,
}
if str(xmux_on).lower() not in ("off", "0", "false", "no"):
    extra["xmux"] = {
        "maxConcurrency": "16-32",
        "maxConnections": 0,
        "cMaxReuseTimes": "64-128",
        "hMaxRequestTimes": "600-900",
        "hMaxReusableSecs": "1800-3000",
    }

params = [
    ("encryption", "none"),
    ("security", "tls"),
    ("sni", dom),
    ("fp", "chrome"),
    ("alpn", alpn),
    ("type", "xhttp"),
    ("host", dom),
    ("path", path),
    ("mode", use_mode),
    ("extra", json.dumps(extra, separators=(",", ":"))),
]
q = urllib.parse.urlencode(params, safe="")
prefix = "XHTTP CDN" if kind == "cdn" else "XHTTP"
lbl = f"{prefix} - {dom}"
frag = urllib.parse.quote(lbl, safe="-_.")
print(f"vless://{c_uuid}@{dom}:{int(port or 443)}?{q}#{frag}")
PY_XRAY_URI
}

ensure_xray_bin() {
    local force_update="${1:-0}"
    if [ "$force_update" != "1" ] && [ -x "$XRAY_BIN" ]; then
        return 0
    fi

    mkdir -p "$XRAY_DIR" && chmod 700 "$XRAY_DIR"
    local arch zip_name
    case "$(uname -m)" in
        x86_64|amd64)  arch="64" ;;
        aarch64|arm64) arch="arm64-v8a" ;;
        *)
            echo -e " ${RED}Неподдерживаемая архитектура для Xray-core: $(uname -m)${NC}"
            return 1
            ;;
    esac
    zip_name="Xray-linux-${arch}.zip"

    local tag
    tag=$(get_remote_github_tag "XTLS/Xray-core" 2>/dev/null || true)
    if [ -z "$tag" ]; then
        echo -e " ${RED}Не удалось определить последний релиз XTLS/Xray-core на GitHub!${NC}"
        return 1
    fi

    local dl_base="https://github.com/XTLS/Xray-core/releases/download/${tag}"
    local tmp_dir
    tmp_dir=$(mktemp -d "${SESSION_TMP:-/tmp}/xray-dl.XXXXXX") || return 1

    echo -e " ${CYAN}Загрузка Xray-core ${YELLOW}${tag}${CYAN} (${zip_name})...${NC}"
    if ! curl -fsSL --connect-timeout 10 --max-time 120 "${dl_base}/${zip_name}" -o "$tmp_dir/${zip_name}" 2>>"$LOG_FILE"; then
        rm -rf "$tmp_dir"
        echo -e " ${RED}Ошибка загрузки ${zip_name}! Проверьте $LOG_FILE${NC}"
        return 1
    fi

    if ! curl -fsSL --connect-timeout 8 --max-time 25 "${dl_base}/${zip_name}.dgst" -o "$tmp_dir/${zip_name}.dgst" 2>>"$LOG_FILE"; then
        rm -rf "$tmp_dir"
        echo -e " ${RED}[SECURITY] Не удалось загрузить ${zip_name}.dgst для проверки SHA-256!${NC}"
        return 1
    fi

    local expected_sha actual_sha
    expected_sha=$(awk '/^SHA2-256=|^SHA256=/ {gsub(/^[^=]*=[[:space:]]*/, ""); print tolower($1); exit}' "$tmp_dir/${zip_name}.dgst")
    actual_sha=$(sha256sum "$tmp_dir/${zip_name}" | awk '{print tolower($1)}')
    if [ -z "$expected_sha" ] || [ "$expected_sha" != "$actual_sha" ]; then
        rm -rf "$tmp_dir"
        echo -e " ${RED}[SECURITY] Контрольная сумма SHA-256 для ${zip_name} не совпала!${NC}"
        return 1
    fi

    if ! python3 - "$tmp_dir/${zip_name}" "$tmp_dir/xray" << 'PY_UNZIP_XRAY' 2>>"$LOG_FILE"
import os, sys, zipfile
zp, out_bin = sys.argv[1:3]
with zipfile.ZipFile(zp, "r") as zf:
    target = None
    for n in zf.namelist():
        if n == "xray" or n.endswith("/xray"):
            target = n
            break
    if not target:
        raise RuntimeError("xray binary not found in archive")
    with zf.open(target) as src, open(out_bin, "wb") as dst:
        dst.write(src.read())
os.chmod(out_bin, 0o755)
PY_UNZIP_XRAY
    then
        rm -rf "$tmp_dir"
        echo -e " ${RED}Ошибка распаковки бинарника xray!${NC}"
        return 1
    fi

    mv -f "$tmp_dir/xray" "${XRAY_BIN}.tmp.$$"
    chmod 755 "${XRAY_BIN}.tmp.$$"
    mv -f "${XRAY_BIN}.tmp.$$" "$XRAY_BIN"
    rm -rf "$tmp_dir"

    set_resource_version "XRAY_VER" "$tag"
    echo -e " ${GREEN}Xray-core ${tag} установлен (SHA-256 подтверждён).${NC}"
    return 0
}

_xray_ensure_all_clients_uuids() {
    mkdir -p "$WORKDIR" && chmod 700 "$WORKDIR"
    mapfile -t _xr_all < <(get_all_unified_clients 2>/dev/null || true)
    local _c
    for _c in "${_xr_all[@]}"; do
        [ -n "$_c" ] && ensure_client_meta_record "$_c" "0" >/dev/null
    done
}

_xray_list_clients() {
    [ -f "$XRAY_CONF" ] || return 0
    python3 - "$XRAY_CONF" << 'PY_XR_LIST' 2>/dev/null
import json, sys
try:
    cfg = json.load(open(sys.argv[1], "r", encoding="utf-8"))
except Exception:
    sys.exit(0)
seen = set()
for inb in cfg.get("inbounds", []):
    for cl in (inb.get("settings") or {}).get("clients", []) or []:
        em = str(cl.get("email", "") or "").strip()
        if em and em not in seen:
            seen.add(em)
            print(em)
PY_XR_LIST
}

get_xray_clients_counts() {
    if [ ! -f "$XRAY_CONF" ]; then
        echo "0|0|0"
        return 0
    fi
    python3 - "$CLIENT_META" "$WORKDIR/client_traffic.json" "$WG_CONF" "$NAIVE_USERS" "$OPENFLUX_CLIENTS_DIR" "$XRAY_CONF" << 'PY_XR_CNT' 2>/dev/null || echo "0|0|0"
import json, os, sys, time

meta_p, tr_p, wg_p, nv_p, of_dir, xr_p = sys.argv[1:7]
meta = {}
if os.path.exists(meta_p):
    try:
        meta = json.load(open(meta_p, "r", encoding="utf-8")).get("clients", {})
    except Exception:
        pass

tr_db = {}
if os.path.exists(tr_p):
    try:
        tr_db = json.load(open(tr_p, "r", encoding="utf-8")).get("clients", {})
    except Exception:
        pass

paused = set()
present = set()
if os.path.exists(wg_p):
    for ln in open(wg_p, "r", encoding="utf-8", errors="ignore"):
        s = ln.strip()
        if s.startswith("# Client:"):
            r = s.split(":", 1)[1].strip()
            if r.endswith("[PAUSED]"):
                c = r[:-8].strip(); present.add(c); paused.add(c)
            elif r:
                present.add(r)
if os.path.exists(nv_p):
    for ln in open(nv_p, "r", encoding="utf-8", errors="ignore"):
        s = ln.strip()
        if ":" not in s: continue
        u = s.split(":", 1)[0]
        if u.startswith("#PAUSED#"):
            c = u[8:]; present.add(c); paused.add(c)
        elif u and not u.startswith("#"):
            present.add(u)
if os.path.isdir(of_dir):
    for e in os.listdir(of_dir):
        cf = os.path.join(of_dir, e, "client.conf")
        if os.path.isfile(cf):
            present.add(e)
            for ln in open(cf, "r", encoding="utf-8", errors="ignore"):
                if ln.strip().startswith("OPENFLUX_PAUSED=") and "1" in ln:
                    paused.add(e)
if os.path.exists(xr_p):
    try:
        cfg = json.load(open(xr_p, "r", encoding="utf-8"))
        for inb in cfg.get("inbounds", []):
            for cl in (inb.get("settings") or {}).get("clients", []) or []:
                em = str(cl.get("email", "") or "").strip()
                if em:
                    present.add(em)
    except Exception:
        pass

now_ts = int(time.time())
tot = 0; p_cnt = 0; on_cnt = 0
for c in sorted(present):
    m = meta.get(c, {})
    if not m.get("xray_uuid"):
        continue
    tot += 1
    if c in paused or m.get("xray_paused"):
        p_cnt += 1
    else:
        ls = int((tr_db.get(c) or {}).get("xray_last_seen", 0) or 0)
        if ls > 0 and (now_ts - ls) <= 180:
            on_cnt += 1
print(f"{tot}|{on_cnt}|{p_cnt}")
PY_XR_CNT
}

rebuild_xray_config() {
    load_settings 2>/dev/null || true
    [ -n "${XRAY_DOMAIN:-}" ] || return 1
    mkdir -p "$XRAY_DIR" && chmod 700 "$XRAY_DIR"

    if [ -z "${XRAY_PATH:-}" ]; then
        XRAY_PATH=$(_xray_generate_path "sync")
        save_settings
    fi
    if [ -n "${XRAY_CDN_DOMAIN:-}" ] && [ -z "${XRAY_CDN_PATH:-}" ]; then
        XRAY_CDN_PATH=$(_xray_generate_path "edge")
        save_settings
    fi

    _xray_ensure_all_clients_uuids

    python3 - "$XRAY_CONF" "$CLIENT_META" "$WG_CONF" "$NAIVE_USERS" "$OPENFLUX_CLIENTS_DIR" \
        "${XRAY_DOMAIN}" "${XRAY_PATH}" "${XRAY_DIRECT_PORT:-10443}" \
        "${XRAY_CDN_DOMAIN:-}" "${XRAY_CDN_PATH:-}" "${XRAY_CDN_PORT:-10444}" \
        "${XRAY_API_PORT:-10085}" << 'PY_XRAY_CFG'
import json, os, sys, tempfile

(conf_p, meta_p, wg_p, nv_p, of_dir,
 x_dom, x_path, d_port, c_dom, c_path, c_port, api_port) = sys.argv[1:13]

meta = {}
if os.path.exists(meta_p):
    try:
        meta = json.load(open(meta_p, "r", encoding="utf-8")).get("clients", {})
    except Exception:
        pass

present = set()
paused = set()
if os.path.exists(wg_p):
    for ln in open(wg_p, "r", encoding="utf-8", errors="ignore"):
        s = ln.strip()
        if s.startswith("# Client:"):
            r = s.split(":", 1)[1].strip()
            if r.endswith("[PAUSED]"):
                c = r[:-8].strip(); present.add(c); paused.add(c)
            elif r:
                present.add(r)
if os.path.exists(nv_p):
    for ln in open(nv_p, "r", encoding="utf-8", errors="ignore"):
        s = ln.strip()
        if ":" not in s: continue
        u = s.split(":", 1)[0]
        if u.startswith("#PAUSED#"):
            c = u[8:]; present.add(c); paused.add(c)
        elif u and not u.startswith("#"):
            present.add(u)
if os.path.isdir(of_dir):
    for e in os.listdir(of_dir):
        cf = os.path.join(of_dir, e, "client.conf")
        if os.path.isfile(cf):
            present.add(e)
            for ln in open(cf, "r", encoding="utf-8", errors="ignore"):
                if ln.strip().startswith("OPENFLUX_PAUSED=") and "1" in ln:
                    paused.add(e)

for cname, rec in meta.items():
    if isinstance(rec, dict) and rec.get("xray_only"):
        present.add(cname)

active_clients = []
for c in sorted(present):
    m = meta.get(c, {})
    uid = str(m.get("xray_uuid", "") or "").strip()
    if not uid:
        continue
    if c in paused or m.get("xray_paused"):
        continue
    active_clients.append({"id": uid, "email": c, "level": 0})

def make_xhttp_inbound(tag: str, port: int, path: str, clients_list: list) -> dict:
    p = path if path.startswith("/") else "/" + path
    return {
        "tag": tag,
        "listen": "127.0.0.1",
        "port": int(port),
        "protocol": "vless",
        "settings": {
            "clients": list(clients_list),
            "decryption": "none",
        },
        "streamSettings": {
            "network": "xhttp",
            "security": "none",
            "sockopt": {
                "trustedXForwardedFor": ["127.0.0.1", "::1"],
            },
            "xhttpSettings": {
                "path": p,
                "mode": "auto",
                "scMaxEachPostBytes": 1000000,
                "scMaxBufferedPosts": 30,
                "xPaddingBytes": "100-1000",
                "noSSEHeader": False,
            },
        },
        "sniffing": {
            "enabled": True,
            "destOverride": ["http", "tls", "quic"],
            "routeOnly": True,
        },
    }

inbounds = [
    {
        "tag": "api",
        "listen": "127.0.0.1",
        "port": int(api_port),
        "protocol": "dokodemo-door",
        "settings": {"address": "127.0.0.1"},
    },
    make_xhttp_inbound("vless-xhttp-direct", int(d_port), x_path, active_clients),
]
if c_dom and c_path:
    inbounds.append(make_xhttp_inbound("vless-xhttp-cdn", int(c_port), c_path, active_clients))

cfg = {
    "log": {"loglevel": "warning", "access": "/run/angum-xray-access.log"},
    "stats": {},
    "api": {
        "tag": "api",
        "services": ["HandlerService", "StatsService"],
    },
    "policy": {
        "levels": {
            "0": {
                "statsUserUplink": True,
                "statsUserDownlink": True,
            }
        },
        "system": {
            "statsInboundUplink": False,
            "statsInboundDownlink": False,
        },
    },
    "inbounds": inbounds,
    "outbounds": [
        {
            "tag": "singbox-out",
            "protocol": "socks",
            "settings": {
                "address": "127.0.0.1",
                "port": 10881,
            },
        },
        {"tag": "direct", "protocol": "freedom"},
        {"tag": "block", "protocol": "blackhole"},
    ],
    "routing": {
        "domainStrategy": "AsIs",
        "rules": [
            {"type": "field", "inboundTag": ["api"], "outboundTag": "api"},
            {"type": "field", "outboundTag": "singbox-out", "network": "tcp,udp"},
        ],
    },
}

d_dir = os.path.dirname(os.path.abspath(conf_p))
os.makedirs(d_dir, exist_ok=True)
fd, tmp_p = tempfile.mkstemp(dir=d_dir, prefix=".xray-cfg.tmp.")
with os.fdopen(fd, "w", encoding="utf-8") as f:
    json.dump(cfg, f, indent=2, ensure_ascii=False)
    f.write("\n")
os.chmod(tmp_p, 0o600)
os.replace(tmp_p, conf_p)
PY_XRAY_CFG
}

_xray_validate_config() {
    [ -f "$XRAY_CONF" ] || { echo "Конфиг Xray не найден: $XRAY_CONF" >&2; return 1; }
    if [ -x "$XRAY_BIN" ]; then
        local test_out
        if ! test_out=$("$XRAY_BIN" run -test -c "$XRAY_CONF" 2>&1); then
            echo "Ошибка валидации конфига Xray: ${test_out}" >&2
            return 1
        fi
    fi
    return 0
}

_xray_restart_and_verify() {
    _xray_validate_config || return 1
    local err_msg=""
    if ! err_msg=$(systemctl restart angum-xray.service 2>&1); then
        echo "Не удалось перезапустить angum-xray.service: ${err_msg}" >&2
        return 1
    fi
    if [ "${ANGUM_TESTING:-0}" != "1" ]; then
        sleep 1
    fi
    if ! systemctl is-active --quiet angum-xray.service 2>/dev/null; then
        local j_err=""
        j_err=$(journalctl -u angum-xray.service -n 5 --no-pager 2>/dev/null | tr '\n' ' ' | cut -c1-300 || true)
        echo "Служба angum-xray.service не активна после запуска${j_err:+: $j_err}" >&2
        return 1
    fi
    return 0
}

setup_xray_service() {
    write_atomic "$XRAY_SVC" 644 << EOF
[Unit]
Description=Angum Xray-core (VLESS XHTTP Direct/CDN -> Sing-box)
After=network-online.target angum-singbox.service
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
Type=simple
Environment=GOMEMLIMIT=128MiB
ExecStart=${XRAY_BIN} run -c ${XRAY_CONF}
ExecStopPost=-/bin/bash -c '[ -x /opt/angum/traffic_flush.sh ] && /opt/angum/traffic_flush.sh >/dev/null 2>&1 || true'
Restart=always
RestartSec=3
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload >/dev/null 2>&1 || true
    systemctl enable angum-xray.service >/dev/null 2>&1 || true
}

_xray_hot_sync_client() {
    local action="$1"
    local c_name="$2"
    local c_uuid="${3:-}"
    [ -f "$XRAY_CONF" ] || return 0

    rebuild_xray_config || return 1

    if ! systemctl is-active --quiet angum-xray.service 2>/dev/null; then
        return 0
    fi

    local tags=("vless-xhttp-direct")
    [ -n "${XRAY_CDN_DOMAIN:-}" ] && tags+=("vless-xhttp-cdn")

    if [ -x "$XRAY_BIN" ]; then
        local hot_ok=1 t
        if [ "$action" = "add" ] && [ -n "$c_uuid" ]; then
            local tmp_adu
            tmp_adu=$(mktemp "${SESSION_TMP:-/tmp}/xray-adu.XXXXXX.json")
            python3 - "$tmp_adu" "$c_name" "$c_uuid" "${tags[@]}" << 'PY_ADU'
import json, sys
out_p, email, uid = sys.argv[1:4]
tags = sys.argv[4:]
doc = {"inbounds": [{"tag": t, "protocol": "vless", "settings": {"clients": [{"id": uid, "email": email, "level": 0}]}} for t in tags]}
with open(out_p, "w", encoding="utf-8") as f:
    json.dump(doc, f)
PY_ADU
            for t in "${tags[@]}"; do
                "$XRAY_BIN" api rmu --server="127.0.0.1:${XRAY_API_PORT:-10085}" -tag="$t" "$c_name" >/dev/null 2>&1 || true
            done
            if ! "$XRAY_BIN" api adu --server="127.0.0.1:${XRAY_API_PORT:-10085}" "$tmp_adu" >/dev/null 2>&1; then
                hot_ok=0
            fi
            rm -f "$tmp_adu"
        elif [ "$action" = "remove" ]; then
            for t in "${tags[@]}"; do
                if ! "$XRAY_BIN" api rmu --server="127.0.0.1:${XRAY_API_PORT:-10085}" -tag="$t" "$c_name" >/dev/null 2>&1; then
                    hot_ok=0
                fi
            done
        else
            hot_ok=0
        fi
        if [ "$hot_ok" -eq 1 ]; then
            return 0
        fi
    fi

    _xray_restart_and_verify >/dev/null 2>&1 || true
    return 0
}

_provision_xray_for_client() {
    local c_name="$1"
    local forced_uuid="${2:-}"
    [ -f "$XRAY_CONF" ] || return 0
    ensure_client_meta_record "$c_name" "0" >/dev/null
    if [ -n "$forced_uuid" ] && [[ "$forced_uuid" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]]; then
        _set_client_meta_field "$c_name" "xray_uuid" "$forced_uuid"
    fi
    local c_uuid
    c_uuid=$(python3 - "$CLIENT_META" "$c_name" << 'PY_GET_UUID' 2>/dev/null
import json, sys
try:
    d = json.load(open(sys.argv[1], "r", encoding="utf-8")).get("clients", {})
    print(d.get(sys.argv[2], {}).get("xray_uuid", ""))
except Exception:
    pass
PY_GET_UUID
)
    _xray_hot_sync_client "add" "$c_name" "$c_uuid"
    return 0
}

deploy_xray_decoys() {
    load_settings 2>/dev/null || true
    local parent_dom="${NAIVE_DOMAIN:-${XRAY_DOMAIN:-}}"
    ensure_decoy_personalizer 2>/dev/null || true

    _deploy_one_xray_decoy() {
        local target_dir="$1"
        local sub_dom="$2"
        local sec_type="$3"
        [ -n "$sub_dom" ] || return 0
        if [ -d "${ANGUM_ROOT}/decoy" ] && [ -f "${ANGUM_ROOT}/decoy/index.html" ]; then
            rm -rf "$target_dir" && mkdir -p "$target_dir"
            cp -a "${ANGUM_ROOT}/decoy"/. "$target_dir/"
            if [ -f "${WORKDIR}/decoy_personalize.py" ]; then
                python3 "${WORKDIR}/decoy_personalize.py" "$target_dir" "$sub_dom" \
                    --parent-domain "$parent_dom" --section "$sec_type" >/dev/null 2>&1 || true
            fi
        else
            mkdir -p "$target_dir"
            cat << EOF > "$target_dir/index.html"
<!DOCTYPE html><html lang="en"><head><meta charset="UTF-8"><meta name="robots" content="noindex,nofollow"><title>${sub_dom}</title></head><body><h1>${sub_dom}</h1></body></html>
EOF
        fi
        chown -R www-data:www-data "$target_dir" 2>/dev/null || true
        chmod -R 755 "$target_dir" 2>/dev/null || true
    }

    if [ -n "${XRAY_DOMAIN:-}" ]; then
        _deploy_one_xray_decoy "$NGINX_DECOY_XRAY_DIR" "$XRAY_DOMAIN" "direct"
    fi
    if [ -n "${XRAY_CDN_DOMAIN:-}" ]; then
        _deploy_one_xray_decoy "$NGINX_DECOY_CDN_DIR" "$XRAY_CDN_DOMAIN" "cdn"
    fi
    unset -f _deploy_one_xray_decoy
    return 0
}

_core_install_xray() {
    local input_domain="$1"
    local force_dns="${2:-0}"

    load_settings 2>/dev/null || true
    if [ ! -f "$NAIVE_CADDYFILE" ] || [ -z "${NAIVE_DOMAIN:-}" ]; then
        echo "Для работы Xray (XHTTP) требуется установленный NaiveProxy (Caddy :443)" >&2
        return 1
    fi
    if ! _xray_validate_domain_fmt "$input_domain"; then
        echo "Некорректный формат домена: ${input_domain}" >&2
        return 1
    fi
    if [ "${input_domain,,}" = "${NAIVE_DOMAIN,,}" ]; then
        echo "Субдомен Xray должен отличаться от основного домена NaiveProxy (${NAIVE_DOMAIN})" >&2
        return 1
    fi

    if [ "$force_dns" != "1" ]; then
        local detected_ip resolved_ip
        detected_ip="${SERVER_IP:-$(curl -s --connect-timeout 3 --max-time 5 --ipv4 https://api.ipify.org 2>/dev/null || true)}"
        resolved_ip=$(getent ahostsv4 "$input_domain" 2>/dev/null | awk '{print $1}' | head -n 1)
        if [ -z "$resolved_ip" ]; then
            echo "DNS A-запись для '${input_domain}' не найдена" >&2
            return 1
        fi
        if [ -n "$detected_ip" ] && [ "$resolved_ip" != "$detected_ip" ]; then
            echo "DNS '${input_domain}' указывает на ${resolved_ip}, а IP VPS — ${detected_ip}" >&2
            return 1
        fi
    fi

    ensure_xray_bin "0" || return 1

    XRAY_DOMAIN="${input_domain,,}"
    XRAY_ENABLED="on"
    [ -z "${XRAY_PATH:-}" ] && XRAY_PATH=$(_xray_generate_path "sync")
    XRAY_MODE="${XRAY_MODE:-packet-up}"
    XRAY_XMUX="${XRAY_XMUX:-on}"
    save_settings

    _xray_ensure_all_clients_uuids
    rebuild_xray_config || return 1
    setup_xray_service
    deploy_xray_decoys
    deploy_nginx_decoy "preserve" >/dev/null 2>&1 || true
    rebuild_naive_caddyfile || return 1
    reload_or_restart_naive >/dev/null 2>&1 || true

    _xray_restart_and_verify || return 1
    setup_traffic_accounting >/dev/null 2>&1 || true
    rebuild_client_subscriptions >/dev/null 2>&1 || true
    return 0
}

_core_set_xray_domain() {
    local new_dom="$1"
    local force_dns="${2:-0}"
    load_settings 2>/dev/null || true
    [ -f "$XRAY_CONF" ] || { echo "Xray не установлен" >&2; return 1; }
    if ! _xray_validate_domain_fmt "$new_dom"; then
        echo "Некорректный формат домена: ${new_dom}" >&2
        return 1
    fi
    if [ "${new_dom,,}" = "${NAIVE_DOMAIN,,}" ] || [ "${new_dom,,}" = "${XRAY_CDN_DOMAIN,,}" ]; then
        echo "Субдомен Xray не должен совпадать с NAIVE_DOMAIN или XRAY_CDN_DOMAIN" >&2
        return 1
    fi
    if [ "$force_dns" != "1" ]; then
        local detected_ip resolved_ip
        detected_ip="${SERVER_IP:-$(curl -s --connect-timeout 3 --max-time 5 --ipv4 https://api.ipify.org 2>/dev/null || true)}"
        resolved_ip=$(getent ahostsv4 "$new_dom" 2>/dev/null | awk '{print $1}' | head -n 1)
        if [ -z "$resolved_ip" ] || { [ -n "$detected_ip" ] && [ "$resolved_ip" != "$detected_ip" ]; }; then
            echo "DNS A-запись для '${new_dom}' (${resolved_ip:-нет}) не совпадает с IP VPS (${detected_ip:-?})" >&2
            return 1
        fi
    fi

    XRAY_DOMAIN="${new_dom,,}"
    save_settings
    deploy_xray_decoys
    deploy_nginx_decoy "preserve" >/dev/null 2>&1 || true
    rebuild_naive_caddyfile || return 1
    reload_or_restart_naive >/dev/null 2>&1 || true
    rebuild_client_subscriptions >/dev/null 2>&1 || true
    return 0
}

_core_set_xray_cdn_domain() {
    local cdn_dom="$1"
    load_settings 2>/dev/null || true
    [ -f "$XRAY_CONF" ] || { echo "Xray не установлен" >&2; return 1; }

    if [[ -z "$cdn_dom" || "$cdn_dom" = "off" || "$cdn_dom" = "0" || "$cdn_dom" = "-" ]]; then
        XRAY_CDN_DOMAIN=""
        save_settings
        rm -rf "$NGINX_DECOY_CDN_DIR" 2>/dev/null || true
        rebuild_xray_config || return 1
        deploy_nginx_decoy "preserve" >/dev/null 2>&1 || true
        rebuild_naive_caddyfile || return 1
        reload_or_restart_naive >/dev/null 2>&1 || true
        _xray_restart_and_verify || return 1
        rebuild_client_subscriptions >/dev/null 2>&1 || true
        return 0
    fi

    if ! _xray_validate_domain_fmt "$cdn_dom"; then
        echo "Некорректный формат CDN-домена: ${cdn_dom}" >&2
        return 1
    fi
    if [ "${cdn_dom,,}" = "${NAIVE_DOMAIN,,}" ] || [ "${cdn_dom,,}" = "${XRAY_DOMAIN,,}" ]; then
        echo "CDN-субдомен должен отличаться от NAIVE_DOMAIN и XRAY_DOMAIN" >&2
        return 1
    fi

    XRAY_CDN_DOMAIN="${cdn_dom,,}"
    [ -z "${XRAY_CDN_PATH:-}" ] && XRAY_CDN_PATH=$(_xray_generate_path "edge")
    save_settings

    rebuild_xray_config || return 1
    deploy_xray_decoys
    deploy_nginx_decoy "preserve" >/dev/null 2>&1 || true
    rebuild_naive_caddyfile || return 1
    reload_or_restart_naive >/dev/null 2>&1 || true
    _xray_restart_and_verify || return 1
    rebuild_client_subscriptions >/dev/null 2>&1 || true
    return 0
}

_core_set_xray_origin_key() {
    local key_arg="$1"
    load_settings 2>/dev/null || true
    [ -f "$XRAY_CONF" ] || { echo "Xray не установлен" >&2; return 1; }

    if [[ -z "$key_arg" || "$key_arg" = "off" || "$key_arg" = "0" || "$key_arg" = "-" ]]; then
        XRAY_ORIGIN_KEY=""
    elif [ "$key_arg" = "gen" ]; then
        XRAY_ORIGIN_KEY=$(_xray_generate_origin_key)
    else
        if [[ ! "$key_arg" =~ ^[a-zA-Z0-9._-]{8,64}$ ]]; then
            echo "Ключ X-Origin-Key должен содержать 8-64 символа (a-zA-Z0-9._-)" >&2
            return 1
        fi
        XRAY_ORIGIN_KEY="$key_arg"
    fi
    save_settings
    rebuild_naive_caddyfile || return 1
    reload_or_restart_naive >/dev/null 2>&1 || true
    return 0
}

_core_rotate_xray_paths() {
    load_settings 2>/dev/null || true
    [ -f "$XRAY_CONF" ] || { echo "Xray не установлен" >&2; return 1; }
    XRAY_PATH=$(_xray_generate_path "sync")
    [ -n "${XRAY_CDN_DOMAIN:-}" ] && XRAY_CDN_PATH=$(_xray_generate_path "edge")
    save_settings
    rebuild_xray_config || return 1
    rebuild_naive_caddyfile || return 1
    reload_or_restart_naive >/dev/null 2>&1 || true
    _xray_restart_and_verify || return 1
    rebuild_client_subscriptions >/dev/null 2>&1 || true
    return 0
}

_core_uninstall_xray() {
    [ -f "$XRAY_CONF" ] || [ -f "$XRAY_SVC" ] || return 1
    load_settings 2>/dev/null || true
    systemctl disable --now angum-xray.service >/dev/null 2>&1 || true
    rm -f "$XRAY_SVC"
    rm -rf "$XRAY_DIR" "$NGINX_DECOY_XRAY_DIR" "$NGINX_DECOY_CDN_DIR"
    XRAY_ENABLED="off"
    XRAY_DOMAIN=""
    XRAY_CDN_DOMAIN=""
    XRAY_PATH=""
    XRAY_CDN_PATH=""
    XRAY_ORIGIN_KEY=""
    save_settings
    _modify_client_traffic_db "clear_xray" >/dev/null 2>&1 || true
    systemctl daemon-reload >/dev/null 2>&1 || true
    if [ -f "$NAIVE_CADDYFILE" ]; then
        deploy_nginx_decoy "preserve" >/dev/null 2>&1 || true
        rebuild_naive_caddyfile >/dev/null 2>&1 || true
        reload_or_restart_naive >/dev/null 2>&1 || true
        rebuild_client_subscriptions >/dev/null 2>&1 || true
    fi
    return 0
}

install_xray_server() {
    local mode="${1:-standalone}"
    load_settings 2>/dev/null || true
    if [ ! -f "$NAIVE_CADDYFILE" ] || [ -z "${NAIVE_DOMAIN:-}" ]; then
        echo -e " ${RED}Для установки Xray (XHTTP) сначала установите NaiveProxy (Caddy :443).${NC}"
        [ "$mode" = "standalone" ] && read -r -p " Нажмите Enter..."
        return 1
    fi

    local detected_ip
    detected_ip="${SERVER_IP:-$(curl -s --connect-timeout 3 --max-time 5 --ipv4 https://api.ipify.org 2>/dev/null || true)}"

    local input_domain="" force_dns=0
    while true; do
        echo -e "\n${CYAN}=========================================================${NC}"
        echo -e " Установка Xray-core (VLESS + XHTTP поверх Caddy :443)"
        echo -e "${CYAN}=========================================================${NC}"
        echo -e " Основной домен Naive: ${GREEN}${NAIVE_DOMAIN}${NC}"
        echo -e " Транспорт:            ${GREEN}VLESS + XHTTP (packet-up + xmux)${NC}"
        echo -e " Выход трафика:        ${GREEN}Sing-box (127.0.0.1:10881)${NC}"
        echo -e " IP сервера:           ${YELLOW}${detected_ip:-Не определён}${NC}"
        echo -e "${CYAN}=========================================================${NC}"
        echo -e " Укажите субдомен для прямого подключения XHTTP (например, api.${NAIVE_DOMAIN#*.})"
        echo -e " (CDN-субдомен сейчас не требуется — его можно добавить позже в меню Xray)"
        read -r -p " Субдомен Xray (или 0 для отмены): " input_domain
        input_domain=$(echo "$input_domain" | tr -d ' \t\r\n"'\''')

        if [ "$input_domain" = "0" ] || [ -z "$input_domain" ]; then
            echo -e " ${YELLOW}Установка Xray (XHTTP) пропущена.${NC}"
            return 0
        fi
        if ! _xray_validate_domain_fmt "$input_domain"; then
            echo -e " ${RED}Некорректный формат домена '${input_domain}'!${NC}"
            continue
        fi
        if [ "${input_domain,,}" = "${NAIVE_DOMAIN,,}" ]; then
            echo -e " ${RED}Субдомен Xray должен отличаться от домена NaiveProxy (${NAIVE_DOMAIN})!${NC}"
            continue
        fi

        echo -e " Проверка DNS A-записи для ${YELLOW}${input_domain}${NC}..."
        local resolved_ip
        resolved_ip=$(getent ahostsv4 "$input_domain" 2>/dev/null | awk '{print $1}' | head -n 1)
        if [ -z "$resolved_ip" ]; then
            echo -e " ${RED}Ошибка DNS: Домен '${input_domain}' не имеет A-записи!${NC}"
        elif [ -n "$detected_ip" ] && [ "$resolved_ip" != "$detected_ip" ]; then
            echo -e " ${RED}Несовпадение DNS!${NC} Домен: ${RED}${resolved_ip}${NC} | IP VPS: ${GREEN}${detected_ip}${NC}"
        else
            echo -e " DNS-запись проверена: ${GREEN}${input_domain} -> ${resolved_ip}${NC}"
            force_dns=0
            break
        fi

        echo " 1. Ввести другой домен или перепроверить DNS"
        echo " 2. Всё равно продолжить с доменом ${input_domain}"
        echo " 0. Отменить"
        local dns_act
        read -r -p " Ваш выбор (0-2, Enter - 1): " dns_act
        case "${dns_act:-1}" in
            1) continue ;;
            2) force_dns=1; break ;;
            *) return 0 ;;
        esac
    done

    if _core_install_xray "$input_domain" "$force_dns"; then
        sleep 1
        if systemctl is-active --quiet angum-xray.service 2>/dev/null; then
            echo -e "\n ${GREEN}Xray (VLESS + XHTTP) успешно установлен и запущен!${NC}"
            echo -e " Субдомен Direct: ${YELLOW}https://${XRAY_DOMAIN}${NC} (путь: ${CYAN}${XRAY_PATH}${NC})"
            echo -e " Заглушка:        ${GREEN}Раздел API Gateway бренда ${NAIVE_DOMAIN}${NC}"
            echo -e " Подписки и UUID всех клиентов обновлены."
        else
            echo -e " ${YELLOW}Xray настроен, проверьте статус: journalctl -u angum-xray -n 30${NC}"
        fi
    else
        echo -e " ${RED}Ошибка установки Xray (XHTTP)! Проверьте $LOG_FILE и journalctl -u angum-xray -n 30${NC}"
    fi
    [ "$mode" = "standalone" ] && read -r -p " Нажмите Enter..."
    return 0
}

xray_server_menu() {
    while true; do
        load_settings 2>/dev/null || true
        clear

        if [ ! -f "$XRAY_CONF" ]; then
            echo -e "${CYAN}=========================================================${NC}"
            echo -e " Настройки Xray (VLESS + XHTTP)"
            echo -e "${CYAN}=========================================================${NC}"
            echo -e " Статус: ${YELLOW}НЕ УСТАНОВЛЕН${NC}"
            if [ -f "$NAIVE_CADDYFILE" ]; then
                echo -e " Caddy (:443): ${GREEN}ГОТОВ (${NAIVE_DOMAIN})${NC}"
                echo -e "${CYAN}=========================================================${NC}"
                echo " 1. Установить Xray (VLESS + XHTTP) на субдомен"
            else
                echo -e " Caddy (:443): ${RED}НЕ УСТАНОВЛЕН${NC} (сначала установите NaiveProxy)"
                echo -e "${CYAN}=========================================================${NC}"
            fi
            echo " 0. Назад в главное меню"
            echo -e "${CYAN}=========================================================${NC}"
            local ch0
            read -r -p " Выберите действие: " ch0
            case "$ch0" in
                1) [ -f "$NAIVE_CADDYFILE" ] && install_xray_server "standalone" ;;
                0) return ;;
            esac
            continue
        fi

        local xr_st="${RED}ОСТАНОВЛЕН${NC}"
        systemctl is-active --quiet angum-xray.service 2>/dev/null && xr_st="${GREEN}РАБОТАЕТ${NC}"
        local xr_ver xr_tot xr_on xr_p
        xr_ver=$(get_resource_version "XRAY_VER" "установлен")
        IFS='|' read -r xr_tot xr_on xr_p <<< "$(get_xray_clients_counts)"
        local cdn_st="${YELLOW}не задан${NC}"
        [ -n "${XRAY_CDN_DOMAIN:-}" ] && cdn_st="${GREEN}${XRAY_CDN_DOMAIN}${NC} (${XRAY_CDN_PATH:-})"
        local okey_st="${YELLOW}отключён${NC}"
        [ -n "${XRAY_ORIGIN_KEY:-}" ] && okey_st="${GREEN}ВКЛ (${XRAY_ORIGIN_KEY:0:6}...)${NC}"

        echo -e "${CYAN}=========================================================${NC}"
        echo -e " Настройки Xray (VLESS + XHTTP) [${YELLOW}${xr_ver}${NC}]"
        echo -e "${CYAN}=========================================================${NC}"
        echo -e " Статус службы:   $xr_st (Direct :${XRAY_DIRECT_PORT}, API :${XRAY_API_PORT})"
        echo -e " Субдомен Direct: ${GREEN}${XRAY_DOMAIN}${NC} (${XRAY_PATH:-})"
        echo -e " Субдомен CDN:    $cdn_st"
        echo -e " Защита CDN Key:  $okey_st"
        echo -e " Режим / xmux:    ${GREEN}${XRAY_MODE:-packet-up}${NC} / xmux: ${GREEN}${XRAY_XMUX:-on}${NC}"
        echo -e " Выход трафика:   ${GREEN}Sing-box (127.0.0.1:10881)${NC}"
        echo -e " Клиенты Xray:    Всего: ${YELLOW}${xr_tot}${NC} | Онлайн: ${GREEN}${xr_on}${NC} | Пауза: ${YELLOW}${xr_p}${NC}"
        echo -e "${CYAN}=========================================================${NC}"
        echo " 1. Изменить основной субдомен (Direct)"
        echo " 2. Настроить / отключить CDN-субдомен (Yandex / Selectel CDN)"
        echo " 3. Настроить защитный заголовок X-Origin-Key (для CDN)"
        echo " 4. Памятка настройки Yandex / Selectel CDN"
        echo " 5. Переключить режим Direct (packet-up / auto / stream-up)"
        echo " 6. Включить / отключить xmux"
        echo " 7. Ротировать секретные пути XHTTP (обновит подписки)"
        echo " 8. Перегенерировать заглушки субдоменов XHTTP"
        echo " 9. Перезапустить Xray (и синхронизировать клиентов)"
        echo " 10. Обновить бинарник Xray-core"
        echo -e " 11. ${RED}Удалить Xray (XHTTP)${NC}"
        echo " 0. Назад в главное меню"
        echo -e "${CYAN}=========================================================${NC}"
        local ch
        read -r -p " Выберите действие (0-11): " ch
        case "$ch" in
            1)
                local nd
                read -r -p " Новый субдомен Direct (0 - отмена): " nd
                nd=$(echo "$nd" | tr -d ' \t\r\n"'\''')
                if [ -n "$nd" ] && [ "$nd" != "0" ]; then
                    if _core_set_xray_domain "$nd" "0"; then
                        echo -e " ${GREEN}Субдомен обновлён: ${XRAY_DOMAIN}${NC}"
                    else
                        local f_ans
                        read -r -p " Продолжить без совпадения DNS? (y/N): " f_ans
                        [[ "$f_ans" =~ ^[yY]$ ]] && _core_set_xray_domain "$nd" "1" && echo -e " ${GREEN}Обновлено!${NC}"
                    fi
                    read -r -p " Нажмите Enter..."
                fi
                ;;
            2)
                local cd
                echo -e " Текущий CDN-субдомен: ${YELLOW}${XRAY_CDN_DOMAIN:-не задан}${NC}"
                read -r -p " Введите CDN-субдомен (или 'off' для отключения, 0 - отмена): " cd
                cd=$(echo "$cd" | tr -d ' \t\r\n"'\''')
                if [ -n "$cd" ] && [ "$cd" != "0" ]; then
                    if _core_set_xray_cdn_domain "$cd"; then
                        echo -e " ${GREEN}Настройка CDN-субдомена применена!${NC}"
                    else
                        echo -e " ${RED}Ошибка настройки CDN-субдомена!${NC}"
                    fi
                    read -r -p " Нажмите Enter..."
                fi
                ;;
            3)
                echo " 1. Сгенерировать случайный X-Origin-Key"
                echo " 2. Отключить проверку X-Origin-Key"
                echo " 0. Отмена"
                local ok_ch
                read -r -p " Выбор (0-2): " ok_ch
                case "$ok_ch" in
                    1) _core_set_xray_origin_key "gen" && echo -e " ${GREEN}Ключ X-Origin-Key: ${YELLOW}${XRAY_ORIGIN_KEY}${NC}" ;;
                    2) _core_set_xray_origin_key "off" && echo -e " ${YELLOW}Проверка X-Origin-Key отключена.${NC}" ;;
                esac
                read -r -p " Нажмите Enter..."
                ;;
            4)
                echo -e "\n${CYAN}=== Памятка настройки Yandex Cloud CDN / Selectel CDN ===${NC}"
                echo -e " 1. Источник (Origin):     ${GREEN}https://${XRAY_DOMAIN}:443${NC}"
                echo -e " 2. CDN-домен (CNAME):     ${GREEN}${XRAY_CDN_DOMAIN:-<укажите в п.2>}${NC}"
                echo -e " 3. Заголовок Host к orig: ${GREEN}${XRAY_CDN_DOMAIN:-${XRAY_DOMAIN}}${NC}"
                echo -e " 4. Путь правила (Path):   ${GREEN}${XRAY_CDN_PATH:-/api/v2/edge-*}/*${NC}"
                echo -e " 5. Кэширование на пути:   ${YELLOW}ОТКЛЮЧИТЬ (Cache TTL = 0, no-store)${NC}"
                echo -e " 6. Сжатие gzip/brotli:    ${YELLOW}ОТКЛЮЧИТЬ на пути туннеля${NC}"
                if [ -n "${XRAY_ORIGIN_KEY:-}" ]; then
                    echo -e " 7. Заголовок к источнику: ${GREEN}X-Origin-Key: ${XRAY_ORIGIN_KEY}${NC}"
                else
                    echo -e " 7. Защита от прямого скана: включите X-Origin-Key (п.3)"
                fi
                echo -e "${CYAN}=========================================================${NC}"
                read -r -p " Нажмите Enter..."
                ;;
            5)
                echo " 1. packet-up (максимально бронебойный, по умолчанию)"
                echo " 2. auto (автовыбор Xray)"
                echo " 3. stream-up (потоковый)"
                local m_ch
                read -r -p " Выбор (1-3): " m_ch
                case "$m_ch" in
                    1) XRAY_MODE="packet-up" ;;
                    2) XRAY_MODE="auto" ;;
                    3) XRAY_MODE="stream-up" ;;
                    *) continue ;;
                esac
                save_settings
                rebuild_client_subscriptions >/dev/null 2>&1 || true
                echo -e " ${GREEN}Режим Direct: ${XRAY_MODE}. Подписки обновлены.${NC}"
                sleep 1
                ;;
            6)
                if [ "${XRAY_XMUX:-on}" = "on" ]; then XRAY_XMUX="off"; else XRAY_XMUX="on"; fi
                save_settings
                rebuild_client_subscriptions >/dev/null 2>&1 || true
                echo -e " ${GREEN}xmux: ${XRAY_XMUX}. Подписки обновлены.${NC}"
                sleep 1
                ;;
            7)
                _core_rotate_xray_paths && echo -e " ${GREEN}Пути обновлены: Direct=${XRAY_PATH}${XRAY_CDN_PATH:+ | CDN=${XRAY_CDN_PATH}}${NC}"
                read -r -p " Нажмите Enter..."
                ;;
            8)
                deploy_xray_decoys
                deploy_nginx_decoy "preserve" >/dev/null 2>&1 || true
                echo -e " ${GREEN}Заглушки субдоменов XHTTP перегенерированы!${NC}"
                sleep 1
                ;;
            9)
                if rebuild_xray_config && _xray_restart_and_verify; then
                    echo -e " ${GREEN}Xray перезапущен!${NC}"
                else
                    echo -e " ${RED}Ошибка запуска Xray! Проверьте journalctl -u angum-xray -n 30${NC}"
                fi
                sleep 1
                ;;
            10)
                if ensure_xray_bin "1" && [ -f "$XRAY_CONF" ] && rebuild_xray_config; then
                    _xray_restart_and_verify || echo -e " ${RED}Ошибка запуска Xray после обновления!${NC}"
                fi
                read -r -p " Нажмите Enter..."
                ;;
            11)
                local del_c
                read -r -p " Удалить Xray (XHTTP)? NaiveProxy и AWG останутся нетронутыми (y/N): " del_c
                if [[ "$del_c" =~ ^[yY]$ ]]; then
                    _core_uninstall_xray && echo -e " ${GREEN}Xray (XHTTP) удалён.${NC}"
                    read -r -p " Нажмите Enter..."
                    return
                fi
                ;;
            0) return ;;
        esac
    done
}
