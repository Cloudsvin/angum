#!/bin/bash
# Angum — External Tunnels (Opera, Psiphon, WARP, ExtWG 1/2 & RTT/Stats)

_get_active_tunnels() {
    local op=0 psi=0 warp=0 pr1=0 pr2=0
    systemctl is-active --quiet angum-opera.service 2>/dev/null && op=1
    systemctl is-active --quiet angum-psiphon.service 2>/dev/null && psi=1
    [ "${WARP_ENABLED:-off}" = "on" ] && [ -s "$WARP_CONF" ] && warp=1
    ip link show extwg1 >/dev/null 2>&1 && pr1=1
    ip link show extwg2 >/dev/null 2>&1 && pr2=1
    echo "${op}|${psi}|${warp}|${pr1}|${pr2}"
}

_opera_curl_arg() {
    local op_mode="http"
    [ -f "$OPERA_CONF" ] && op_mode=$(grep "^OPERA_MODE=" "$OPERA_CONF" 2>/dev/null | cut -d'=' -f2 | tr -d ' \t\r\n')
    if [ "$op_mode" = "socks5" ]; then
        echo "--socks5-hostname 127.0.0.1:18080"
    else
        echo "-x http://127.0.0.1:18080"
    fi
}

ensure_wg_render_helper() {
    local helper="$WORKDIR/render_wg.sh"
    mkdir -p "$WORKDIR" && chmod 700 "$WORKDIR"
    if [ -x "$helper" ] && grep -q "mangle_postrouting" "$helper" 2>/dev/null; then
        return 0
    fi

    write_atomic "$helper" 700 << 'EOF'
#!/bin/bash
src_cfg="$1"
dst_cfg="$2"
tbl_id="${3:-112}"
prio_oif="${4:-995}"
prio_fwm="${5:-996}"
nft_tbl="${6:-angum_extwg1_nat}"

[ -f "$src_cfg" ] || exit 1
mkdir -p "$(dirname "$dst_cfg")"
tmp_dst="${dst_cfg}.tmp.$$"

gawk -v tbl="$tbl_id" -v p_oif="$prio_oif" -v p_fwm="$prio_fwm" -v ntbl="$nft_tbl" '
BEGIN { IGNORECASE = 1 }
/^[[:space:]]*(PostUp|PreUp|PostDown|PreDown|DNS|Table|PersistentKeepalive)/ { next }
/^[[:space:]]*Address/ {
    sub(/^[[:space:]]*Address[[:space:]]*=[[:space:]]*/, "", $0)
    split($0, addrs, ",")
    v4_addr = ""
    for (i in addrs) {
        gsub(/[ \t\r\n]/, "", addrs[i])
        if (addrs[i] ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/) {
            v4_addr = addrs[i]
            break
        }
    }
    if (v4_addr != "") print "Address = " v4_addr
    next
}
/^[[:space:]]*AllowedIPs/ { print "AllowedIPs = 0.0.0.0/0"; next }
/^[[:space:]]*\[Interface\]/ {
    print "[Interface]"
    print "Table = " tbl
    print "PostUp = sysctl -w net.ipv4.conf.%i.rp_filter=2 >/dev/null 2>&1 || true"
    print "PostUp = bash -c \"while ip rule del oif %i table " tbl " 2>/dev/null; do :; done; while ip rule del fwmark " tbl " table " tbl " 2>/dev/null; do :; done\""
    print "PostUp = ip rule add oif %i table " tbl " prio " p_oif
    print "PostUp = ip rule add fwmark " tbl " table " tbl " prio " p_fwm
    print "PostUp = nft \"delete table ip " ntbl "\" 2>/dev/null || true"
    print "PostUp = nft \"add table ip " ntbl "\""
    print "PostUp = nft \"add chain ip " ntbl " mangle_postrouting { type filter hook postrouting priority mangle; policy accept; }\""
    print "PostUp = nft \"add rule ip " ntbl " mangle_postrouting oifname %i tcp flags syn / syn,rst tcp option maxseg size set rt mtu\""
    print "PostUp = nft \"add chain ip " ntbl " postrouting { type nat hook postrouting priority 100; policy accept; }\""
    print "PostUp = nft \"add rule ip " ntbl " postrouting oifname %i masquerade\""
    print "PreDown = nft \"delete table ip " ntbl "\" 2>/dev/null || true"
    print "PreDown = bash -c \"while ip rule del oif %i table " tbl " 2>/dev/null; do :; done; while ip rule del fwmark " tbl " table " tbl " 2>/dev/null; do :; done\""
    next
}
/^[[:space:]]*\[Peer\]/ { print "[Peer]"; print "PersistentKeepalive = 25"; next }
{ print $0 }
' "$src_cfg" > "$tmp_dst" || { rm -f "$tmp_dst"; exit 1; }

chmod 600 "$tmp_dst"
mv -f "$tmp_dst" "$dst_cfg"
EOF
}

render_ext_wg_conf() {
    ensure_wg_render_helper
    "$WORKDIR/render_wg.sh" "$@"
}

cleanup_routing_rules() {
    local mode="${1:-all}" # sb | extwg | extwg1 | extwg2 | all
    if [[ "$mode" == "sb" || "$mode" == "all" ]]; then
        while ip rule del fwmark 111 table 111 2>/dev/null; do :; done
        while ip rule del oif sb0 table 111 2>/dev/null; do :; done
        while ip rule del from 198.18.0.1 table 111 2>/dev/null; do :; done
        while ip rule del from all table main suppress_prefixlength 0 2>/dev/null; do :; done
        ip route flush table 111 2>/dev/null || true
        nft delete table ip angum_singbox 2>/dev/null || true
    fi
    if [[ "$mode" == "extwg" || "$mode" == "extwg1" || "$mode" == "all" ]]; then
        while ip rule del oif extwg1 table 112 2>/dev/null; do :; done
        while ip rule del oif extwg1 table 111 2>/dev/null; do :; done
        while ip rule del fwmark 112 table 112 2>/dev/null; do :; done
        ip route flush table 112 2>/dev/null || true
        nft delete table ip angum_extwg1_nat 2>/dev/null || true
        nft delete table ip angum_extwg1 2>/dev/null || true
    fi
    if [[ "$mode" == "extwg" || "$mode" == "extwg2" || "$mode" == "all" ]]; then
        while ip rule del oif extwg2 table 114 2>/dev/null; do :; done
        while ip rule del oif extwg2 table 111 2>/dev/null; do :; done
        while ip rule del fwmark 114 table 114 2>/dev/null; do :; done
        ip route flush table 114 2>/dev/null || true
        nft delete table ip angum_extwg2_nat 2>/dev/null || true
    fi
    if [[ "$mode" == "extwg" || "$mode" == "all" ]]; then
        ip link delete wgprobe 2>/dev/null || true
        while ip rule del oif wgprobe table 113 2>/dev/null; do :; done
        while ip rule del fwmark 113 table 113 2>/dev/null; do :; done
        ip route flush table 113 2>/dev/null || true
        nft delete table ip angum_probe_nat 2>/dev/null || true
        rm -f "$CONF_DIR/wgprobe.conf" 2>/dev/null || true
    fi
}

get_all_tunnels_traffic() {
    ensure_tunnel_stats_nft
    local nft_dump rx1=0 tx1=0 rx2=0 tx2=0
    nft_dump=$(nft list table ip angum_tunnel_stats 2>/dev/null || true)
    [ -r /sys/class/net/extwg1/statistics/rx_bytes ]  && rx1=$(< /sys/class/net/extwg1/statistics/rx_bytes)
    [ -r /sys/class/net/extwg1/statistics/tx_bytes ]  && tx1=$(< /sys/class/net/extwg1/statistics/tx_bytes)
    [ -r /sys/class/net/extwg2/statistics/rx_bytes ] && rx2=$(< /sys/class/net/extwg2/statistics/rx_bytes)
    [ -r /sys/class/net/extwg2/statistics/tx_bytes ] && tx2=$(< /sys/class/net/extwg2/statistics/tx_bytes)

    awk -v rx1="${rx1:-0}" -v tx1="${tx1:-0}" -v rx2="${rx2:-0}" -v tx2="${tx2:-0}" '
        function fmt(b) {
            if (b < 1024) return sprintf("%d B", b)
            if (b < 1048576) return sprintf("%.2f KiB", b/1024)
            if (b < 1073741824) return sprintf("%.2f MiB", b/1048576)
            if (b < 1099511627776) return sprintf("%.2f GiB", b/1073741824)
            return sprintf("%.2f TiB", b/1099511627776)
        }
        function row(dl, ul) {
            return sprintf("↓ %s | ↑ %s | ↑↓ %s", fmt(dl), fmt(ul), fmt(dl+ul))
        }
        /^[[:space:]]*counter (opera_dl|opera_ul|psiphon_dl|psiphon_ul|warp_dl|warp_ul)[[:space:]]*\{/ { cur=$2 }
        cur != "" && /bytes/ {
            for (i=1; i<=NF; i++) if ($i == "bytes") { c[cur] = $(i+1) + 0; break }
            cur = ""
        }
        END {
            print row(c["opera_dl"]+0, c["opera_ul"]+0) "#" \
                  row(c["psiphon_dl"]+0, c["psiphon_ul"]+0) "#" \
                  row(c["warp_dl"]+0, c["warp_ul"]+0) "#" \
                  row(rx1+0, tx1+0) "#" \
                  row(rx2+0, tx2+0)
        }
    ' <<< "$nft_dump"
}

ensure_tunnel_stats_nft() {
    local helper="$WORKDIR/tunnel_stats_nft.sh"
    mkdir -p "$WORKDIR" && chmod 700 "$WORKDIR"
    if [ ! -x "$helper" ] || ! grep -q "counter warp_dl" "$helper" 2>/dev/null; then
        write_atomic "$helper" 700 << 'EOF'
#!/bin/bash
WARP_CONF="/opt/angum/warp.json"
w_ip="" w_port=""
if [ -s "$WARP_CONF" ]; then
    read -r w_ip w_port <<< "$(awk '
        /"endpoint_ip"/   { if (match($0, /[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/)) ip = substr($0, RSTART, RLENGTH) }
        /"endpoint_port"/ { if (match($0, /:[[:space:]]*([0-9]+)/)) { s = substr($0, RSTART, RLENGTH); gsub(/[^0-9]/, "", s); port = s } }
        END { if (ip != "" && port != "") print ip, port }
    ' "$WARP_CONF" 2>/dev/null || true)"
fi

cur_tbl=$(nft list table ip angum_tunnel_stats 2>/dev/null || true)
if [ -z "$cur_tbl" ] || ! echo "$cur_tbl" | grep -q "counter warp_dl"; then
    nft delete table ip angum_tunnel_stats 2>/dev/null || true
    nft -f - << 'NFT_EOF' 2>/dev/null || true
table ip angum_tunnel_stats {
    counter opera_dl {}
    counter opera_ul {}
    counter psiphon_dl {}
    counter psiphon_ul {}
    counter warp_dl {}
    counter warp_ul {}
    chain lo_traffic {
        type filter hook output priority -150; policy accept;
        oifname != "lo" accept
        tcp sport 18080 counter name "opera_dl"
        tcp dport 18080 counter name "opera_ul"
        tcp sport 1081 counter name "psiphon_dl"
        tcp dport 1081 counter name "psiphon_ul"
    }
    chain warp_out {
        type filter hook output priority -150; policy accept;
    }
    chain warp_in {
        type filter hook input priority -150; policy accept;
    }
}
NFT_EOF
    cur_tbl=$(nft list table ip angum_tunnel_stats 2>/dev/null || true)
fi

if [[ "$w_ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ && "$w_port" =~ ^[0-9]+$ ]]; then
    if ! echo "$cur_tbl" | grep -qE "ip daddr ${w_ip} udp dport ${w_port}[[:space:]]"; then
        nft -f - << NFT_W_EOF 2>/dev/null || true
flush chain ip angum_tunnel_stats warp_out
flush chain ip angum_tunnel_stats warp_in
add rule ip angum_tunnel_stats warp_out oifname != "lo" ip daddr $w_ip udp dport $w_port counter name "warp_ul"
add rule ip angum_tunnel_stats warp_in iifname != "lo" ip saddr $w_ip udp sport $w_port counter name "warp_dl"
NFT_W_EOF
    fi
elif echo "$cur_tbl" | grep -q 'counter name "warp_ul"'; then
    nft -f - << 'NFT_W_CLR' 2>/dev/null || true
flush chain ip angum_tunnel_stats warp_out
flush chain ip angum_tunnel_stats warp_in
NFT_W_CLR
fi
EOF
    fi
    "$helper"
}

ensure_warpscout_bin() {
    local force="${1:-0}"
    mkdir -p "$WORKDIR" && chmod 700 "$WORKDIR"

    if [ -x "$WARPSCOUT_BIN" ] && [ "$force" != "1" ]; then
        return 0
    fi

    local arch ws_arch
    arch=$(uname -m)
    case "$arch" in
        x86_64) ws_arch="amd64" ;;
        aarch64|arm64) ws_arch="arm64" ;;
        *)
            echo -e " ${RED}Ошибка: Архитектура $arch не поддерживается warpscout.${NC}"
            return 1
            ;;
    esac

    echo -e " ${CYAN}Загрузка Warpscout (vernette/warpscout | $ws_arch)...${NC}"
    local release_json
    release_json=$(curl -fsSL --connect-timeout 10 --max-time 20 \
        "https://api.github.com/repos/vernette/warpscout/releases/latest" 2>/dev/null || true)

    if [ -z "$release_json" ]; then
        if [ -x "$WARPSCOUT_BIN" ]; then
            echo -e " ${YELLOW}Не удалось проверить релиз warpscout на GitHub — используется локальный бинарник.${NC}"
            return 0
        fi
        echo -e " ${RED}Ошибка получения релиза vernette/warpscout с GitHub API!${NC}"
        return 1
    fi

    local parse_out tag_name asset_name dl_url
    parse_out=$(python3 -c '
import sys, json
arch = sys.argv[1]
rel = json.loads(sys.stdin.read())
tag = rel.get("tag_name", "")
chosen_url, chosen_name = "", ""
for a in rel.get("assets", []):
    name = a.get("name", "").lower()
    url = a.get("browser_download_url", "")
    if "linux" in name and arch in name and "android" not in name and name.endswith(".tar.gz"):
        chosen_url, chosen_name = url, a.get("name", "")
        break
print(f"{tag}|{chosen_name}|{chosen_url}")
' "$ws_arch" <<< "$release_json" 2>/dev/null)

    IFS='|' read -r tag_name asset_name dl_url <<< "$parse_out"
    if [ -z "$dl_url" ]; then
        echo -e " ${RED}Ошибка: не найден релиз warpscout для linux_${ws_arch}!${NC}"
        return 1
    fi

    local tmp_dir tmp_bin found_bin
    tmp_dir=$(mktemp -d "$SESSION_TMP/warpscout.XXXXXX") || return 1
    tmp_bin="${WARPSCOUT_BIN}.tmp.$$"

    if ! curl -fsSL --connect-timeout 10 --max-time 90 "$dl_url" -o "$tmp_dir/warpscout.tar.gz"; then
        echo -e " ${RED}Ошибка загрузки $asset_name ($dl_url)!${NC}"
        rm -rf "$tmp_dir"
        return 1
    fi
    local ws_sha_url
    ws_sha_url=$(python3 -c 'import sys,json; rel=json.loads(sys.stdin.read()); print(next((a["browser_download_url"] for a in rel.get("assets",[]) if "checksum" in a.get("name","").lower() or a.get("name","").lower().endswith(".sha256")), ""))' <<< "$release_json" 2>/dev/null || true)
    if [ -n "$ws_sha_url" ] && curl -fsSL --connect-timeout 6 --max-time 15 "$ws_sha_url" -o "$tmp_dir/checksums.txt" 2>/dev/null; then
        local exp_ws act_ws
        exp_ws=$(awk -v f="$asset_name" '$2 == f || $2 == ("*" f) {print $1; exit}' "$tmp_dir/checksums.txt")
        if [ -n "$exp_ws" ]; then
            act_ws=$(sha256sum "$tmp_dir/warpscout.tar.gz" | awk '{print $1}')
            if [ "$act_ws" != "$exp_ws" ]; then
                echo -e " ${RED}[SECURITY] SHA-256 checksum mismatch for ${asset_name}!${NC}"
                rm -rf "$tmp_dir"
                return 1
            fi
        fi
    fi

    if ! tar -xzf "$tmp_dir/warpscout.tar.gz" -C "$tmp_dir" 2>/dev/null; then
        echo -e " ${RED}Ошибка распаковки архива $asset_name!${NC}"
        rm -rf "$tmp_dir"
        return 1
    fi

    found_bin=$(find "$tmp_dir" -type f -name "warpscout" | head -n 1)
    if [ -z "$found_bin" ]; then
        echo -e " ${RED}Бинарник Warpscout не найден в архиве!${NC}"
        rm -rf "$tmp_dir"
        return 1
    fi

    cp -f "$found_bin" "$tmp_bin"
    rm -rf "$tmp_dir"
    chmod 700 "$tmp_bin"

    if ! "$tmp_bin" version >/dev/null 2>&1; then
        echo -e " ${RED}Ошибка: скачанный бинарник Warpscout поврежден или не запускается!${NC}"
        rm -f "$tmp_bin"
        return 1
    fi

    mv -f "$tmp_bin" "$WARPSCOUT_BIN"
    [ -n "$tag_name" ] && set_resource_version "WARPSCOUT_VER" "$tag_name"
    echo -e " ${GREEN}Бинарник Warpscout (${tag_name:-OK}) успешно установлен!${NC}"
    return 0
}

_probe_warp_endpoint() {
    local warp_json="$1"
    local fresh_reg="${2:-0}"
    [ -s "$warp_json" ] || return 0
    ensure_warpscout_bin "0" >/dev/null 2>&1 || return 0

    mkdir -p "$WORKDIR/warp" && chmod 700 "$WORKDIR/warp"

    if [ ! -s "$WARPSCOUT_ACC" ]; then
        python3 - "$warp_json" "$WARPSCOUT_ACC" << 'PY_SYNC_ACC' 2>/dev/null || true
import sys, os, json
with open(sys.argv[1], "r", encoding="utf-8") as f:
    d = json.load(f)
if d.get("private_key") and d.get("peer_public_key"):
    acc = {
        "id": d.get("account_id", ""),
        "token": d.get("token", ""),
        "private_key": d.get("private_key", ""),
        "peer_public_key": d.get("peer_public_key", ""),
        "ipv4": str(d.get("address_v4", "172.16.0.2")).split("/")[0],
    }
    tmp = f"{sys.argv[2]}.tmp.{os.getpid()}"
    with open(tmp, "w", encoding="utf-8") as wf:
        json.dump(acc, wf, indent=2)
    os.chmod(tmp, 0o600)
    os.replace(tmp, sys.argv[2])
PY_SYNC_ACC
    fi

    [ "$fresh_reg" = "1" ] && sleep 2
    echo -e " ${CYAN}Сканирование подсетей Cloudflare WARP через warpscout...${NC}" >&2

    local best_ep="" scan_err=""
    local err_file="$SESSION_TMP/ws-scan.$$.err"
    best_ep=$("$WARPSCOUT_BIN" scan \
        -a "$WARPSCOUT_ACC" \
        -p wg \
        -P \
        -sweep-ports open \
        -ping-target 8.8.4.4 \
        -exclude-node DME,SVO,LED \
        -n 3 \
        -t 2 \
        -no-report \
        -best 2>"$err_file" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+:[0-9]+' | head -n 1 || true)

    [ -s "$err_file" ] && scan_err=$(tail -n 2 "$err_file" | tr '\n' ' ')
    rm -f "$err_file"

    if [[ "$best_ep" =~ ^([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+):([0-9]+)$ ]]; then
        local b_ip="${BASH_REMATCH[1]}"
        local b_port="${BASH_REMATCH[2]}"
        python3 - "$warp_json" "$b_ip" "$b_port" << 'PY_SAVE_EP'
import sys, os, json
p, ip, port = sys.argv[1], sys.argv[2], int(sys.argv[3])
with open(p, "r", encoding="utf-8") as f:
    d = json.load(f)
d["endpoint_ip"] = ip
d["endpoint_port"] = port
tmp = f"{p}.tmp.{os.getpid()}"
with open(tmp, "w", encoding="utf-8") as f:
    json.dump(d, f, indent=2, ensure_ascii=False)
os.chmod(tmp, 0o600)
os.replace(tmp, p)
PY_SAVE_EP
        echo "OK|${b_ip}:${b_port}"
    else
        echo "FAIL|${scan_err:-нет доступных узлов WARP до 8.8.4.4}"
    fi
}

ensure_warp_config() {
    local force="${1:-0}"
    mkdir -p "$WORKDIR/warp" && chmod 700 "$WORKDIR" "$WORKDIR/warp"

    if [ "$force" != "1" ] && [ -s "$WARP_CONF" ]; then
        if python3 - "$WARP_CONF" << 'PY_CHK' >/dev/null 2>&1
import sys, json
with open(sys.argv[1], "r", encoding="utf-8") as f:
    d = json.load(f)
assert d.get("private_key") and d.get("address_v4") and d.get("peer_public_key")
assert d.get("endpoint_ip") and d.get("endpoint_port") and isinstance(d.get("reserved"), list) and len(d["reserved"]) == 3
PY_CHK
        then
            return 0
        fi
    fi

    ensure_warpscout_bin "0" || return 1

    echo -e " ${CYAN}Регистрация аккаунта WARP через Warpscout...${NC}"
    local reg_args=(-a "$WARPSCOUT_ACC")
    [ "$force" = "1" ] && reg_args+=(-fresh)

    local reg_out=""
    if ! reg_out=$("$WARPSCOUT_BIN" register "${reg_args[@]}" 2>&1); then
        echo -e " ${RED}Ошибка warpscout register:${NC} ${YELLOW}${reg_out}${NC}"
        return 1
    fi

    if [ ! -s "$WARPSCOUT_ACC" ]; then
        echo -e " ${RED}Ошибка: warpscout не создал $WARPSCOUT_ACC!${NC}"
        return 1
    fi
    chmod 600 "$WARPSCOUT_ACC"

    if python3 - "$WARPSCOUT_ACC" "$WARP_CONF" << 'PY_EOF'
import sys, os, json, base64, datetime, urllib.request

acc_path, out_path = sys.argv[1:3]
with open(acc_path, "r", encoding="utf-8") as f:
    acc = json.load(f)

priv_key = acc.get("private_key", "")
peer_pub = acc.get("peer_public_key", "")
addr_v4 = str(acc.get("ipv4") or "172.16.0.2").strip()
if "/" not in addr_v4:
    addr_v4 += "/32"

device_id = acc.get("id", "")
access_token = acc.get("token", "")

if not priv_key or not peer_pub:
    sys.stderr.write("Incomplete warpscout-account.json\n")
    sys.exit(1)

reserved = [0, 0, 0]
cid = acc.get("client_id", "")
if isinstance(acc.get("reserved"), list) and len(acc["reserved"]) == 3:
    reserved = [int(x) for x in acc["reserved"]]
elif cid:
    try:
        raw_cid = base64.b64decode(cid + "=" * ((4 - len(cid) % 4) % 4))
        if len(raw_cid) >= 3:
            reserved = [raw_cid[0], raw_cid[1], raw_cid[2]]
    except Exception:
        pass
elif device_id and access_token:
    headers = {
        "Authorization": f"Bearer {access_token}",
        "User-Agent": "okhttp/3.12.1",
        "CF-Client-Version": "a-6.30-3596",
        "Accept": "application/json"
    }
    for api_ver in ("v0a5641", "v0a4005", "v0a2158"):
        try:
            req = urllib.request.Request(
                f"https://api.cloudflareclient.com/{api_ver}/reg/{device_id}",
                headers=headers,
                method="GET"
            )
            with urllib.request.urlopen(req, timeout=8) as resp:
                info = json.loads(resp.read().decode("utf-8"))
            c_id = info.get("config", {}).get("client_id", "")
            if c_id:
                raw_cid = base64.b64decode(c_id + "=" * ((4 - len(c_id) % 4) % 4))
                if len(raw_cid) >= 3:
                    reserved = [raw_cid[0], raw_cid[1], raw_cid[2]]
                    break
        except Exception:
            continue

warp_obj = {
    "source": "warpscout",
    "account_id": device_id,
    "token": access_token,
    "private_key": priv_key,
    "address_v4": addr_v4,
    "peer_public_key": peer_pub,
    "endpoint_ip": "188.114.97.1",
    "endpoint_port": 2408,
    "reserved": reserved,
    "created_at": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z")
}

tmp_p = f"{out_path}.tmp.{os.getpid()}"
with open(tmp_p, "w", encoding="utf-8") as f:
    json.dump(warp_obj, f, indent=2, ensure_ascii=False)
os.chmod(tmp_p, 0o600)
os.replace(tmp_p, out_path)
PY_EOF
    then
        local p_res p_err
        p_res=$(_probe_warp_endpoint "$WARP_CONF" "1" | tail -n 1)
        if [[ "$p_res" == OK\|* ]]; then
            echo -e " ${GREEN}Профиль WARP создан и проверен (${YELLOW}${p_res#OK|}${GREEN})!${NC}"
        else
            p_err="${p_res#FAIL|}"
            echo -e " ${YELLOW}Профиль WARP создан, но рабочий узел до 8.8.4.4 не найден.${NC}"
            [ -n "$p_err" ] && echo -e " ${YELLOW}Детали: ${p_err}${NC}"
            echo -e " ${YELLOW}Сохранен базовый Endpoint 188.114.97.1:2408 — проверьте пинг в Конструкторе.${NC}"
        fi
        return 0
    else
        echo -e " ${RED}Ошибка обработки $WARPSCOUT_ACC!${NC}"
        return 1
    fi
}

_warp_measure_rtt_ms() {
    local out="" code="" t_s=""
    out=$(curl -fsS --socks5-hostname 127.0.0.1:10882 --connect-timeout 3 --max-time 6 -o /dev/null -w '%{http_code} %{time_starttransfer}' "http://www.gstatic.com/generate_204" 2>/dev/null || true)
    code=$(echo "$out" | awk '{print $1}')
    t_s=$(echo "$out" | awk '{print $2}')
    if [[ "$code" =~ ^(200|204|301|302)$ ]] && [ -n "$t_s" ]; then
        awk -v t="$t_s" 'BEGIN { printf "%d", t * 1000 }' 2>/dev/null || echo ""
    fi
}

install_warp_tunnel() {
    local force="${1:-0}"
    load_settings 2>/dev/null || true

    local old_ep="" old_acc=""
    if [ -s "$WARP_CONF" ]; then
        old_ep=$(python3 -c 'import sys,json; d=json.load(open(sys.argv[1])); print(d.get("endpoint_ip",""), d.get("endpoint_port",""), sep=":")' "$WARP_CONF" 2>/dev/null || true)
        old_acc=$(python3 -c 'import sys,json; d=json.load(open(sys.argv[1])); print(str(d.get("account_id",""))[:12])' "$WARP_CONF" 2>/dev/null || true)
    fi

    ensure_singbox_bin "0" || return 1
    ensure_warp_config "$force" || return 1

    WARP_ENABLED="on"
    save_settings
    _auto_update_sb_mode_on_tunnel_add "warp"
    reload_active_singbox

    local ep_str="" new_acc="" rtt_ms="" exit_ip_w=""
    ep_str=$(python3 -c 'import sys,json; d=json.load(open(sys.argv[1])); print(d.get("endpoint_ip",""), d.get("endpoint_port",""), sep=":")' "$WARP_CONF" 2>/dev/null || echo "188.114.97.1:2408")
    new_acc=$(python3 -c 'import sys,json; d=json.load(open(sys.argv[1])); print(str(d.get("account_id",""))[:12])' "$WARP_CONF" 2>/dev/null || true)
    sleep 1
    rtt_ms=$(_warp_measure_rtt_ms)
    exit_ip_w=$(curl -fsS --socks5-hostname 127.0.0.1:10882 --connect-timeout 3 --max-time 5 "https://api.ipify.org" 2>/dev/null || true)

    local log_msg="WARP $([ "$force" = "1" ] && echo "recreate" || echo "enable"): endpoint=${old_ep:+$old_ep -> }${ep_str}${new_acc:+ acc=${new_acc}}${rtt_ms:+ rtt=${rtt_ms}ms}${exit_ip_w:+ ip=${exit_ip_w}}"
    logger -t angum-warp "$log_msg" 2>/dev/null || true
    echo "$log_msg" >> "$LOG_FILE" 2>/dev/null || true
    printf '%s\n' "OK|${ep_str}|${old_ep}|${rtt_ms}|${exit_ip_w}|${new_acc}" > /run/angum-warp-last.txt 2>/dev/null || true

    if [ "$force" = "1" ]; then
        echo -e " ${GREEN}Аккаунт WARP перегенерирован!${NC}"
    else
        echo -e " ${GREEN}Туннель WARP активирован в Sing-box!${NC}"
    fi
    echo -e " Endpoint: ${YELLOW}${ep_str}${NC}${rtt_ms:+ | RTT: ${GREEN}${rtt_ms} мс${NC}}"
    [ -n "$exit_ip_w" ] && echo -e " Выходной IP WARP: ${GREEN}${exit_ip_w}${NC}"
    return 0
}

reprobe_warp_endpoint() {
    if [ ! -s "$WARP_CONF" ]; then
        echo -e " ${YELLOW}Профиль WARP не найден — выполняется настройка...${NC}"
        install_warp_tunnel "0"
        return $?
    fi

    local old_ep=""
    old_ep=$(python3 -c 'import sys,json; d=json.load(open(sys.argv[1])); print(d.get("endpoint_ip",""), d.get("endpoint_port",""), sep=":")' "$WARP_CONF" 2>/dev/null || true)

    local p_res p_err
    p_res=$(_probe_warp_endpoint "$WARP_CONF" "0" | tail -n 1)
    if [[ "$p_res" == OK\|* ]]; then
        local new_ep="${p_res#OK|}"
        reload_active_singbox
        sleep 1
        local rtt_ms="" exit_ip_w=""
        rtt_ms=$(_warp_measure_rtt_ms)
        exit_ip_w=$(curl -fsS --socks5-hostname 127.0.0.1:10882 --connect-timeout 3 --max-time 5 "https://api.ipify.org" 2>/dev/null || true)
        local log_msg="WARP reprobe OK: ${old_ep:+$old_ep -> }${new_ep}${rtt_ms:+ rtt=${rtt_ms}ms}${exit_ip_w:+ ip=${exit_ip_w}}"
        logger -t angum-warp "$log_msg" 2>/dev/null || true
        echo "$log_msg" >> "$LOG_FILE" 2>/dev/null || true
        printf '%s\n' "OK|${new_ep}|${old_ep}|${rtt_ms}|${exit_ip_w}|" > /run/angum-warp-last.txt 2>/dev/null || true
        echo -e " ${GREEN}Подобран Endpoint WARP: ${YELLOW}${new_ep}${NC}${rtt_ms:+ (${rtt_ms} мс)}"
        [ -n "$exit_ip_w" ] && echo -e " Выходной IP WARP: ${GREEN}${exit_ip_w}${NC}"
        return 0
    else
        p_err="${p_res#FAIL|}"
        local log_msg="WARP reprobe FAIL: ${p_err:-no better endpoint} (kept ${old_ep})"
        logger -t angum-warp "$log_msg" 2>/dev/null || true
        echo "$log_msg" >> "$LOG_FILE" 2>/dev/null || true
        printf '%s\n' "FAIL|${old_ep}|${old_ep}|||${p_err}" > /run/angum-warp-last.txt 2>/dev/null || true
        echo -e " ${YELLOW}Лучший узел не найден${p_err:+ (${p_err})}.${NC}"
        echo -e " Текущий Endpoint сохранён: ${YELLOW}${old_ep}${NC}"
        return 1
    fi
}

auto_reprobe_warp_endpoint() {
    local prev_rtt="${1:-0}"
    load_settings 2>/dev/null || true
    [ "${WARP_ENABLED:-off}" = "on" ] && [ -s "$WARP_CONF" ] || return 1

    local old_ep=""
    old_ep=$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(f"{d.get(\"endpoint_ip\",\"\")}:{d.get(\"endpoint_port\",2408)}")' "$WARP_CONF" 2>/dev/null || true)

    local tmp_warp="${SESSION_TMP:-/tmp}/warp-reprobe.$$.json"
    cp -f "$WARP_CONF" "$tmp_warp" && chmod 600 "$tmp_warp"
    local p_res=""
    p_res=$(_probe_warp_endpoint "$tmp_warp" "0" 2>/dev/null | tail -n 1 || true)
    if [[ "$p_res" != OK\|* ]]; then
        rm -f "$tmp_warp"
        logger -t angum-watchdog "WARP auto-reprobe: no better endpoint found (${p_res#FAIL|})" 2>/dev/null || true
        return 1
    fi

    local new_ep="${p_res#OK|}"
    if [ -n "$old_ep" ] && [ "$new_ep" = "$old_ep" ]; then
        rm -f "$tmp_warp"
        logger -t angum-watchdog "WARP auto-reprobe: best endpoint unchanged (${new_ep}), skipping sing-box restart" 2>/dev/null || true
        return 0
    fi

    mv -f "$tmp_warp" "$WARP_CONF"
    chmod 600 "$WARP_CONF"
    reload_active_singbox >/dev/null 2>&1 || true
    sleep 2

    local new_rtt="?"
    new_rtt=$(LC_ALL=C curl -s --socks5 127.0.0.1:10882 -o /dev/null -w "%{http_code} %{time_starttransfer}" --connect-timeout 5 --max-time 7 "http://1.1.1.1/cdn-cgi/trace" 2>/dev/null | LC_ALL=C awk '$1 ~ /^[0-9]+$/ && ($1 + 0) >= 200 && ($1 + 0) < 400 {printf "%.0f", $2 * 1000}')
    [ -z "$new_rtt" ] && new_rtt="?"

    logger -t angum-watchdog "WARP auto-reprobe: switched endpoint ${old_ep} -> ${new_ep} (RTT: ${prev_rtt}ms -> ${new_rtt}ms)" 2>/dev/null || true
    _angum_emit_event "warp_reprobed" "${new_ep}" "${old_ep}|${prev_rtt}|${new_rtt}"
    return 0
}

_probe_live_wg_iface() {
    local iface="$1"
    ip link show "$iface" >/dev/null 2>&1 || { echo "FAIL|Интерфейс не поднят"; return 1; }

    local rtt="" hs_ts=0 now_ts
    rtt=$(LC_ALL=C ping -c 1 -W 2 -I "$iface" 8.8.4.4 2>/dev/null | LC_ALL=C awk -F'time=' '/time=/ {split($2,a," "); printf "%.0f", a[1]}')
    if [ -z "$rtt" ]; then
        rtt=$(LC_ALL=C curl -s --interface "$iface" -o /dev/null -w "%{http_code} %{time_starttransfer}" --connect-timeout 2 --max-time 3 "http://www.gstatic.com/generate_204" 2>/dev/null | LC_ALL=C awk '$1 ~ /^[0-9]+$/ && ($1 + 0) >= 200 && ($1 + 0) < 400 {printf "%.0f", $2 * 1000}')
    fi
    hs_ts=$(awg show "$iface" latest-handshakes 2>/dev/null | awk '{print $2}' | head -n 1)
    now_ts=$(date +%s)
    if [ -n "$rtt" ] && [[ "$hs_ts" =~ ^[0-9]+$ ]] && (( hs_ts > 0 && (now_ts - hs_ts) <= 240 )); then
        echo "OK|${rtt} мс"
        return 0
    fi
    echo "FAIL|Таймаут"
    return 1
}

_probe_single_wg_cfg() {
    local cfg_file="$1"
    local live_iface="${2:-0}"
    [ "$live_iface" = "1" ] && live_iface="extwg1"

    if [ "$live_iface" != "0" ] && [ -n "$live_iface" ] && ip link show "$live_iface" >/dev/null 2>&1; then
        local live_res
        if live_res=$(_probe_live_wg_iface "$live_iface"); then
            echo "$live_res"
            return 0
        fi
    fi

    local probe_if="wgprobe"
    local probe_conf="$CONF_DIR/${probe_if}.conf"

    local ep_check
    ep_check=$(grep -m1 -i "^[[:space:]]*Endpoint" "$cfg_file" | cut -d'=' -f2- | tr -d ' \t\r\n')
    if [[ "$ep_check" =~ ^\[.*\] ]] || [[ "$ep_check" =~ :.*: ]]; then
        echo "FAIL|IPv6 Endpoint"
        return 1
    fi

    awg-quick down "$probe_if" >/dev/null 2>&1 || true
    ip link delete "$probe_if" 2>/dev/null || true
    while ip rule del oif "$probe_if" table 113 2>/dev/null; do :; done
    while ip rule del fwmark 113 table 113 2>/dev/null; do :; done
    ip route flush table 113 2>/dev/null || true
    nft delete table ip angum_probe_nat 2>/dev/null || true

    mkdir -p "$CONF_DIR"
    render_ext_wg_conf "$cfg_file" "$probe_conf" 113 993 994 angum_probe_nat

    if ! awg-quick up "$probe_if" >/dev/null 2>&1; then
        ip link delete "$probe_if" 2>/dev/null || true
        rm -f "$probe_conf"
        echo "FAIL|Ошибка конфига"
        return 1
    fi

    local attempt rtt="" hs_ts=0
    for attempt in 1 2 3 4; do
        rtt=$(LC_ALL=C ping -c 1 -W 1 -I "$probe_if" 8.8.4.4 2>/dev/null | LC_ALL=C awk -F'time=' '/time=/ {split($2,a," "); printf "%.0f", a[1]}')
        if [ -z "$rtt" ]; then
            rtt=$(LC_ALL=C curl -s --interface "$probe_if" -o /dev/null -w "%{http_code} %{time_starttransfer}" --connect-timeout 2 --max-time 2 "http://www.gstatic.com/generate_204" 2>/dev/null | LC_ALL=C awk '$1 ~ /^[0-9]+$/ && ($1 + 0) >= 200 && ($1 + 0) < 400 {printf "%.0f", $2 * 1000}')
        fi
        hs_ts=$(awg show "$probe_if" latest-handshakes 2>/dev/null | awk '{print $2}' | head -n 1)
        if [ -n "$rtt" ] && [[ "$hs_ts" =~ ^[0-9]+$ ]] && (( hs_ts > 0 )); then
            break
        fi
        sleep 1
    done

    awg-quick down "$probe_if" >/dev/null 2>&1 || true
    ip link delete "$probe_if" 2>/dev/null || true
    while ip rule del oif "$probe_if" table 113 2>/dev/null; do :; done
    while ip rule del fwmark 113 table 113 2>/dev/null; do :; done
    ip route flush table 113 2>/dev/null || true
    nft delete table ip angum_probe_nat 2>/dev/null || true
    rm -f "$probe_conf"

    if [ -n "$rtt" ]; then
        echo "OK|${rtt} мс"
        return 0
    else
        echo "FAIL|Таймаут"
        return 1
    fi
}

activate_extwg_config_file() {
    local src_cfg="$1"
    local cfg_name="$2"
    local slot="${3:-1}"
    load_settings 2>/dev/null || true

    local iface="extwg1" tbl_id=112 p_oif=995 p_fwm=996 nft_tbl="angum_extwg1_nat"
    local other_cfg="${ACTIVE_EXTWG2_CFG:-}" other_if="extwg2"
    if [ "$slot" = "2" ]; then
        iface="extwg2"
        tbl_id=114
        p_oif=991
        p_fwm=992
        nft_tbl="angum_extwg2_nat"
        other_cfg="${ACTIVE_EXTWG1_CFG:-}"
        other_if="extwg1"
    fi

    if [ -n "$other_cfg" ] && [ "$cfg_name" = "$other_cfg" ] && ip link show "$other_if" >/dev/null 2>&1; then
        echo -e " ${RED}Ошибка: Профиль '$cfg_name' уже активен на интерфейсе ${other_if}!${NC}"
        echo -e " ${YELLOW}Для сплита WG+WG выберите два разных профиля WireGuard.${NC}"
        return 1
    fi

    local ep_check
    ep_check=$(grep -m1 -i "^[[:space:]]*Endpoint" "$src_cfg" | cut -d'=' -f2- | tr -d ' \t\r\n')
    if [[ "$ep_check" =~ ^\[.*\] ]] || [[ "$ep_check" =~ :.*: ]]; then
        echo -e "${RED}Ошибка: Профиль '$cfg_name' содержит IPv6 Endpoint ($ep_check),${NC}"
        echo -e "${RED}        который не поддерживается при отключенном IPv6!${NC}"
        echo -e "${YELLOW}Удалите этот профиль и добавьте конфигурацию с IPv4 Endpoint.${NC}"
        return 1
    fi

    local EXT_CONF="$CONF_DIR/${iface}.conf"
    echo -e "${CYAN}[1/3]${NC} Подготовка окружения (${iface})..."
    apt_safe install -y iproute2 iputils-ping gawk >/dev/null 2>&1
    if ! command -v awg-quick >/dev/null 2>&1 || ! modinfo amneziawg >/dev/null 2>&1; then
        install_deps || return 1
    fi

    mkdir -p "$CONF_DIR" && chmod 700 "$CONF_DIR"
    mkdir -p /etc/wireguard && chmod 700 /etc/wireguard

    echo -e "${CYAN}[2/3]${NC} Формирование конфигурации '${YELLOW}${cfg_name}${NC}'"
    echo -e "      Внешний WG${slot}:${iface} -> апстрим для Sing-box..."
    render_ext_wg_conf "$src_cfg" "$EXT_CONF" "$tbl_id" "$p_oif" "$p_fwm" "$nft_tbl"
    ln -sf "$EXT_CONF" "/etc/wireguard/${iface}.conf" 2>/dev/null || true

    echo -e "${CYAN}[3/3]${NC} Запуск интерфейса ${iface}"
    echo -e "      ожидание рукопожатия (до 60 сек)..."
    systemctl disable --now "wg-quick@${iface}" >/dev/null 2>&1 || true
    systemctl enable "awg-quick@${iface}" >/dev/null 2>&1
    if ! systemctl restart "awg-quick@${iface}"; then
        echo -e "${RED}Ошибка запуска туннеля ${iface}!${NC}"
        journalctl -xeu "awg-quick@${iface}.service" -n 15 --no-pager
        [ "$slot" = "2" ] && stop_single_tunnel "extwg2" || stop_single_tunnel "extwg1"
        return 1
    fi

    local start_ts now_ts elapsed=0 p_ok=0 hs_ts=0
    start_ts=$(date +%s)
    while (( elapsed < 60 )); do
        ping -c 1 -W 1 -I "$iface" 8.8.4.4 >/dev/null 2>&1 || \
        curl -fsSL --interface "$iface" --connect-timeout 2 --max-time 2 "http://www.gstatic.com/generate_204" >/dev/null 2>&1 || true

        hs_ts=$(awg show "$iface" latest-handshakes 2>/dev/null | awk '{print $2}' | head -n 1)
        now_ts=$(date +%s)
        if [[ "$hs_ts" =~ ^[0-9]+$ ]] && (( hs_ts > 0 && (now_ts - hs_ts) <= 180 )); then
            if check_tunnel_connectivity "$iface"; then
                p_ok=1
                break
            fi
        fi
        sleep 2
        now_ts=$(date +%s)
        elapsed=$(( now_ts - start_ts ))
        printf "\r${CYAN}Ожидание рукопожатия внешнего WG%s (%s): %d / 60 сек...${NC}" "$slot" "$iface" "$elapsed"
    done
    echo ""

    if [ "$p_ok" -eq 0 ]; then
        echo -e "${RED}Ошибка: В течение 60 секунд рукопожатие (Handshake)${NC}"
        echo -e "${RED}        на ${iface} ($cfg_name) не получено!${NC}"
        echo -e "${RED}Выполняется автоматический откат туннеля ${iface}...${NC}"
        [ "$slot" = "2" ] && stop_single_tunnel "extwg2" || stop_single_tunnel "extwg1"
        return 1
    fi

    if [ "$slot" = "2" ]; then
        ACTIVE_EXTWG2_CFG="$cfg_name"
        save_settings
        _auto_update_sb_mode_on_tunnel_add "extwg2"
    else
        ACTIVE_EXTWG1_CFG="$cfg_name"
        save_settings
        _auto_update_sb_mode_on_tunnel_add "extwg1"
    fi

    reload_active_singbox
    setup_ext_watchdog >/dev/null 2>&1 || true
    echo -e " ${GREEN}Туннель '${YELLOW}${cfg_name}${GREEN}' (WG${slot} / ${iface}) проверен${NC}"
    echo -e " ${GREEN}и подключен к Sing-box!${NC}"
    echo -e " Выходной IP: ${GREEN}$(get_real_exit_ip "1")${NC}"
}

probe_all_extwg_configs() {
    local force="${1:-0}"
    local cache_file="/run/angum-wg-probes.cache"
    local now_ts
    now_ts=$(date +%s)

    shopt -s nullglob
    local saved_cfgs=("$EXTWG_DIR"/*.conf)
    shopt -u nullglob
    local total=${#saved_cfgs[@]}
    [ "$total" -eq 0 ] && return 0

    if [ "$force" != "1" ] && [ -f "$cache_file" ]; then
        local cache_mtime
        cache_mtime=$(stat -c %Y "$cache_file" 2>/dev/null || echo 0)
        if (( now_ts - cache_mtime < 90 )); then
            return 0
        fi
    fi

    load_settings 2>/dev/null || true

    local pause_wg1=0 pause_wg2=0
    local act1_priv="" act1_ep="" act2_priv="" act2_ep=""
    if ip link show extwg1 >/dev/null 2>&1 && [ -f "$CONF_DIR/extwg1.conf" ] && [ "$total" -gt 1 ]; then
        act1_priv=$(grep -m1 -i "^[[:space:]]*PrivateKey" "$CONF_DIR/extwg1.conf" | cut -d'=' -f2- | tr -d ' \t\r\n')
        act1_ep=$(grep -m1 -i "^[[:space:]]*Endpoint" "$CONF_DIR/extwg1.conf" | cut -d'=' -f2- | tr -d ' \t\r\n')
    fi
    if ip link show extwg2 >/dev/null 2>&1 && [ -f "$CONF_DIR/extwg2.conf" ] && [ "$total" -gt 1 ]; then
        act2_priv=$(grep -m1 -i "^[[:space:]]*PrivateKey" "$CONF_DIR/extwg2.conf" | cut -d'=' -f2- | tr -d ' \t\r\n')
        act2_ep=$(grep -m1 -i "^[[:space:]]*Endpoint" "$CONF_DIR/extwg2.conf" | cut -d'=' -f2- | tr -d ' \t\r\n')
    fi

    local f bname f_priv f_ep
    for f in "${saved_cfgs[@]}"; do
        bname=$(basename "$f" .conf)
        f_priv=$(grep -m1 -i "^[[:space:]]*PrivateKey" "$f" | cut -d'=' -f2- | tr -d ' \t\r\n')
        f_ep=$(grep -m1 -i "^[[:space:]]*Endpoint" "$f" | cut -d'=' -f2- | tr -d ' \t\r\n')
        if [ -n "$act1_priv" ] && [ "$bname" != "${ACTIVE_EXTWG1_CFG:-}" ] && { [ "$f_priv" = "$act1_priv" ] || [ "$f_ep" = "$act1_ep" ]; }; then
            pause_wg1=1
        fi
        if [ -n "$act2_priv" ] && [ "$bname" != "${ACTIVE_EXTWG2_CFG:-}" ] && { [ "$f_priv" = "$act2_priv" ] || [ "$f_ep" = "$act2_ep" ]; }; then
            pause_wg2=1
        fi
    done

    [ "$pause_wg1" -eq 1 ] && systemctl stop awg-quick@extwg1 2>/dev/null || true
    [ "$pause_wg2" -eq 1 ] && systemctl stop awg-quick@extwg2 2>/dev/null || true
    (( pause_wg1 + pause_wg2 > 0 )) && sleep 1

    local tmp_cache="${cache_file}.tmp.$$"
    : > "$tmp_cache"

    echo -e "\n${CYAN} Поочередная проверка туннелей WG (с интервалом 1.5 сек):${NC}"
    local idx=1 res st_code st_msg
    for f in "${saved_cfgs[@]}"; do
        bname=$(basename "$f" .conf)
        printf " ${YELLOW}[%d/%d]${NC} Тест профиля ${CYAN}%s${NC}... " "$idx" "$total" "$bname"

        if [ "$bname" = "${ACTIVE_EXTWG1_CFG:-}" ] && [ "$pause_wg1" -eq 0 ] && ip link show extwg1 >/dev/null 2>&1; then
            res=$(_probe_single_wg_cfg "$f" "extwg1")
        elif [ "$bname" = "${ACTIVE_EXTWG2_CFG:-}" ] && [ "$pause_wg2" -eq 0 ] && ip link show extwg2 >/dev/null 2>&1; then
            res=$(_probe_single_wg_cfg "$f" "extwg2")
        else
            res=$(_probe_single_wg_cfg "$f" "0")
        fi

        IFS='|' read -r st_code st_msg <<< "$res"
        if [ "$st_code" = "OK" ]; then
            echo -e "${GREEN}РАБОТАЕТ (${st_msg})${NC}"
        else
            echo -e "${RED}НЕТ ОТВЕТА (${st_msg})${NC}"
        fi
        echo "${bname}|${st_code}|${st_msg}" >> "$tmp_cache"

        if (( idx < total )); then
            sleep 1.5
        fi
        ((idx++))
    done

    [ "$pause_wg1" -eq 1 ] && systemctl start awg-quick@extwg1 2>/dev/null || true
    [ "$pause_wg2" -eq 1 ] && systemctl start awg-quick@extwg2 2>/dev/null || true
    (( pause_wg1 + pause_wg2 > 0 )) && sleep 1

    mv -f "$tmp_cache" "$cache_file"
    chmod 600 "$cache_file"
    sleep 1
}

install_ext_vpn() {
    local slot="${1:-1}"
    [[ "$slot" != "2" ]] && slot="1"
    mkdir -p "$EXTWG_DIR" && chmod 700 "$EXTWG_DIR"
    local cache_file="/run/angum-wg-probes.cache"

    while true; do
        load_settings 2>/dev/null || true
        shopt -s nullglob
        local saved_cfgs=("$EXTWG_DIR"/*.conf)
        shopt -u nullglob

        local slot_title="WG1 (extwg1)"
        [ "$slot" = "2" ] && slot_title="WG2 (extwg2)"

        clear
        echo -e "${CYAN}=========================================================${NC}"
        echo -e " Управление профилями внешнего WG"
        echo -e " Выбранный слот: ${YELLOW}${slot_title}${NC}"
        echo -e "${CYAN}=========================================================${NC}"

        if [ ${#saved_cfgs[@]} -eq 0 ]; then
            echo -e "${YELLOW}Сохраненных конфигов пока нет. Добавьте первый конфиг:${NC}\n"
            add_and_save_extwg_config "$slot"
            rm -f "$cache_file" 2>/dev/null || true
            return
        fi

        local active1_res="" active2_res=""
        if [ -n "${ACTIVE_EXTWG1_CFG:-}" ] && ip link show extwg1 >/dev/null 2>&1; then
            active1_res=$(_probe_live_wg_iface "extwg1")
        fi
        if [ -n "${ACTIVE_EXTWG2_CFG:-}" ] && ip link show extwg2 >/dev/null 2>&1; then
            active2_res=$(_probe_live_wg_iface "extwg2")
        fi

        local cfg_names=()
        local i=1
        for f in "${saved_cfgs[@]}"; do
            local bname ep_info act_badge="" c_line c_code="" c_msg=""
            bname=$(basename "$f" .conf)
            cfg_names+=("$bname")
            ep_info=$(grep -m1 -i "^[[:space:]]*Endpoint" "$f" | cut -d'=' -f2- | tr -d ' \t\r\n')

            if [ "${ACTIVE_EXTWG1_CFG:-}" = "$bname" ] && [ -n "$active1_res" ]; then
                IFS='|' read -r c_code c_msg <<< "$active1_res"
            elif [ "${ACTIVE_EXTWG2_CFG:-}" = "$bname" ] && [ -n "$active2_res" ]; then
                IFS='|' read -r c_code c_msg <<< "$active2_res"
            elif [ -f "$cache_file" ]; then
                c_line=$(grep -m1 "^${bname}|" "$cache_file" 2>/dev/null || true)
                IFS='|' read -r _ c_code c_msg <<< "$c_line"
            fi

            if [ "${ACTIVE_EXTWG1_CFG:-}" = "$bname" ] && ip link show extwg1 >/dev/null 2>&1; then
                if [ "$c_code" = "OK" ]; then
                    act_badge=" ${GREEN}[WG1 АКТИВЕН | ${c_msg}]${NC}"
                else
                    act_badge=" ${RED}[WG1 АКТИВЕН | НЕТ СВЯЗИ!]${NC}"
                fi
            elif [ "${ACTIVE_EXTWG2_CFG:-}" = "$bname" ] && ip link show extwg2 >/dev/null 2>&1; then
                if [ "$c_code" = "OK" ]; then
                    act_badge=" ${GREEN}[WG2 АКТИВЕН | ${c_msg}]${NC}"
                else
                    act_badge=" ${RED}[WG2 АКТИВЕН | НЕТ СВЯЗИ!]${NC}"
                fi
            else
                if [ "$c_code" = "OK" ]; then
                    act_badge=" ${CYAN}[ДОСТУПЕН | ${c_msg}]${NC}"
                elif [ -n "$c_code" ]; then
                    act_badge=" ${RED}[НЕДОСТУПЕН]${NC}"
                fi
            fi

            echo -e " ${YELLOW}$i)${NC} ${bname} (${CYAN}${ep_info:-Endpoint не найден}${NC})${act_badge}"
            ((i++))
        done

        local other_slot="2"
        [ "$slot" = "2" ] && other_slot="1"

        echo -e "========================================================="
        echo -e " ${YELLOW}S)${NC} Переключить слот на WG${other_slot}"
        echo -e " ${YELLOW}P)${NC} Проверить пинг всех конфигов по очереди"
        echo -e " ${YELLOW}A)${NC} Добавить и сохранить новый конфиг"
        echo -e " ${YELLOW}D)${NC} Удалить сохраненный конфиг"
        echo -e " ${YELLOW}0)${NC} Назад"
        echo -e "${CYAN}=========================================================${NC}"

        local p_choice
        echo -e " Выберите: • конфиг для активации в WG${slot} (1-$((i-1)))"
        read -r -p "           • или действие (S/P/A/D/0): " p_choice

        if [[ -z "$p_choice" || "$p_choice" == "0" ]]; then
            return
        elif [[ "$p_choice" =~ ^[sS]$ ]]; then
            slot="$other_slot"
        elif [[ "$p_choice" =~ ^[pP]$ ]]; then
            probe_all_extwg_configs "1"
        elif [[ "$p_choice" =~ ^[aA]$ ]]; then
            add_and_save_extwg_config "$slot"
            rm -f "$cache_file" 2>/dev/null || true
            return
        elif [[ "$p_choice" =~ ^[dD]$ ]]; then
            local del_idx
            read -r -p " Введите номер конфига для удаления (1-$((i-1))): " del_idx
            if [[ "$del_idx" =~ ^[0-9]+$ ]] && [ "$del_idx" -ge 1 ] && [ "$del_idx" -lt "$i" ]; then
                local del_name="${cfg_names[$((del_idx-1))]}"
                rm -f "$EXTWG_DIR/${del_name}.conf" "$cache_file"
                echo -e " ${YELLOW}Конфиг '$del_name' удален.${NC}"
                sleep 1
            fi
        elif [[ "$p_choice" =~ ^[0-9]+$ ]] && [ "$p_choice" -ge 1 ] && [ "$p_choice" -lt "$i" ]; then
            local sel_name="${cfg_names[$((p_choice-1))]}"
            if activate_extwg_config_file "$EXTWG_DIR/${sel_name}.conf" "$sel_name" "$slot"; then
                rm -f "$cache_file" 2>/dev/null || true
            fi
            return
        else
            echo -e " ${RED}Неверный выбор!${NC}"
            sleep 1
        fi
    done
}

install_default_opera_psiphon_bundle() {
    load_settings 2>/dev/null || true
    OPERA_COUNTRY="${OPERA_COUNTRY:-EU}"
    PSIPHON_COUNTRY="${PSIPHON_COUNTRY:-CZ}"
    SB_MAIN_POOL="opera,psiphon"
    _normalize_sb_pools
    save_settings

    echo -e "\n${CYAN} [1/5]${NC} Установка и запуск Psiphon VPN"
    echo -e "       Страна по умолчанию: ${YELLOW}${PSIPHON_COUNTRY} — Чехия${NC}..."
    mkdir -p "$PSIPHON_DIR" && chmod 700 "$PSIPHON_DIR"
    if [ ! -x "$PSIPHON_BIN" ] || [ ! -f "$PSIPHON_CONF" ]; then
        update_psiphon_resources || true
    fi
    if [ -f "$PSIPHON_CONF" ]; then
        apply_psiphon_country_config || true
        systemctl enable --now angum-psiphon.service >/dev/null 2>&1 || true
        systemctl restart angum-psiphon.service >/dev/null 2>&1 || true
    fi

    echo -e "${CYAN} [2/5]${NC} Установка и запуск Opera Proxy"
    echo -e "       Регион по умолчанию: ${YELLOW}${OPERA_COUNTRY}${NC}..."
    if download_opera_proxy_bin "0"; then
        apply_opera_config
        systemctl enable --now angum-opera.service >/dev/null 2>&1 || true
        systemctl restart angum-opera.service >/dev/null 2>&1 || true
    else
        echo -e "${YELLOW} Предупреждение:${NC}"
        echo -e " Не удалось загрузить Opera Proxy, продолжаем..."
    fi

    echo -e "${CYAN} [3/5]${NC} Маршрутизация"
    ensure_sb_geo_resources "0" || true

    echo -e "${CYAN} [4/5]${NC} Ожидание готовности параллельных туннелей"
    echo -e "       Psiphon и Opera (до 15 сек)..."
    local op_arg
    op_arg=$(_opera_curl_arg)

    local w_s=0 op_ready=0 psi_ready=0
    while (( w_s < 15 )); do
        # shellcheck disable=SC2086
        [ "$op_ready" -eq 0 ] && curl -fsSL $op_arg --connect-timeout 2 --max-time 2 "http://www.gstatic.com/generate_204" >/dev/null 2>&1 && op_ready=1
        [ "$psi_ready" -eq 0 ] && curl -fsSL --socks5-hostname 127.0.0.1:1081 --connect-timeout 2 --max-time 2 "http://www.gstatic.com/generate_204" >/dev/null 2>&1 && psi_ready=1
        if [ "$op_ready" -eq 1 ] && [ "$psi_ready" -eq 1 ]; then
            break
        fi
        sleep 1
        ((w_s++))
    done

    echo -e "${CYAN} [5/5]${NC} Запуск ядра Sing-box, по умолчанию:"
    echo -e "       весь трафик через Psiphon + Opera..."
    setup_singbox_service || true
    invalidate_exit_ip_cache
}

change_opera_country() {
    if [ ! -f "$OPERA_CONF" ] || [ ! -x "$OPERA_BIN" ]; then
        echo -e " ${RED}Opera Proxy еще не установлен!${NC}"
        echo -e " Сначала запустите установку Opera Proxy"
        sleep 2
        return 1
    fi

    select_opera_country
    echo -e " Обновление конфигурации Opera Proxy (Регион: $OPERA_COUNTRY)..."
    apply_opera_config

    if systemctl is-active --quiet angum-opera.service; then
        echo -e " Перезапуск службы Opera Proxy..."
        systemctl restart angum-opera.service
        echo -e " Ожидание переподключения к прокси Opera ($OPERA_COUNTRY)..."
        local op_arg
        op_arg=$(_opera_curl_arg)

        local wait_s=0
        while (( wait_s < 20 )); do
            # shellcheck disable=SC2086
            if curl -fsSL $op_arg --connect-timeout 2 --max-time 3 "http://www.gstatic.com/generate_204" >/dev/null 2>&1; then
                break
            fi
            sleep 1
            ((wait_s++))
        done
        reload_active_singbox
        invalidate_exit_ip_cache
        echo -e " ${GREEN}Регион Opera Proxy успешно изменен на: ${YELLOW}${OPERA_COUNTRY}${NC}"
        echo -e " Новый выходной IP: ${GREEN}$(get_real_exit_ip "1")${NC}"
    else
        echo -e " ${GREEN}Регион сохранен ($OPERA_COUNTRY)${NC}. Будет применен при запуске Opera Proxy."
    fi
}

prompt_default_tunnels_on_install() {
    load_settings 2>/dev/null || true

    if [ "${PROMPTED_DEFAULT_TUNNELS:-0}" = "1" ] || \
       { [ -f "$SINGBOX_SVC" ] && [ -n "${SB_MAIN_POOL:-}" ]; } || \
       systemctl is-active --quiet angum-opera.service 2>/dev/null || \
       systemctl is-active --quiet angum-psiphon.service 2>/dev/null; then
        setup_singbox_service || true
        return 0
    fi
    PROMPTED_DEFAULT_TUNNELS=1

    echo -e "\n${CYAN}=========================================================${NC}"
    echo -e " Настройка раздельного туннелирования (Sing-box)"
    echo -e "${CYAN}=========================================================${NC}"
    echo -e " Рекомендуется сразу включить параллельную связку:"
    echo -e " ${YELLOW}Psiphon (Чехия) + Opera Proxy (EU)${NC}"
    echo -e " В этом режиме весь трафик клиентов пойдет через туннели."
    echo -e " Реальный IP-адрес вашего VPS будет скрыт."
    echo -e "${CYAN}=========================================================${NC}"
    echo -e " Включить связку Psiphon + Opera прямо сейчас?"
    local tun_ans
    read -r -p "  (y/n, Enter - y): " tun_ans
    if [[ -z "$tun_ans" || "$tun_ans" =~ ^[yY]$ ]]; then
        OPERA_COUNTRY="EU"
        PSIPHON_COUNTRY="CZ"
        install_default_opera_psiphon_bundle
        echo -e "\n${GREEN} Защита IP включена!${NC}"
        echo -e " Трафик маршрутизируется через Psiphon(CZ) + Opera(EU)."
    else
        SB_MAIN_POOL="direct"
        SB_SITES_POOL=""
        _normalize_sb_pools
        save_settings
        ensure_sb_geo_resources "0" || true
        echo -e " Установка и запуск ядра маршрутизации Sing-box"
        echo -e " Режим с открытым IP"
        setup_singbox_service || true
        echo -e "\n${RED}=========================================================${NC}"
        echo -e "${RED} ВНИМАНИЕ: Вы отказались от включения внешних туннелей!${NC}"
        echo -e "${YELLOW} Маршрутизатор Sing-box запущен с открытым IP.${NC}"
        echo -e "${YELLOW} Весь трафик клиентов сейчас выходит напрямую${NC}"
        echo -e "${YELLOW} с IP вашего VPS (${SERVER_IP:-VPS})!${NC}"
        echo -e " Вы можете включить туннели позже в меню маршрутизации"
        echo -e "${RED}=========================================================${NC}\n"
    fi
}

select_psiphon_country() {
    load_settings
    local cur_c="${PSIPHON_COUNTRY:-CZ}"
    [ "$cur_c" = "AUTO" ] && cur_c="Авто (лучший сервер)"

    echo -e "\n${CYAN}=========================================================${NC}"
    echo -e " Выбор страны проксирования Psiphon VPN"
    echo -e "${CYAN}=========================================================${NC}"
    echo -e " Текущая страна: ${YELLOW}${cur_c}${NC}\n"
    echo -e " ${YELLOW}1.${NC} Нидерланды (NL)         ${YELLOW}9.${NC}  Польша (PL)"
    echo -e " ${YELLOW}2.${NC} Германия (DE)           ${YELLOW}10.${NC} Чехия (CZ)"
    echo -e " ${YELLOW}3.${NC} США (US)                ${YELLOW}11.${NC} Австрия (AT)"
    echo -e " ${YELLOW}4.${NC} Великобритания (GB)     ${YELLOW}12.${NC} Канада (CA)"
    echo -e " ${YELLOW}5.${NC} Финляндия (FI)          ${YELLOW}13.${NC} Сингапур (SG)"
    echo -e " ${YELLOW}6.${NC} Франция (FR)            ${YELLOW}14.${NC} Япония (JP)"
    echo -e " ${YELLOW}7.${NC} Швеция (SE)             ${YELLOW}15.${NC} Автовыбор(самый быстрый)"
    echo -e " ${YELLOW}8.${NC} Швейцария (CH)"
    echo -e "${CYAN}=========================================================${NC}"

    local c_choice
    read -r -p " Выберите вариант (1-15, Enter - оставить ${PSIPHON_COUNTRY:-CZ}): " c_choice
    case "${c_choice:-}" in
        1) PSIPHON_COUNTRY="NL" ;;
        2) PSIPHON_COUNTRY="DE" ;;
        3) PSIPHON_COUNTRY="US" ;;
        4) PSIPHON_COUNTRY="GB" ;;
        5) PSIPHON_COUNTRY="FI" ;;
        6) PSIPHON_COUNTRY="FR" ;;
        7) PSIPHON_COUNTRY="SE" ;;
        8) PSIPHON_COUNTRY="CH" ;;
        9) PSIPHON_COUNTRY="PL" ;;
        10) PSIPHON_COUNTRY="CZ" ;;
        11) PSIPHON_COUNTRY="AT" ;;
        12) PSIPHON_COUNTRY="CA" ;;
        13) PSIPHON_COUNTRY="SG" ;;
        14) PSIPHON_COUNTRY="JP" ;;
        15) PSIPHON_COUNTRY="AUTO" ;;
    esac
    save_settings
}

change_psiphon_country() {
    if [ ! -f "$PSIPHON_CONF" ]; then
        echo -e "${RED}Psiphon VPN еще не установлен! Сначала запустите установку Psiphon.${NC}"
        sleep 2
        return 1
    fi

    select_psiphon_country
    echo -e " Обновление конфигурации Psiphon (Страна: $PSIPHON_COUNTRY)..."
    if ! apply_psiphon_country_config; then
        echo -e " ${RED}Ошибка обновления файла конфигурации $PSIPHON_CONF!${NC}"
        return 1
    fi

    if systemctl is-active --quiet angum-psiphon.service; then
        echo -e " Перезапуск туннеля Psiphon..."
        systemctl restart angum-psiphon.service
        echo -e " Ожидание переподключения к серверу Psiphon ($PSIPHON_COUNTRY)..."
        local wait_s=0
        while (( wait_s < 25 )); do
            if curl -fsSL --socks5-hostname 127.0.0.1:1081 --connect-timeout 2 --max-time 3 "http://www.gstatic.com/generate_204" >/dev/null 2>&1; then
                break
            fi
            sleep 1
            ((wait_s++))
        done
        invalidate_exit_ip_cache
        echo -e " ${GREEN}Страна проксирования успешно изменена на: ${YELLOW}${PSIPHON_COUNTRY}${NC}"
        echo -e " Новый выходной IP: ${GREEN}$(get_real_exit_ip "1")${NC}"
    else
        echo -e " ${GREEN}Страна сохранена в конфиге ($PSIPHON_COUNTRY). Будет применена при запуске Psiphon.${NC}"
    fi
}

download_opera_proxy_bin() {
    local force="${1:-0}"
    mkdir -p "$OPERA_DIR"
    chmod 700 "$OPERA_DIR"

    if [ -x "$OPERA_BIN" ] && [ "$force" != "1" ]; then
        return 0
    fi

    local arch op_arch
    arch=$(uname -m)
    case "$arch" in
        x86_64) op_arch="amd64" ;;
        aarch64|arm64) op_arch="arm64" ;;
        *)
            echo -e "${RED}Ошибка: Архитектура $arch не поддерживается сборками Opera Proxy.${NC}"
            return 1
            ;;
    esac

    echo -e "       Получение последнего релиза"
    echo -e "       opera-proxy(Alexey71) ($op_arch)..."
    local release_json
    release_json=$(curl -fsSL --connect-timeout 10 --max-time 20 \
        "https://api.github.com/repos/Alexey71/opera-proxy/releases/latest" 2>/dev/null || \
        curl -fsSL --connect-timeout 10 --max-time 20 \
        "https://api.github.com/repos/Alexey71/opera-proxy/releases" 2>/dev/null)

    if [ -z "$release_json" ]; then
        echo -e "${RED} Ошибка: Не удалось получить список релизов с GitHub API (Alexey71/opera-proxy).${NC}"
        return 1
    fi

    local parse_out dl_url tag_name asset_name
    parse_out=$(python3 -c '
import sys, json
arch = sys.argv[1]
data = json.loads(sys.stdin.read())
rel = data[0] if isinstance(data, list) and data else data
tag = rel.get("tag_name", "latest")
assets = rel.get("assets", [])
chosen_url, chosen_name = "", ""
for a in assets:
    name = a.get("name", "").lower()
    url = a.get("browser_download_url", "")
    if "linux" in name and arch in name and not name.endswith((".sha256", ".md5", ".sig", ".txt")):
        chosen_url, chosen_name = url, a.get("name", "")
        break
if not chosen_url:
    for a in assets:
        name = a.get("name", "").lower()
        url = a.get("browser_download_url", "")
        if arch in name and not any(x in name for x in ("windows", "darwin", "macos", ".exe", ".sha256")):
            chosen_url, chosen_name = url, a.get("name", "")
            break
print(f"{tag}|{chosen_name}|{chosen_url}")
' "$op_arch" <<< "$release_json" 2>/dev/null)

    IFS='|' read -r tag_name asset_name dl_url <<< "$parse_out"

    if [ -z "$dl_url" ]; then
        echo -e "${RED} Ошибка: Не найден подходящий бинарный файл для архитектуры $op_arch в релизах Alexey71/opera-proxy!${NC}"
        return 1
    fi

    echo -e "       Скачивание $asset_name"
    echo -e "       версия: $tag_name..."
    local tmp_dl tmp_bin
    tmp_dl=$(mktemp "$SESSION_TMP/opera-proxy.XXXXXX") || return 1
    tmp_bin="${OPERA_BIN}.tmp.$$"

    if ! curl -fsSL --connect-timeout 10 --max-time 120 "$dl_url" -o "$tmp_dl"; then
        echo -e "${RED}Ошибка скачивания файла $dl_url!${NC}"
        rm -f "$tmp_dl"
        return 1
    fi

    if [[ "$asset_name" == *.tar.gz || "$asset_name" == *.tgz ]]; then
        local extract_dir
        extract_dir=$(mktemp -d "$SESSION_TMP/opera-extract.XXXXXX") || { rm -f "$tmp_dl"; return 1; }
        tar -xzf "$tmp_dl" -C "$extract_dir" 2>/dev/null
        local found_bin
        found_bin=$(find "$extract_dir" -type f -name "*opera-proxy*" | head -n 1)
        if [ -n "$found_bin" ]; then
            cp -f "$found_bin" "$tmp_bin"
        fi
        rm -rf "$extract_dir"
    elif [[ "$asset_name" == *.zip ]]; then
        python3 -c '
import zipfile, sys, shutil
with zipfile.ZipFile(sys.argv[1], "r") as z:
    for name in z.namelist():
        if "opera-proxy" in name and not name.endswith("/"):
            with z.open(name) as src, open(sys.argv[2], "wb") as dst:
                shutil.copyfileobj(src, dst)
            break
' "$tmp_dl" "$tmp_bin"
    else
        cp -f "$tmp_dl" "$tmp_bin"
    fi
    rm -f "$tmp_dl"

    if [ ! -f "$tmp_bin" ]; then
        echo -e "${RED}Ошибка извлечения бинарного файла opera-proxy!${NC}"
        return 1
    fi

    chmod 700 "$tmp_bin"
    if ! "$tmp_bin" -h 2>&1 | grep -qiE "(bind-address|country|opera)"; then
        echo -e "${RED} Ошибка: скачанный бинарник opera-proxy поврежден или не запускается! Обновление отменено.${NC}"
        rm -f "$tmp_bin"
        return 1
    fi

    mv -f "$tmp_bin" "$OPERA_BIN"
    [ -n "$tag_name" ] && set_resource_version "OPERA_VER" "$tag_name"
    return 0
}

select_opera_country() {
    load_settings
    local cur_c="${OPERA_COUNTRY:-EU}"

    echo -e "\n${CYAN}=========================================================${NC}"
    echo -e " Выбор региона проксирования Opera Proxy"
    echo -e "${CYAN}=========================================================${NC}"
    echo -e " Текущий регион: ${YELLOW}${cur_c}${NC}\n"
    echo -e " ${YELLOW}1.${NC} Европа (EU)  — минимальный пинг (Нидерланды и Швеция)"
    echo -e " ${YELLOW}2.${NC} Америка (AM) — серверы США и Южной Америки"
    echo -e " ${YELLOW}3.${NC} Азия (AS)    — серверы Сингапура и Японии"
    echo -e "${CYAN}=========================================================${NC}"

    local c_choice
    read -r -p " Выберите регион (1-3, Enter - оставить ${OPERA_COUNTRY:-EU}): " c_choice
    case "${c_choice:-}" in
        1) OPERA_COUNTRY="EU" ;;
        2) OPERA_COUNTRY="AM" ;;
        3) OPERA_COUNTRY="AS" ;;
        "") OPERA_COUNTRY="${OPERA_COUNTRY:-EU}" ;;
        *)
            echo -e " ${YELLOW}Неверный выбор. Используется: ${OPERA_COUNTRY:-EU}${NC}"
            OPERA_COUNTRY="${OPERA_COUNTRY:-EU}"
            ;;
    esac
    save_settings
}

add_and_save_extwg_config() {
    local slot="${1:-1}"
    [[ "$slot" != "2" ]] && slot="1"

    mkdir -p "$EXTWG_DIR" && chmod 700 "$EXTWG_DIR"
    local raw_name cfg_name
    read -r -p " Введите имя конфига (латиница, цифры, дефис): " raw_name
    cfg_name=$(echo "$raw_name" | tr ' ' '_' | tr -cd 'a-zA-Z0-9_-')

    if [ -z "$cfg_name" ]; then
        echo -e " ${RED}Ошибка: Имя конфига не может быть пустым!${NC}"
        return 1
    fi

    local target_file="$EXTWG_DIR/${cfg_name}.conf"
    if [ -f "$target_file" ]; then
        local ow_ans
        echo -e " Конфиг с именем '$cfg_name' уже существует."
        read -r -p " Перезаписать? (y/N): " ow_ans
        [[ ! "$ow_ans" =~ ^[Yy]$ ]] && return 1
    fi

    echo -e " ${GREEN}Вставьте содержимое конфига внешнего WireGuard (${cfg_name}).${NC}"
    echo -e " После вставки нажмите ${YELLOW}Enter${NC}, а затем ${YELLOW}Ctrl+D${NC}:"
    echo -e "========================================================="

    local TEMP_CONFIG
    TEMP_CONFIG=$(mktemp "$SESSION_TMP/extwg_tmp.XXXXXX") || return 1
    chmod 600 "$TEMP_CONFIG"

    cat > "$TEMP_CONFIG"
    sed -i 's/\r$//' "$TEMP_CONFIG"
    sed -i -E 's/([A-Za-z0-9+/=]{43}=)[[:space:]]+([A-Za-z0-9_]+[[:space:]]*=)/\1\n\2/g' "$TEMP_CONFIG"

    if ! grep -q -i "PrivateKey" "$TEMP_CONFIG" || ! grep -q -i "Endpoint" "$TEMP_CONFIG"; then
        echo -e " ${RED}Ошибка: Во вставленном конфиге отсутствует PrivateKey или Endpoint!${NC}"
        rm -f "$TEMP_CONFIG"
        return 1
    fi

    # Проверка на IPv6 Endpoint (так как на сервере IPv6 отключен)
    local ep_val
    ep_val=$(grep -m1 -i "^[[:space:]]*Endpoint" "$TEMP_CONFIG" | cut -d'=' -f2- | tr -d ' \t\r\n')
    if [[ "$ep_val" =~ ^\[.*\] ]] || [[ "$ep_val" =~ :.*: ]]; then
        if [[ "$ep_val" =~ ^\[2606:4700: ]]; then
            local warp_port="${ep_val##*:}"
            [[ ! "$warp_port" =~ ^[0-9]+$ ]] && warp_port="2408"
            echo -e " ${YELLOW}Обнаружен IPv6 Endpoint Cloudflare WARP ($ep_val).${NC}"
            echo -e " ${YELLOW}Заменяем на IPv4 (162.159.192.1:${warp_port})...${NC}"
            sed -i -E "s|^[[:space:]]*Endpoint[[:space:]]*=.*|Endpoint = 162.159.192.1:${warp_port}|I" "$TEMP_CONFIG"
        else
            echo -e " ${RED}ВНИМАНИЕ: В конфиге указан IPv6 Endpoint (${YELLOW}${ep_val}${RED})!${NC}"
            echo -e " ${YELLOW}На сервере стек IPv6 отключен для защиты от утечек,${NC}"
            echo -e " ${YELLOW}поэтому туннель с IPv6 Endpoint работать не будет.${NC}"
            local new_ep
            echo -e " Введите IPv4 Endpoint (например, 1.2.3.4:450)"
            read -r -p " или нажмите Enter для отмены: " new_ep
            new_ep=$(echo "$new_ep" | tr -d ' \t\r\n')
            if [[ "$new_ep" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+:[0-9]+$ ]]; then
                sed -i -E "s|^[[:space:]]*Endpoint[[:space:]]*=.*|Endpoint = ${new_ep}|I" "$TEMP_CONFIG"
            else
                echo -e " ${RED}Добавление конфига отменено.${NC}"
                rm -f "$TEMP_CONFIG"
                sleep 2
                return 1
            fi
        fi
    fi

    mv -f "$TEMP_CONFIG" "$target_file"
    chmod 600 "$target_file"
    echo -e " ${GREEN}Конфиг '${cfg_name}' успешно сохранен:${NC}"
    echo -e " ${YELLOW}${target_file}${NC}"

    local act_ans
    echo -e " Активировать '${cfg_name}' в слот WG${slot} прямо сейчас?"
    read -r -p " (y/n, Enter - y): " act_ans
    if [[ -z "$act_ans" || "$act_ans" =~ ^[yY]$ ]]; then
        activate_extwg_config_file "$target_file" "$cfg_name" "$slot"
    fi
}

apply_opera_config() {
    mkdir -p "$OPERA_DIR"
    chmod 700 "$OPERA_DIR"

    local proxy_mode="http"
    local extra_flags=""
    if [ -x "$OPERA_BIN" ] && "$OPERA_BIN" -h 2>&1 | grep -q -- "socks-mode"; then
        proxy_mode="socks5"
        extra_flags="-socks-mode"
    fi

    write_atomic "$OPERA_CONF" 600 <<EOF
OPERA_COUNTRY=${OPERA_COUNTRY:-EU}
OPERA_BIND=127.0.0.1:18080
OPERA_MODE=$proxy_mode
OPERA_EXTRA_FLAGS="$extra_flags"
EOF

    cat << EOF > "$OPERA_SVC"
[Unit]
Description=Opera Proxy Instance (sing-box Upstream)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=$OPERA_DIR
LimitNOFILE=65535
StandardOutput=null
StandardError=journal
ExecStartPre=-/bin/bash -c 'fuser -k 18080/tcp >/dev/null 2>&1 || true'
ExecStart=$OPERA_BIN -bind-address 127.0.0.1:18080 -country ${OPERA_COUNTRY:-EU} $extra_flags
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload 2>/dev/null || true
}

apply_psiphon_country_config() {
    [ ! -f "$PSIPHON_CONF" ] && return 1
    local egress_val="${PSIPHON_COUNTRY:-CZ}"
    [ "$egress_val" = "AUTO" ] && egress_val=""

    python3 - "$PSIPHON_CONF" "$egress_val" "$PSIPHON_DIR" << 'PY_EOF' || return 1
import json, sys, os, tempfile

conf_path, region, data_dir = sys.argv[1], sys.argv[2], sys.argv[3]
with open(conf_path, "r", encoding="utf-8") as f:
    cfg = json.load(f)

if region:
    cfg["EgressRegion"] = region
else:
    cfg.pop("EgressRegion", None)

cfg["LocalSocksProxyPort"] = 1081
cfg["LocalHttpProxyPort"] = 8081
cfg["DataStoreDirectory"] = data_dir
cfg["UseIndistinguishableTLS"] = True
cfg["ConnectionWorkerPoolSize"] = 16
cfg["StaggerConnectionWorkersMilliseconds"] = 100
cfg["DisableLocalHttpProxy"] = False
cfg["LimitTunnelProtocols"] = [
    "QUIC-OSSH",
    "TLS-OSSH",
    "OSSH"
]

fd, tmp_p = tempfile.mkstemp(dir=os.path.dirname(conf_path) or ".", prefix=".psiphon.tmp.")
try:
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(cfg, f, indent=2)
    os.chmod(tmp_p, 0o600)
    os.replace(tmp_p, conf_path)
except Exception:
    try:
        os.unlink(tmp_p)
    except OSError:
        pass
    raise
PY_EOF
    chmod 600 "$PSIPHON_CONF"

    cat << EOF > "$PSIPHON_SVC"
[Unit]
Description=Psiphon Tunnel Core Client (sing-box Upstream)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=$PSIPHON_DIR
LimitNOFILE=65535
StandardOutput=null
StandardError=journal
ExecStart=$PSIPHON_BIN -config $PSIPHON_CONF
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload 2>/dev/null || true
    return 0
}

install_opera_proxy() {
    load_settings 2>/dev/null || true
    select_opera_country

    echo -e " ${CYAN}[1/3]${NC} Загрузка Opera Proxy и проверка Sing-box..."
    download_opera_proxy_bin "0" || return 1
    ensure_singbox_bin "0" || return 1

    echo -e " ${CYAN}[2/3]${NC} Формирование конфигурации Opera Proxy: $OPERA_COUNTRY..."
    apply_opera_config

    echo -e " ${CYAN}[3/3]${NC} Запуск службы Opera Proxy"
    echo -e "       и подключение к маршрутизатору Sing-box..."
    systemctl enable --now angum-opera.service >/dev/null 2>&1
    systemctl restart angum-opera.service >/dev/null 2>&1

    local op_arg
    op_arg=$(_opera_curl_arg)

    echo -e " Ожидание подключения к сети Opera Proxy (до 15 сек)..."
    local w_sec=0
    while (( w_sec < 15 )); do
        # shellcheck disable=SC2086
        if curl -fsSL $op_arg --connect-timeout 2 --max-time 3 "http://www.gstatic.com/generate_204" >/dev/null 2>&1; then
            break
        fi
        sleep 1
        ((w_sec++))
    done

    _auto_update_sb_mode_on_tunnel_add "opera"
    reload_active_singbox

    setup_ext_watchdog >/dev/null 2>&1 || true
    invalidate_exit_ip_cache
    echo -e " ${GREEN}Успешно! Opera Proxy ($OPERA_COUNTRY) подключен к Sing-box.${NC}"
    echo -e " Выходной IP: ${GREEN}$(get_real_exit_ip "1")${NC}"
}

install_psiphon_vpn() {
    load_settings 2>/dev/null || true
    select_psiphon_country

    mkdir -p "$PSIPHON_DIR" && chmod 700 "$PSIPHON_DIR"

    echo -e " ${CYAN}[1/3]${NC} Загрузка компонентов Psiphon и проверка Sing-box..."
    if [ ! -x "$PSIPHON_BIN" ] || [ ! -f "$PSIPHON_CONF" ]; then
        update_psiphon_resources || return 1
    fi
    ensure_singbox_bin "0" || return 1

    echo -e " ${CYAN}[2/3]${NC} Формирование конфигурации Psiphon (Страна: $PSIPHON_COUNTRY)..."
    apply_psiphon_country_config || return 1

    echo -e " ${CYAN}[3/3]${NC} Запуск службы Psiphon"
    echo -e "       и подключение к маршрутизатору Sing-box..."
    systemctl enable --now angum-psiphon.service >/dev/null 2>&1
    systemctl restart angum-psiphon.service >/dev/null 2>&1

    echo -e " Ожидание подключения к сети Psiphon (до 20 сек)..."
    local w_sec=0
    while (( w_sec < 20 )); do
        if curl -fsSL --socks5-hostname 127.0.0.1:1081 --connect-timeout 2 --max-time 3 "http://www.gstatic.com/generate_204" >/dev/null 2>&1; then
            break
        fi
        sleep 1
        ((w_sec++))
    done

    _auto_update_sb_mode_on_tunnel_add "psiphon"
    reload_active_singbox

    setup_ext_watchdog >/dev/null 2>&1 || true
    invalidate_exit_ip_cache
    echo -e " ${GREEN}Успешно! Psiphon VPN ($PSIPHON_COUNTRY) подключен к Sing-box.${NC}"
    echo -e " Выходной IP: ${GREEN}$(get_real_exit_ip "1")${NC}"
}

uninstall_ext_vpn() {
    local mode="${1:-}"
    echo -e " Отключение всех внешних туннелей (WG1/WG2/WARP/Psiphon/Opera)..."

    systemctl disable --now awg-quick@extwg1 >/dev/null 2>&1 || true
    systemctl disable --now awg-quick@extwg2 >/dev/null 2>&1 || true
    systemctl disable --now angum-psiphon.service >/dev/null 2>&1 || true
    systemctl disable --now angum-opera.service >/dev/null 2>&1 || true
    rm -f "$PSIPHON_SVC" "$PSIPHON_CONF" "$OPERA_SVC" "$OPERA_CONF"

    ip link delete extwg1 2>/dev/null || true
    ip link delete extwg2 2>/dev/null || true
    cleanup_routing_rules "extwg"
    rm -f "$CONF_DIR/extwg1.conf" /etc/wireguard/extwg1.conf \
          "$CONF_DIR/extwg2.conf" /etc/wireguard/extwg2.conf

    load_settings 2>/dev/null || true
    ACTIVE_EXTWG1_CFG=""
    ACTIVE_EXTWG2_CFG=""
    WARP_ENABLED="off"
    SB_MAIN_POOL="direct"
    SB_SITES_POOL=""
    _normalize_sb_pools
    [ -f "$SETTINGS_CONF" ] && save_settings

    if [ "$mode" != "noreload" ]; then
        reload_active_singbox
        invalidate_exit_ip_cache
        echo -e " ${GREEN}Все внешние туннели отключены.${NC}"
        echo -e " ${GREEN}Маршрутизатор sing-box переведен в режим открытого IP.${NC}"
    fi
}

stop_single_tunnel() {
    local t_name="$1"
    load_settings 2>/dev/null || true
    local pool_key=""
    case "$t_name" in
        opera)
            pool_key="opera"
            systemctl disable --now angum-opera.service >/dev/null 2>&1 || true
            rm -f "$OPERA_SVC" "$OPERA_CONF"
            echo -e " ${YELLOW}Туннель Opera Proxy отключен.${NC}"
            ;;
        psiphon)
            pool_key="psiphon"
            systemctl disable --now angum-psiphon.service >/dev/null 2>&1 || true
            rm -f "$PSIPHON_SVC" "$PSIPHON_CONF"
            echo -e " ${YELLOW}Туннель Psiphon VPN отключен.${NC}"
            ;;
        warp)
            pool_key="warp"
            WARP_ENABLED="off"
            echo -e " ${YELLOW}Туннель Cloudflare WARP отключен.${NC}"
            ;;
        extwg1)
            pool_key="wg1"
            systemctl disable --now awg-quick@extwg1 >/dev/null 2>&1 || true
            ip link delete extwg1 2>/dev/null || true
            cleanup_routing_rules "extwg1"
            rm -f "$CONF_DIR/extwg1.conf" /etc/wireguard/extwg1.conf
            ACTIVE_EXTWG1_CFG=""
            echo -e " ${YELLOW}Туннель внешний WG1 отключен.${NC}"
            ;;
        extwg2)
            pool_key="wg2"
            systemctl disable --now awg-quick@extwg2 >/dev/null 2>&1 || true
            ip link delete extwg2 2>/dev/null || true
            cleanup_routing_rules "extwg2"
            rm -f "$CONF_DIR/extwg2.conf" /etc/wireguard/extwg2.conf
            ACTIVE_EXTWG2_CFG=""
            echo -e " ${YELLOW}Туннель внешний WG2 отключен.${NC}"
            ;;
    esac

    if [ -n "$pool_key" ]; then
        SB_MAIN_POOL=$(_pool_remove_item "${SB_MAIN_POOL:-}" "$pool_key")
        SB_SITES_POOL=$(_pool_remove_item "${SB_SITES_POOL:-}" "$pool_key")
    fi

    local has_op has_psi has_warp has_pr1 has_pr2 rem_tunnels=()
    IFS='|' read -r has_op has_psi has_warp has_pr1 has_pr2 <<< "$(_get_active_tunnels)"
    [ "$has_op" -eq 1 ]   && rem_tunnels+=("opera")
    [ "$has_psi" -eq 1 ]  && rem_tunnels+=("psiphon")
    [ "$has_warp" -eq 1 ] && rem_tunnels+=("warp")
    [ "$has_pr1" -eq 1 ]  && rem_tunnels+=("wg1")
    [ "$has_pr2" -eq 1 ]  && rem_tunnels+=("wg2")

    if [ ${#rem_tunnels[@]} -eq 0 ]; then
        SB_MAIN_POOL="direct"
        SB_SITES_POOL=""
    elif [ -z "$SB_MAIN_POOL" ]; then
        if [ -n "$SB_SITES_POOL" ]; then
            SB_MAIN_POOL="$SB_SITES_POOL"
            SB_SITES_POOL=""
        else
            local IFS=","
            SB_MAIN_POOL="${rem_tunnels[*]}"
        fi
    fi

    _normalize_sb_pools
    save_settings
    reload_active_singbox
}

check_tunnel_connectivity() {
    local iface="$1"
    if [ "$iface" = "sb0" ] && ss -tln 2>/dev/null | grep -q "127.0.0.1:10881"; then
        if curl -fsSL --socks5-hostname 127.0.0.1:10881 --connect-timeout 4 --max-time 6 "http://www.gstatic.com/generate_204" >/dev/null 2>&1; then
            return 0
        fi
        return 1
    fi
    if curl -fsSL --interface "$iface" --connect-timeout 3 --max-time 5 "http://www.gstatic.com/generate_204" >/dev/null 2>&1; then
        return 0
    fi
    if ping -c 2 -W 3 -I "$iface" 8.8.4.4 >/dev/null 2>&1; then
        return 0
    fi
    return 1
}

_probe_active_tunnels_rtt() {
    local has_op="$1" has_psi="$2" has_warp="$3" has_pr1="$4" has_pr2="$5"
    local force="${6:-0}"
    local cache_file="/run/angum-tunnels-rtt.cache"
    local sig="${has_op}${has_psi}${has_warp}${has_pr1}${has_pr2}"
    local now_ts
    now_ts=$(date +%s)

    if [ "$force" != "1" ] && [ -f "$cache_file" ]; then
        local c_ts c_sig c_data
        IFS='#' read -r c_ts c_sig c_data < "$cache_file" 2>/dev/null || true
        if [[ "$c_ts" =~ ^[0-9]+$ ]] && [ "$c_sig" = "$sig" ] && [ -n "$c_data" ] && (( now_ts - c_ts < 10 )); then
            echo "$c_data"
            return 0
        fi
    fi

    local op_mode="http"
    [ -f "$OPERA_CONF" ] && op_mode=$(grep "^OPERA_MODE=" "$OPERA_CONF" 2>/dev/null | cut -d'=' -f2)

    local sb_up=0
    systemctl is-active --quiet angum-singbox.service 2>/dev/null && sb_up=1

    local res
    res=$(python3 - "$has_op" "$has_psi" "$has_warp" "$has_pr1" "$has_pr2" "$op_mode" "$sb_up" << 'PY_EOF' 2>/dev/null || echo "||-1|-1|-1|-1|-1"
import sys, os, re, json, subprocess, urllib.request
from concurrent.futures import ThreadPoolExecutor

has_op, has_psi, has_warp, has_pr1, has_pr2, op_mode, sb_up = sys.argv[1:8]
env_c = dict(os.environ, LC_ALL="C")
PROBE_IP = "8.8.4.4"
PROBE_URL = "http://www.gstatic.com/generate_204"

def is_ok_code(code):
    return code.isdigit() and 200 <= int(code) < 400

def resolve_leaf(proxies, start_tag):
    seen = set()
    cur = start_tag
    while cur and cur not in seen:
        seen.add(cur)
        node = proxies.get(cur)
        if not node:
            break
        nxt = node.get("now", "")
        if not nxt:
            return cur
        cur = nxt
    return cur if cur != start_tag else ""

def get_clash_now():
    if sb_up != "1":
        return "", ""
    try:
        with urllib.request.urlopen("http://127.0.0.1:9090/proxies", timeout=1.0) as resp:
            p = json.loads(resp.read().decode("utf-8")).get("proxies", {})
        m_now = resolve_leaf(p, "main-select") if "main-select" in p else ""
        s_now = resolve_leaf(p, "sites-select") if "sites-select" in p else ""
        return m_now, s_now
    except Exception:
        return "", ""

def probe_wg(iface):
    try:
        r = subprocess.run(
            ["ping", "-c", "1", "-W", "2", "-I", iface, PROBE_IP],
            capture_output=True, text=True, timeout=3, env=env_c
        )
        m = re.search(r"time=([0-9.]+)", r.stdout)
        if m:
            return max(1, int(round(float(m.group(1)))))
    except Exception:
        pass
    try:
        r = subprocess.run(
            ["curl", "-s", "--interface", iface, "-o", "/dev/null",
             "-w", "%{http_code} %{time_connect}",
             "--connect-timeout", "2", "--max-time", "3",
             PROBE_URL],
            capture_output=True, text=True, timeout=4, env=env_c
        )
        parts = r.stdout.strip().split()
        if len(parts) == 2 and is_ok_code(parts[0]):
            return max(1, int(round(float(parts[1]) * 1000.0)))
    except Exception:
        pass
    return 0

def probe_proxy(proxy_args, url):
    try:
        cmd = [
            "curl", "-s", *proxy_args, "-o", "/dev/null",
            "-w", "%{http_code} %{num_connects} %{time_pretransfer} %{time_starttransfer}\n",
            "--connect-timeout", "2", "--max-time", "4",
            url, url
        ]
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=5, env=env_c)
        valid = []
        for line in r.stdout.splitlines():
            parts = line.strip().split()
            if len(parts) == 4 and is_ok_code(parts[0]):
                valid.append((int(parts[1]), float(parts[2]), float(parts[3])))
        if not valid:
            return 0
        for num_conn, t_pre, t_start in reversed(valid):
            if num_conn == 0 and t_start > 0:
                return max(1, int(round(t_start * 1000.0)))
        _, t_pre, t_start = valid[-1]
        ms = (t_start - t_pre) * 1000.0 if (t_start > t_pre and t_pre > 0.003) else (t_start * 1000.0)
        return max(1, int(round(ms)))
    except Exception:
        return 0

tasks = {}
results = {"op": -1, "psi": -1, "warp": -1, "pr1": -1, "pr2": -1}

with ThreadPoolExecutor(max_workers=6) as ex:
    f_clash = ex.submit(get_clash_now)
    if has_op == "1":
        op_args = ["--socks5-hostname", "127.0.0.1:18080"] if op_mode == "socks5" else ["-x", "http://127.0.0.1:18080"]
        tasks["op"] = ex.submit(probe_proxy, op_args, PROBE_URL)
    if has_psi == "1":
        tasks["psi"] = ex.submit(probe_proxy, ["--socks5-hostname", "127.0.0.1:1081"], PROBE_URL)
    if has_warp == "1":
        tasks["warp"] = ex.submit(probe_proxy, ["--socks5-hostname", "127.0.0.1:10882"], PROBE_URL)
    if has_pr1 == "1":
        tasks["pr1"] = ex.submit(probe_wg, "extwg1")
    if has_pr2 == "1":
        tasks["pr2"] = ex.submit(probe_wg, "extwg2")

    m_now, s_now = f_clash.result()
    for k, fut in tasks.items():
        results[k] = fut.result()

print(f"{m_now}|{s_now}|{results['op']}|{results['psi']}|{results['warp']}|{results['pr1']}|{results['pr2']}")
PY_EOF
    )

    _write_cache_atomic "$cache_file" "${now_ts}#${sig}#${res}" || true
    echo "$res"
}

tunnels_management_menu() {
    while true; do
        clear
        load_settings 2>/dev/null || true
        local act_op act_psi act_warp act_pr1 act_pr2
        IFS='|' read -r act_op act_psi act_warp act_pr1 act_pr2 <<< "$(_get_active_tunnels)"

        local _m _s d_op="-1" d_psi="-1" d_warp="-1" d_pr1="-1" d_pr2="-1"
        if (( act_op + act_psi + act_warp + act_pr1 + act_pr2 > 0 )); then
            IFS='|' read -r _m _s d_op d_psi d_warp d_pr1 d_pr2 <<< "$(_probe_active_tunnels_rtt "$act_op" "$act_psi" "$act_warp" "$act_pr1" "$act_pr2")"
        fi

        local b_op="" b_psi="" b_warp="" b_pr1="" b_pr2=""
        [[ "$d_op" =~ ^[0-9]+$ ]]   && { (( d_op > 0 ))   && b_op=" ${CYAN}[${d_op} мс]${NC}"     || b_op=" ${RED}[Нет пинга]${NC}"; }
        [[ "$d_psi" =~ ^[0-9]+$ ]]  && { (( d_psi > 0 ))  && b_psi=" ${CYAN}[${d_psi} мс]${NC}"   || b_psi=" ${RED}[Нет пинга]${NC}"; }
        [[ "$d_warp" =~ ^[0-9]+$ ]] && { (( d_warp > 0 )) && b_warp=" ${CYAN}[${d_warp} мс]${NC}" || b_warp=" ${RED}[Нет пинга]${NC}"; }
        [[ "$d_pr1" =~ ^[0-9]+$ ]]  && { (( d_pr1 > 0 ))  && b_pr1=" ${CYAN}[${d_pr1} мс]${NC}"   || b_pr1=" ${RED}[Нет пинга]${NC}"; }
        [[ "$d_pr2" =~ ^[0-9]+$ ]]  && { (( d_pr2 > 0 ))  && b_pr2=" ${CYAN}[${d_pr2} мс]${NC}"   || b_pr2=" ${RED}[Нет пинга]${NC}"; }

        local st_op="${YELLOW}ВЫКЛ${NC}"
        [ "$act_op" -eq 1 ] && st_op="${GREEN}ВКЛ (${OPERA_COUNTRY:-EU})${NC}${b_op}"

        local st_psi="${YELLOW}ВЫКЛ${NC}"
        [ "$act_psi" -eq 1 ] && st_psi="${GREEN}ВКЛ (${PSIPHON_COUNTRY:-CZ})${NC}${b_psi}"

        local w_ep="" st_warp="${YELLOW}ВЫКЛ${NC}"
        if [ "$act_warp" -eq 1 ]; then
            w_ep=$(python3 -c 'import sys,json; d=json.load(open(sys.argv[1])); print(d.get("endpoint_ip",""), d.get("endpoint_port",""), sep=":")' "$WARP_CONF" 2>/dev/null)
            st_warp="${GREEN}ВКЛ (${w_ep:-авто})${NC}${b_warp}"
        fi

        local st_pr1="${YELLOW}ВЫКЛ${NC}"
        [ "$act_pr1" -eq 1 ] && st_pr1="${GREEN}ВКЛ (${ACTIVE_EXTWG1_CFG:-wg1})${NC}${b_pr1}"

        local st_pr2="${YELLOW}ВЫКЛ${NC}"
        [ "$act_pr2" -eq 1 ] && st_pr2="${GREEN}ВКЛ (${ACTIVE_EXTWG2_CFG:-wg2})${NC}${b_pr2}"

        local tr_op tr_psi tr_warp tr_pr1 tr_pr2
        IFS='#' read -r tr_op tr_psi tr_warp tr_pr1 tr_pr2 <<< "$(get_all_tunnels_traffic)"

        echo -e "${CYAN}=========================================================${NC}"
        echo -e " Управление туннелями, странами и трафиком"
        echo -e "${CYAN}=========================================================${NC}"
        echo -e " ${YELLOW}1.${NC} Opera Proxy   $st_op"
        echo -e "    трафик: ${CYAN}${tr_op}${NC}"
        echo -e " ${YELLOW}2.${NC} Psiphon VPN   $st_psi"
        echo -e "    трафик: ${CYAN}${tr_psi}${NC}"
        echo -e " ${YELLOW}3.${NC} WARP CF       $st_warp"
        echo -e "    трафик: ${CYAN}${tr_warp}${NC}"
        echo -e " ${YELLOW}4.${NC} Внешний WG1   $st_pr1"
        echo -e "    трафик: ${CYAN}${tr_pr1}${NC}"
        echo -e " ${YELLOW}5.${NC} Внешний WG2   $st_pr2"
        echo -e "    трафик: ${CYAN}${tr_pr2}${NC}"
        echo -e "${CYAN}=========================================================${NC}"
        echo -e " ${YELLOW}[1-5]${NC} Включить / Настроить / Отключить туннель"
        echo -e " ${YELLOW}[D]${NC}   ${RED}Отключить ВСЕ туннели (Открытый IP)${NC}"
        echo -e " ${YELLOW}[R]${NC}   Обновить   ${YELLOW}[0]${NC} Назад в конструктор"
        echo -e "${CYAN}=========================================================${NC}"

        local t_opt sub_opt
        read -r -p " Выберите действие (1-5, D, R, 0): " t_opt
        case "${t_opt:-0}" in
            1)
                if [ "$act_op" -eq 1 ]; then
                    echo -e "\n ${CYAN}Opera Proxy (${OPERA_COUNTRY:-EU}):${NC}"
                    echo " 1. Сменить регион (EU / AM / AS)"
                    echo -e " 2. ${RED}Отключить Opera Proxy${NC}"
                    echo " 0. Отмена"
                    read -r -p " Выбор (0-2, Enter - 1): " sub_opt
                    case "${sub_opt:-1}" in
                        1) change_opera_country; read -r -p " Нажмите Enter..." ;;
                        2) stop_single_tunnel "opera"; sleep 1 ;;
                    esac
                else
                    install_opera_proxy
                    read -r -p " Нажмите Enter..."
                fi
                ;;
            2)
                if [ "$act_psi" -eq 1 ]; then
                    echo -e "\n ${CYAN}Psiphon VPN (${PSIPHON_COUNTRY:-CZ}):${NC}"
                    echo " 1. Сменить страну"
                    echo -e " 2. ${RED}Отключить Psiphon VPN${NC}"
                    echo " 0. Отмена"
                    read -r -p " Выбор (0-2, Enter - 1): " sub_opt
                    case "${sub_opt:-1}" in
                        1) change_psiphon_country; read -r -p " Нажмите Enter..." ;;
                        2) stop_single_tunnel "psiphon"; sleep 1 ;;
                    esac
                else
                    install_psiphon_vpn
                    read -r -p " Нажмите Enter..."
                fi
                ;;
            3)
                if [ "$act_warp" -eq 1 ]; then
                    echo -e "\n ${CYAN}Cloudflare WARP (${w_ep:-авто}):${NC}"
                    echo " 1. Подобрать лучший IP (без сброса ключей)"
                    echo " 2. Перегенерировать аккаунт и подобрать IP"
                    echo -e " 3. ${RED}Отключить Cloudflare WARP${NC}"
                    echo " 0. Отмена"
                    read -r -p " Выбор (0-3, Enter - 1): " sub_opt
                    case "${sub_opt:-1}" in
                        1) reprobe_warp_endpoint; read -r -p " Нажмите Enter..." ;;
                        2) install_warp_tunnel "1"; read -r -p " Нажмите Enter..." ;;
                        3) stop_single_tunnel "warp"; sleep 1 ;;
                    esac
                else
                    install_warp_tunnel "0"
                    read -r -p " Нажмите Enter..."
                fi
                ;;
            4)
                if [ "$act_pr1" -eq 1 ]; then
                    echo -e "\n ${CYAN}Внешний WG1 (${ACTIVE_EXTWG1_CFG:-wg1}):${NC}"
                    echo " 1. Сменить или добавить профиль WG1"
                    echo -e " 2. ${RED}Отключить Внешний WG1${NC}"
                    echo " 0. Отмена"
                    read -r -p " Выбор (0-2, Enter - 1): " sub_opt
                    case "${sub_opt:-1}" in
                        1) install_ext_vpn "1"; read -r -p " Нажмите Enter..." ;;
                        2) stop_single_tunnel "extwg1"; sleep 1 ;;
                    esac
                else
                    install_ext_vpn "1"
                    read -r -p " Нажмите Enter..."
                fi
                ;;
            5)
                if [ "$act_pr2" -eq 1 ]; then
                    echo -e "\n ${CYAN}Внешний WG2 (${ACTIVE_EXTWG2_CFG:-wg2}):${NC}"
                    echo " 1. Сменить или добавить профиль WG2"
                    echo -e " 2. ${RED}Отключить Внешний WG2${NC}"
                    echo " 0. Отмена"
                    read -r -p " Выбор (0-2, Enter - 1): " sub_opt
                    case "${sub_opt:-1}" in
                        1) install_ext_vpn "2"; read -r -p " Нажмите Enter..." ;;
                        2) stop_single_tunnel "extwg2"; sleep 1 ;;
                    esac
                else
                    install_ext_vpn "2"
                    read -r -p " Нажмите Enter..."
                fi
                ;;
            d|D)
                local d_conf
                echo -e "\n ${RED}ВНИМАНИЕ: Все туннели будут отключены (Открытый IP VPS)!${NC}"
                read -r -p " Продолжить? (y/N): " d_conf
                if [[ "$d_conf" =~ ^[yY]$ ]]; then
                    uninstall_ext_vpn
                    read -r -p " Нажмите Enter..."
                fi
                ;;
            r|R) invalidate_exit_ip_cache ;;
            0) return ;;
            *) echo -e " ${RED}Неверный выбор!${NC}"; sleep 1 ;;
        esac
    done
}

update_psiphon_resources() {
    mkdir -p "$PSIPHON_DIR"
    chmod 700 "$PSIPHON_DIR"

    local arch psiphon_arch
    arch=$(uname -m)
    case "$arch" in
        x86_64) psiphon_arch="x86_64" ;;
        aarch64|arm64) psiphon_arch="arm64" ;;
        *)
            echo -e "${RED} Архитектура $arch не поддерживается Psiphon.${NC}"
            return 1
            ;;
    esac

    echo -e "       Загрузка свежей сборки:"
    echo -e "       psiphon-tunnel-core ($psiphon_arch)..."
    local tmp_bin="${PSIPHON_BIN}.tmp.$$"
    if ! curl -fsSL --connect-timeout 10 --max-time 120 \
        "https://raw.githubusercontent.com/Psiphon-Labs/psiphon-tunnel-core-binaries/master/linux/psiphon-tunnel-core-${psiphon_arch}" \
        -o "$tmp_bin"; then
        echo -e "${RED} Ошибка загрузки psiphon-tunnel-core!${NC}"
        rm -f "$tmp_bin"
        return 1
    fi
    chmod 700 "$tmp_bin"
    if ! "$tmp_bin" -version >/dev/null 2>&1 && ! "$tmp_bin" -h 2>&1 | grep -qi "config"; then
        echo -e "${RED} Ошибка: скачанный бинарник psiphon-tunnel-core поврежден или не запускается! Обновление отменено.${NC}"
        rm -f "$tmp_bin"
        return 1
    fi
    mv -f "$tmp_bin" "$PSIPHON_BIN"

    local psi_sha
    psi_sha=$(get_remote_git_sha "https://github.com/Psiphon-Labs/psiphon-tunnel-core-binaries.git")
    [ -n "$psi_sha" ] && set_resource_version "PSIPHON_SHA" "$psi_sha"

    local psiphon_bak="$PSIPHON_DIR/psiphon.config.bak"
    if [ -s "$PSIPHON_CONF" ] && python3 -m json.tool "$PSIPHON_CONF" >/dev/null 2>&1; then
        cp -f "$PSIPHON_CONF" "$psiphon_bak"
        chmod 600 "$psiphon_bak"
    fi

    local tmp_cfg="${PSIPHON_CONF}.base.$$"
    _validate_psiphon_cfg_json() {
        python3 - "$1" << 'PY_PSI_VAL' >/dev/null 2>&1
import sys, json
with open(sys.argv[1], "r", encoding="utf-8") as f:
    d = json.load(f)
assert isinstance(d, dict)
assert isinstance(d.get("PropagationChannelId"), str) and len(d["PropagationChannelId"]) >= 8
assert isinstance(d.get("SponsorId"), str) and len(d["SponsorId"]) >= 8
forbidden = {"UpstreamProxyUrl", "UpstreamProxyURL", "ProxyUrl", "CustomHeaders"}
assert not (forbidden & set(d.keys()))
PY_PSI_VAL
    }
    if ( curl -fsSL --connect-timeout 10 --max-time 30 \
            "https://raw.githubusercontent.com/SpherionOS/PsiphonLinux/main/psiphon.config" -o "$tmp_cfg" 2>/dev/null || \
         curl -fsSL --connect-timeout 10 --max-time 30 \
            "https://raw.githubusercontent.com/IRNova/Nova-Server/main/psiphon.config" -o "$tmp_cfg" 2>/dev/null ) && \
       _validate_psiphon_cfg_json "$tmp_cfg"; then
        cp -f "$tmp_cfg" "$psiphon_bak"
        chmod 600 "$psiphon_bak"
        mv -f "$tmp_cfg" "$PSIPHON_CONF"
        apply_psiphon_country_config
    else
        rm -f "$tmp_cfg"
        if [ -s "$psiphon_bak" ] && python3 -m json.tool "$psiphon_bak" >/dev/null 2>&1; then
            echo -e "${YELLOW} Внешние зеркала psiphon.config недоступны — восстановлена локальная резервная копия.${NC}"
            cp -f "$psiphon_bak" "$PSIPHON_CONF"
            chmod 600 "$PSIPHON_CONF"
            apply_psiphon_country_config
        elif [ -s "$PSIPHON_CONF" ]; then
            echo -e "${YELLOW} Внешние зеркала psiphon.config недоступны — оставлен текущий локальный конфиг.${NC}"
            apply_psiphon_country_config
        else
            echo -e "${RED} Ошибка загрузки базового psiphon.config и локальный бэкап отсутствует!${NC}"
            return 1
        fi
    fi

    if systemctl is-active --quiet angum-psiphon.service; then
        echo -e "${CYAN} Перезапуск активной службы Psiphon VPN...${NC}"
        systemctl restart angum-psiphon.service
        sleep 2
        reload_active_singbox >/dev/null 2>&1 || true
        invalidate_exit_ip_cache
    fi
    echo -e "       ${GREEN}Ресурсы Psiphon VPN успешно обновлены!${NC}"
}
