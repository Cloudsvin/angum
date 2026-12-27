#!/bin/bash
# Angum — Sing-box Router, Pools, WARP, Psiphon, Opera, ExtWG, Geo & Watchdog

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

_fill_missing_main_pool_from_active() {
    local has_op has_psi has_warp has_pr1 has_pr2
    IFS='|' read -r has_op has_psi has_warp has_pr1 has_pr2 <<< "$(_get_active_tunnels)"
    local found=()
    [ "$has_op" -eq 1 ] && found+=("opera")
    [ "$has_psi" -eq 1 ] && found+=("psiphon")
    [ "$has_warp" -eq 1 ] && found+=("warp")
    [ "$has_pr1" -eq 1 ] && found+=("wg1")
    [ "$has_pr2" -eq 1 ] && found+=("wg2")
    if [ ${#found[@]} -gt 0 ]; then
        local IFS=","
        SB_MAIN_POOL="${found[*]}"
    else
        SB_MAIN_POOL="direct"
    fi
    _normalize_sb_pools
    save_settings
}

_warm_singbox_urltest() {
    python3 - << 'PY_WARM' >/dev/null 2>&1 || true
import json, urllib.request, urllib.parse
from concurrent.futures import ThreadPoolExecutor

base = "http://127.0.0.1:9090"
probe_url = urllib.parse.quote("http://www.gstatic.com/generate_204", safe="")

try:
    with urllib.request.urlopen(f"{base}/proxies", timeout=2.0) as r:
        proxies = json.loads(r.read().decode("utf-8")).get("proxies", {})
except Exception:
    proxies = {}

groups = [g for g in ("main-pool-auto", "sites-pool-auto", "main-udp-auto", "sites-udp-auto") if g in proxies]

def warm(g):
    url = f"{base}/group/{g}/delay?url={probe_url}&timeout=3000"
    try:
        with urllib.request.urlopen(url, timeout=4.0) as resp:
            resp.read()
    except Exception:
        pass

if groups:
    with ThreadPoolExecutor(max_workers=len(groups)) as ex:
        list(ex.map(warm, groups))
PY_WARM
}

ensure_wg_render_helper() {
    local helper="$WORKDIR/render_wg.sh"
    mkdir -p "$WORKDIR" && chmod 700 "$WORKDIR"
    if [ -x "$helper" ] && grep -q "angum_extwg1_nat" "$helper" 2>/dev/null; then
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
    print "PostUp = nft \"add chain ip " ntbl " postrouting { type nat hook postrouting priority 100; policy accept; }\""
    print "PostUp = nft \"add rule ip " ntbl " postrouting oifname %i tcp flags syn / syn,rst tcp option maxseg size set rt mtu\""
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

get_real_exit_ip() {
    local force="${1:-0}"
    load_settings 2>/dev/null || true
    local wan_if
    wan_if=$(get_wan_interface)

    local has_op has_psi has_warp has_pr1 has_pr2
    IFS='|' read -r has_op has_psi has_warp has_pr1 has_pr2 <<< "$(_get_active_tunnels)"

    local eff_main
    eff_main=$(_pool_filter_active "${SB_MAIN_POOL:-}" "$has_op" "$has_psi" "$has_warp" "$has_pr1" "$has_pr2")

    if [ -z "$eff_main" ]; then
        echo "Блокировка (Kill Switch)"
        return 0
    fi

    local sb_m_now=""
    if [[ "$eff_main" == *,* ]]; then
        local rtt_cache="/run/angum-tunnels-rtt.cache" now_chk
        now_chk=$(date +%s)
        if [ "$force" != "1" ] && [ -f "$rtt_cache" ]; then
            local r_ts r_sig r_data
            IFS='#' read -r r_ts r_sig r_data < "$rtt_cache" 2>/dev/null || true
            if [[ "$r_ts" =~ ^[0-9]+$ ]] && (( now_chk - r_ts < 15 )); then
                IFS='|' read -r sb_m_now _ <<< "$r_data"
            fi
        fi
        if [ -z "$sb_m_now" ]; then
            sb_m_now=$(curl -fsSL --connect-timeout 1 --max-time 2 "http://127.0.0.1:9090/proxies" 2>/dev/null | python3 -c '
import sys, json
p = json.load(sys.stdin).get("proxies", {})
seen, cur = set(), "main-select"
while cur and cur not in seen:
    seen.add(cur)
    nxt = (p.get(cur) or {}).get("now", "")
    if not nxt:
        print("" if cur == "main-select" else cur)
        break
    cur = nxt
' 2>/dev/null || true)
        fi
    fi

    local route_tag="m_${eff_main}_${sb_m_now:-single}_w${has_warp}_o${has_op}_${OPERA_COUNTRY:-EU}_p${has_psi}_${PSIPHON_COUNTRY:-CZ}_g${has_pr1}${has_pr2}"
    local tun_label="Direct (${wan_if})"
    if [ "$eff_main" != "direct" ]; then
        if [[ "$eff_main" == *,* ]]; then
            case "$sb_m_now" in
                opera-out)   tun_label="Opera [сплит]: ${OPERA_COUNTRY:-EU}" ;;
                psiphon-out) tun_label="Psiphon [сплит]: ${PSIPHON_COUNTRY:-CZ}" ;;
                warp-out)    tun_label="WARP [сплит]" ;;
                extwg1-out)  tun_label="WG1 [сплит]: ${ACTIVE_EXTWG1_CFG:-wg1}" ;;
                extwg2-out) tun_label="WG2 [сплит]: ${ACTIVE_EXTWG2_CFG:-wg2}" ;;
                *)
                    local parts=() k
                    IFS=',' read -ra _marr <<< "$eff_main"
                    for k in "${_marr[@]}"; do
                        case "$k" in
                            opera)   parts+=("Opera") ;;
                            psiphon) parts+=("Psiphon") ;;
                            warp)    parts+=("WARP") ;;
                            wg1)     parts+=("WG1") ;;
                            wg2)     parts+=("WG2") ;;
                        esac
                    done
                    local IFS="+"
                    tun_label="${parts[*]}"
                    ;;
            esac
        else
            case "$eff_main" in
                opera)   tun_label="Opera: ${OPERA_COUNTRY:-EU}" ;;
                psiphon) tun_label="Psiphon: ${PSIPHON_COUNTRY:-CZ}" ;;
                warp)    tun_label="WARP" ;;
                wg1)     tun_label="WG1: ${ACTIVE_EXTWG1_CFG:-wg1}" ;;
                wg2)     tun_label="WG2: ${ACTIVE_EXTWG2_CFG:-wg2}" ;;
                *)       tun_label="$eff_main" ;;
            esac
        fi
    fi

    local now_ts
    now_ts=$(date +%s)
    if [ "$force" != "1" ] && [ -f "$EXIT_IP_CACHE" ]; then
        local c_ts c_tag c_ip c_cc
        read -r c_ts c_tag c_ip c_cc < "$EXIT_IP_CACHE" 2>/dev/null || true
        if [[ "$c_ts" =~ ^[0-9]+$ ]] && [ "$c_tag" = "$route_tag" ] && [ -n "$c_ip" ] && (( now_ts - c_ts < 180 )); then
            echo "${c_ip} (${c_cc:-??} | ${tun_label})"
            return 0
        fi
    fi

    local out_ip=""
    if ss -tln 2>/dev/null | grep -q "127.0.0.1:10881"; then
        out_ip=$(curl -s --socks5-hostname 127.0.0.1:10881 --connect-timeout 3 --max-time 4 --ipv4 https://api.ipify.org 2>/dev/null || \
                 curl -s --socks5-hostname 127.0.0.1:10881 --connect-timeout 3 --max-time 4 --ipv4 https://ifconfig.me 2>/dev/null || true)
    elif ip link show sb0 >/dev/null 2>&1; then
        out_ip=$(curl -s --interface sb0 --connect-timeout 3 --max-time 4 --ipv4 https://api.ipify.org 2>/dev/null || \
                 curl -s --interface sb0 --connect-timeout 3 --max-time 4 --ipv4 https://ifconfig.me 2>/dev/null || true)
    fi

    if ! [[ "$out_ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && [ "$eff_main" = "direct" ]; then
        out_ip=$(curl -s --interface "$wan_if" --connect-timeout 2 --max-time 3 --ipv4 https://api.ipify.org 2>/dev/null || \
                 curl -s --interface "$wan_if" --connect-timeout 2 --max-time 3 --ipv4 https://ifconfig.me 2>/dev/null || true)
    fi

    if [[ "$out_ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        local cc
        cc=$(get_ip_country_code "$out_ip")
        _write_cache_atomic "$EXIT_IP_CACHE" "$now_ts $route_tag $out_ip $cc" || true
        echo "${out_ip} (${cc} | ${tun_label})"
    else
        echo "Нет связи (${tun_label})"
    fi
}

get_secondary_exit_ip() {
    local force="${1:-0}"
    load_settings 2>/dev/null || true

    local has_op has_psi has_warp has_pr1 has_pr2
    IFS='|' read -r has_op has_psi has_warp has_pr1 has_pr2 <<< "$(_get_active_tunnels)"

    local eff_main eff_sites
    eff_main=$(_pool_filter_active "${SB_MAIN_POOL:-}" "$has_op" "$has_psi" "$has_warp" "$has_pr1" "$has_pr2")
    eff_sites=$(_pool_filter_active "${SB_SITES_POOL:-}" "$has_op" "$has_psi" "$has_warp" "$has_pr1" "$has_pr2")

    if [ -z "$eff_main" ] || [ -z "$eff_sites" ] || [ "$eff_sites" = "$eff_main" ]; then
        return 0
    fi

    local sites_arr=()
    IFS=',' read -ra sites_arr <<< "$eff_sites"
    local pick_key="${sites_arr[0]}"
    local split_suffix=""

    if [ ${#sites_arr[@]} -ge 2 ]; then
        local sb_s_now="" rtt_cache="/run/angum-tunnels-rtt.cache" now_chk
        now_chk=$(date +%s)
        if [ "$force" != "1" ] && [ -f "$rtt_cache" ]; then
            local r_ts r_sig r_data _rm
            IFS='#' read -r r_ts r_sig r_data < "$rtt_cache" 2>/dev/null || true
            if [[ "$r_ts" =~ ^[0-9]+$ ]] && (( now_chk - r_ts < 15 )); then
                IFS='|' read -r _rm sb_s_now _ <<< "$r_data"
            fi
        fi
        if [ -z "$sb_s_now" ]; then
            sb_s_now=$(curl -fsSL --connect-timeout 1 --max-time 2 "http://127.0.0.1:9090/proxies/sites-pool-auto" 2>/dev/null | python3 -c 'import sys,json; print(json.load(sys.stdin).get("now",""))' 2>/dev/null || true)
        fi
        case "$sb_s_now" in
            opera-out)   _pool_has "$eff_sites" "opera"   && pick_key="opera" ;;
            psiphon-out) _pool_has "$eff_sites" "psiphon" && pick_key="psiphon" ;;
            warp-out)    _pool_has "$eff_sites" "warp"    && pick_key="warp" ;;
            extwg1-out)  _pool_has "$eff_sites" "wg1"     && pick_key="wg1" ;;
            extwg2-out) _pool_has "$eff_sites" "wg2"     && pick_key="wg2" ;;
        esac
        split_suffix=" [сплит]"
    fi

    local curl_args="" target_lbl="" cache_key=""
    case "$pick_key" in
        wg1)
            curl_args="--interface extwg1"
            target_lbl="WG1${split_suffix}: ${ACTIVE_EXTWG1_CFG:-wg1}"
            cache_key="wg1_${ACTIVE_EXTWG1_CFG:-wg1}"
            ;;
        wg2)
            curl_args="--interface extwg2"
            target_lbl="WG2${split_suffix}: ${ACTIVE_EXTWG2_CFG:-wg2}"
            cache_key="wg2_${ACTIVE_EXTWG2_CFG:-wg2}"
            ;;
        warp)
            curl_args="--socks5-hostname 127.0.0.1:10882"
            target_lbl="WARP${split_suffix}"
            cache_key="warp"
            ;;
        psiphon)
            curl_args="--socks5-hostname 127.0.0.1:1081"
            target_lbl="Psiphon${split_suffix}: ${PSIPHON_COUNTRY:-CZ}"
            cache_key="psiphon_${PSIPHON_COUNTRY:-CZ}"
            ;;
        opera)
            curl_args=$(_opera_curl_arg)
            target_lbl="Opera${split_suffix}: ${OPERA_COUNTRY:-EU}"
            cache_key="opera_${OPERA_COUNTRY:-EU}"
            ;;
        direct)
            local wan_if
            wan_if=$(get_wan_interface)
            curl_args="--interface $wan_if"
            target_lbl="Direct (${wan_if})"
            cache_key="direct_${wan_if}"
            ;;
        *) return 0 ;;
    esac

    local cache_f="/run/angum-exit-ip-sec.cache"
    local now_ts
    now_ts=$(date +%s)
    if [ "$force" != "1" ] && [ -f "$cache_f" ]; then
        local c_ts c_key c_ip c_cc
        read -r c_ts c_key c_ip c_cc < "$cache_f" 2>/dev/null || true
        if [[ "$c_ts" =~ ^[0-9]+$ ]] && [ "$c_key" = "$cache_key" ] && [ -n "$c_ip" ] && (( now_ts - c_ts < 180 )); then
            echo "${c_ip} (${c_cc:-??} | ${target_lbl})"
            return 0
        fi
    fi

    local sec_ip=""
    # shellcheck disable=SC2086
    sec_ip=$(curl -s $curl_args --connect-timeout 2 --max-time 3 --ipv4 https://api.ipify.org 2>/dev/null || \
             curl -s $curl_args --connect-timeout 2 --max-time 3 --ipv4 https://ifconfig.me 2>/dev/null || true)
    if [[ "$sec_ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        local cc
        cc=$(get_ip_country_code "$sec_ip")
        _write_cache_atomic "$cache_f" "$now_ts $cache_key $sec_ip $cc" || true
        echo "${sec_ip} (${cc} | ${target_lbl})"
    else
        echo "Нет ответа (${target_lbl})"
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

remove_ext_watchdog() {
    systemctl disable --now angum-watchdog.timer >/dev/null 2>&1 || true
    systemctl stop angum-watchdog.service >/dev/null 2>&1 || true
    rm -f "$WATCHDOG_TMR" "$WATCHDOG_SVC" "$WATCHDOG_SCRIPT"
    systemctl daemon-reload 2>/dev/null || true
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

install_warp_tunnel() {
    local force="${1:-0}"
    load_settings 2>/dev/null || true

    ensure_singbox_bin "0" || return 1
    ensure_warp_config "$force" || return 1

    WARP_ENABLED="on"
    save_settings
    _auto_update_sb_mode_on_tunnel_add "warp"
    reload_active_singbox

    local ep_str
    ep_str=$(python3 -c 'import sys,json; d=json.load(open(sys.argv[1])); print(d.get("endpoint_ip",""), d.get("endpoint_port",""), sep=":")' "$WARP_CONF" 2>/dev/null || echo "188.114.97.1:2408")
    echo -e " ${GREEN}Туннель WARP: ${YELLOW}${ep_str}${GREEN} активирован в Sing-box!${NC}"
    return 0
}

reprobe_warp_endpoint() {
    if [ ! -s "$WARP_CONF" ]; then
        echo -e " ${YELLOW}Профиль WARP не найден — выполняется стандартная настройка...${NC}"
        install_warp_tunnel "0"
        return $?
    fi

    local p_res p_err
    p_res=$(_probe_warp_endpoint "$WARP_CONF" "0" | tail -n 1)
    if [[ "$p_res" == OK\|* ]]; then
        echo -e " ${GREEN}Подобран лучший Endpoint WARP: ${YELLOW}${p_res#OK|}${NC}"
        reload_active_singbox
        echo -e " Выходной IP: ${GREEN}$(get_real_exit_ip "1")${NC}"
        return 0
    else
        p_err="${p_res#FAIL|}"
        echo -e " ${YELLOW}Не удалось найти более быстрый узел WARP${p_err:+ (${p_err})}. Текущий Endpoint сохранен.${NC}"
        return 1
    fi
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

_auto_update_sb_mode_on_tunnel_add() {
    local added_tunnel="$1"
    load_settings 2>/dev/null || true

    local has_op has_psi has_warp _pr1 _pr2
    IFS='|' read -r has_op has_psi has_warp _pr1 _pr2 <<< "$(_get_active_tunnels)"
    local has_main_non_wg=$(( has_op + has_psi + has_warp ))

    case "$added_tunnel" in
        opera|psiphon|warp)
            SB_MAIN_POOL=$(_pool_add_item "${SB_MAIN_POOL:-}" "$added_tunnel")
            ;;
        extwg1)
            if (( has_main_non_wg > 0 )) && [ "${SB_MAIN_POOL:-}" != "direct" ]; then
                SB_SITES_POOL=$(_pool_add_item "${SB_SITES_POOL:-}" "wg1")
            else
                SB_MAIN_POOL=$(_pool_add_item "${SB_MAIN_POOL:-}" "wg1")
            fi
            ;;
        extwg2)
            if (( has_main_non_wg > 0 )) && [ "${SB_MAIN_POOL:-}" != "direct" ]; then
                SB_SITES_POOL=$(_pool_add_item "${SB_SITES_POOL:-}" "wg2")
            else
                SB_MAIN_POOL=$(_pool_add_item "${SB_MAIN_POOL:-}" "wg2")
            fi
            ;;
    esac

    _normalize_sb_pools
    save_settings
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

ensure_singbox_bin() {
    local force="${1:-0}"
    mkdir -p "$WORKDIR"
    chmod 700 "$WORKDIR"

    if [ -x "$SINGBOX_BIN" ] && [ "$force" != "1" ]; then
        return 0
    fi

    local arch sb_arch
    arch=$(uname -m)
    case "$arch" in
        x86_64) sb_arch="amd64" ;;
        aarch64|arm64) sb_arch="arm64" ;;
        *)
            echo -e "${RED}Ошибка: Архитектура $arch не поддерживается Sing-box.${NC}"
            return 1
            ;;
    esac

    echo -e "       Загрузка Sing-box ($sb_arch) с GitHub..."
    local remote_tag ver dl_url
    remote_tag=$(get_remote_github_tag "SagerNet/sing-box")
    if [ -z "$remote_tag" ]; then
        if [ -x "$SINGBOX_BIN" ]; then
            echo -e "${YELLOW} Предупреждение: не удалось определить версию Sing-box с GitHub. Обновление отменено (даунгрейд предотвращен).${NC}"
            return 1
        fi
        remote_tag="v1.12.12"
    fi
    ver="${remote_tag#v}"
    dl_url="https://github.com/SagerNet/sing-box/releases/download/${remote_tag}/sing-box-${ver}-linux-${sb_arch}.tar.gz"

    local tmp_dir
    tmp_dir=$(mktemp -d "$SESSION_TMP/singbox.XXXXXX") || return 1
    if ! curl -fsSL --connect-timeout 10 --max-time 120 "$dl_url" -o "$tmp_dir/singbox.tar.gz"; then
        echo -e "${RED} Ошибка загрузки sing-box ($dl_url)!${NC}"
        rm -rf "$tmp_dir"
        return 1
    fi

    if ! tar -xzf "$tmp_dir/singbox.tar.gz" -C "$tmp_dir" 2>/dev/null; then
        echo -e "${RED} Ошибка распаковки архива sing-box!${NC}"
        rm -rf "$tmp_dir"
        return 1
    fi

    local found_bin
    found_bin=$(find "$tmp_dir" -type f -name "sing-box" | head -n 1)
    if [ -z "$found_bin" ]; then
        echo -e "${RED} Бинарный файл Sing-box не найден в архиве!${NC}"
        rm -rf "$tmp_dir"
        return 1
    fi

    local new_bin="${SINGBOX_BIN}.new.$$"
    local bak_bin="${SINGBOX_BIN}.bak.$$"
    cp -f "$found_bin" "$new_bin"
    chmod 700 "$new_bin"
    rm -rf "$tmp_dir"

    if ! "$new_bin" version >/dev/null 2>&1; then
        echo -e "${RED} Ошибка: скачанный бинарник sing-box не запускается! Обновление отменено.${NC}"
        rm -f "$new_bin"
        return 1
    fi

    local had_old=0 was_active=0
    if [ -x "$SINGBOX_BIN" ]; then
        cp -f "$SINGBOX_BIN" "$bak_bin"
        chmod 700 "$bak_bin"
        had_old=1
    fi
    systemctl is-active --quiet angum-singbox.service 2>/dev/null && was_active=1

    mv -f "$new_bin" "$SINGBOX_BIN"

    if [ -f "$SINGBOX_CONF" ]; then
        generate_singbox_config
        local chk_err
        if ! chk_err=$("$SINGBOX_BIN" check -c "$SINGBOX_CONF" 2>&1); then
            echo -e "${RED} Ошибка совместимости: sing-box ($remote_tag) отклонил singbox.json!${NC}"
            echo -e "${YELLOW} Причина: ${chk_err}${NC}"
            if [ "$had_old" -eq 1 ]; then
                echo -e "${CYAN} Выполняется откат к прежней версии...${NC}"
                mv -f "$bak_bin" "$SINGBOX_BIN"
                generate_singbox_config
            fi
            return 1
        fi
    fi

    if [ "$was_active" -eq 1 ]; then
        systemctl restart angum-singbox.service >/dev/null 2>&1 || true
        local w=0 ok=0
        while (( w < 10 )); do
            if systemctl is-active --quiet angum-singbox.service && ip link show sb0 >/dev/null 2>&1; then
                ok=1
                break
            fi
            sleep 0.5
            ((w++))
        done
        if [ "$ok" -eq 0 ] && [ "$had_old" -eq 1 ]; then
            echo -e "${RED} Ошибка: angum-singbox.service не запустился на версии $remote_tag! Выполняется откат...${NC}"
            mv -f "$bak_bin" "$SINGBOX_BIN"
            generate_singbox_config
            systemctl restart angum-singbox.service >/dev/null 2>&1 || true
            return 1
        fi
    fi

    rm -f "$bak_bin"
    set_resource_version "SINGBOX_VER" "$remote_tag"
    echo -e "${GREEN}       Sing-box ($remote_tag) успешно установлен и проверен!${NC}"
    return 0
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

ensure_sb_geo_resources() {
    local force="${1:-0}"
    mkdir -p "$SB_RULESETS_DIR"
    chmod 700 "$SB_RULESETS_DIR"

    local geosite_base="https://raw.githubusercontent.com/SagerNet/sing-geosite/rule-set"
    local geoip_base="https://raw.githubusercontent.com/SagerNet/sing-geoip/rule-set"

    local gs_list=(
        "geosite-google.srs"
        "geosite-youtube.srs"
        "geosite-openai.srs"
        "geosite-anthropic.srs"
        "geosite-apple.srs"
        "geosite-spotify.srs"
        "geosite-telegram.srs"
        "geosite-discord.srs"
        "geosite-netflix.srs"
        "geosite-instagram.srs"
        "geosite-facebook.srs"
        "geosite-twitter.srs"
    )

    local need_dl=0 need_geoblock=0 f
    for f in "${gs_list[@]}" "geoip-telegram.srs"; do
        if [ ! -s "$SB_RULESETS_DIR/$f" ] || [ "$force" = "1" ]; then
            need_dl=1
            break
        fi
    done
    if [ ! -s "$SB_RULESETS_DIR/geosite-ru-geoblock.srs" ] || [ "$force" = "1" ]; then
        need_geoblock=1
    fi

    [ "$need_dl" -eq 0 ] && [ "$need_geoblock" -eq 0 ] && return 0

    if [ "$need_dl" -eq 1 ]; then
        echo -e "       Загрузка баз Sing-box GeoIP / Geosite..."
        local jobs=0
        for f in "${gs_list[@]}"; do
            if [ ! -s "$SB_RULESETS_DIR/$f" ] || [ "$force" = "1" ]; then
                (
                    curl -fsSL --connect-timeout 5 --max-time 20 "${geosite_base}/${f}" -o "$SB_RULESETS_DIR/${f}.tmp.$$" 2>/dev/null && \
                        mv -f "$SB_RULESETS_DIR/${f}.tmp.$$" "$SB_RULESETS_DIR/$f" || rm -f "$SB_RULESETS_DIR/${f}.tmp.$$"
                ) &
                (( ++jobs >= 5 )) && { wait -n 2>/dev/null || wait; ((jobs--)); }
            fi
        done

        if [ ! -s "$SB_RULESETS_DIR/geoip-telegram.srs" ] || [ "$force" = "1" ]; then
            (
                curl -fsSL --connect-timeout 5 --max-time 20 "${geoip_base}/geoip-telegram.srs" -o "$SB_RULESETS_DIR/geoip-telegram.srs.tmp.$$" 2>/dev/null && \
                    mv -f "$SB_RULESETS_DIR/geoip-telegram.srs.tmp.$$" "$SB_RULESETS_DIR/geoip-telegram.srs" || rm -f "$SB_RULESETS_DIR/geoip-telegram.srs.tmp.$$"
            ) &
        fi
        wait
    fi

    if [ "$need_geoblock" -eq 1 ]; then
        ensure_singbox_bin "0" >/dev/null 2>&1 || true
        if [ -x "$SINGBOX_BIN" ]; then
            echo -e "       Сборка базы GeoBlock..."
            local gb_tmp
            gb_tmp=$(mktemp -d "$SESSION_TMP/geoblock.XXXXXX") || gb_tmp="/tmp/angum_gb.$$"
            mkdir -p "$gb_tmp"

            ( curl -fsSL --connect-timeout 6 --max-time 25 \
                "https://raw.githubusercontent.com/1andrevich/Re-filter-lists/main/community.lst" \
                -o "$gb_tmp/community.lst" 2>/dev/null || true ) &
            ( curl -fsSL --connect-timeout 6 --max-time 25 \
                "https://raw.githubusercontent.com/itdoginfo/allow-domains/main/Categories/geoblock.lst" \
                -o "$gb_tmp/geoblock.lst" 2>/dev/null || true ) &
            ( curl -fsSL --connect-timeout 6 --max-time 25 \
                "https://raw.githubusercontent.com/itdoginfo/allow-domains/main/Services/google_ai.lst" \
                -o "$gb_tmp/google_ai.lst" 2>/dev/null || true ) &
            wait

            local gb_json="$gb_tmp/ru-geoblock.json"
            local gb_cnt
            gb_cnt=$(python3 - "$gb_tmp" "$gb_json" << 'PY_EOF'
import sys, os, re, json, glob

src_dir, out_json = sys.argv[1], sys.argv[2]
dom_re = re.compile(r"^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+$")
ip_re = re.compile(r"^\d{1,3}(?:\.\d{1,3}){3}$")

domains = set()
for fp in glob.glob(os.path.join(src_dir, "*.lst")):
    try:
        with open(fp, "r", encoding="utf-8", errors="ignore") as f:
            for line in f:
                s = line.split("#", 1)[0].strip().lower()
                if not s:
                    continue
                s = re.sub(r"^https?://", "", s).split("/", 1)[0].split(":", 1)[0]
                s = s.lstrip("*.").rstrip(".")
                if s and not ip_re.match(s) and dom_re.match(s):
                    domains.add(s)
    except Exception:
        pass

if not domains:
    print(0)
    sys.exit(0)

data = {
    "version": 2,
    "rules": [
        {
            "domain_suffix": sorted(domains)
        }
    ]
}
with open(out_json, "w", encoding="utf-8") as f:
    json.dump(data, f, ensure_ascii=False)
print(len(domains))
PY_EOF
)
            if [[ "$gb_cnt" =~ ^[0-9]+$ ]] && (( gb_cnt > 0 )) && [ -s "$gb_json" ]; then
                if "$SINGBOX_BIN" rule-set compile "$gb_json" -o "$SB_RULESETS_DIR/geosite-ru-geoblock.srs.tmp.$$" >/dev/null 2>&1 && \
                   [ -s "$SB_RULESETS_DIR/geosite-ru-geoblock.srs.tmp.$$" ]; then
                    mv -f "$SB_RULESETS_DIR/geosite-ru-geoblock.srs.tmp.$$" "$SB_RULESETS_DIR/geosite-ru-geoblock.srs"
                    echo "$gb_cnt" > "$SB_RULESETS_DIR/geoblock.count"
                    chmod 600 "$SB_RULESETS_DIR/geoblock.count" 2>/dev/null || true
                else
                    rm -f "$SB_RULESETS_DIR/geosite-ru-geoblock.srs.tmp.$$"
                fi
            fi
            rm -rf "$gb_tmp" 2>/dev/null || true
        fi
    fi

    chmod 600 "$SB_RULESETS_DIR"/*.srs 2>/dev/null || true
    set_resource_version "GEO_SRS_VER" "$(date +%Y.%m.%d)"
    return 0
}

reload_active_singbox() {
    if [ ! -f "$SINGBOX_SVC" ] || [ ! -x "$SINGBOX_BIN" ]; then
        setup_singbox_service
        return $?
    fi

    local prev_bak=""
    if [ -f "$SINGBOX_CONF" ]; then
        prev_bak="$SESSION_TMP/singbox.prev.$$.json"
        cp -f "$SINGBOX_CONF" "$prev_bak" 2>/dev/null && chmod 600 "$prev_bak" || prev_bak=""
    fi

    generate_singbox_config

    local chk_err=""
    if ! chk_err=$("$SINGBOX_BIN" check -c "$SINGBOX_CONF" 2>&1); then
        echo -e " ${RED}Ошибка валидации singbox.json! Изменения отменены.${NC}"
        echo -e " ${YELLOW}${chk_err}${NC}"
        if [ -n "$prev_bak" ] && [ -f "$prev_bak" ]; then
            mv -f "$prev_bak" "$SINGBOX_CONF"
            chmod 600 "$SINGBOX_CONF"
        fi
        return 1
    fi

    systemctl enable --now angum-singbox.service >/dev/null 2>&1 || true
    systemctl restart angum-singbox.service >/dev/null 2>&1 || true

    local w=0 ok=0
    while (( w < 10 )); do
        if systemctl is-active --quiet angum-singbox.service && ip link show sb0 >/dev/null 2>&1; then
            ok=1
            break
        fi
        sleep 0.5
        ((w++))
    done

    if [ "$ok" -eq 0 ]; then
        echo -e " ${RED}Ошибка: angum-singbox.service не запустился с новой конфигурацией!${NC}"
        if [ -n "$prev_bak" ] && [ -f "$prev_bak" ]; then
            echo -e " ${CYAN}Выполняется откат к предыдущей рабочей конфигурации...${NC}"
            mv -f "$prev_bak" "$SINGBOX_CONF"
            chmod 600 "$SINGBOX_CONF"
            systemctl restart angum-singbox.service >/dev/null 2>&1 || true
        fi
        invalidate_exit_ip_cache
        return 1
    fi

    [ -n "$prev_bak" ] && rm -f "$prev_bak" 2>/dev/null || true

    _warm_singbox_urltest
    ensure_tunnel_stats_nft
    invalidate_exit_ip_cache
    echo -e " ${GREEN}Конфигурация маршрутизатора обновлена и применена!${NC}"
    return 0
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

_normalize_sb_pools() {
    SB_MAIN_POOL=$(_pool_normalize "${SB_MAIN_POOL:-}")
    SB_SITES_POOL=$(_pool_normalize "${SB_SITES_POOL:-}")
    [ "$SB_SITES_POOL" = "$SB_MAIN_POOL" ] && SB_SITES_POOL=""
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

setup_ext_watchdog() {
    mkdir -p "$WORKDIR"
    ensure_wg_render_helper
    cat << 'EOF' > "$WATCHDOG_SCRIPT"
#!/bin/bash
LOCK_FILE="/run/angum-installer.lock"
CONF_DIR="/etc/amnezia/amneziawg"
EXTWG_DIR="/opt/angum/extwg_configs"
SETTINGS_CONF="/opt/angum/settings.conf"
PSIPHON_CONF="/opt/angum/psiphon/psiphon.config"
OPERA_CONF="/opt/angum/opera/opera.conf"
WARP_CONF="/opt/angum/warp.json"
RENDER_WG="/opt/angum/render_wg.sh"
FAIL_DIR="/run/angum-watchdog-fails"

exec 201>"$LOCK_FILE"
if ! flock -n 201; then
    exit 0
fi

mkdir -p "$FAIL_DIR" && chmod 700 "$FAIL_DIR"
[ -x /opt/angum/traffic_flush.sh ] && /opt/angum/traffic_flush.sh >/dev/null 2>&1 || true

clear_caches() {
    rm -f /run/angum-exit-ip.cache /run/angum-exit-ip-sec.cache /run/angum-tunnels-rtt.cache /run/angum-wg-probes.cache 2>/dev/null || true
}

fail_inc() {
    local f="$FAIL_DIR/$1" c=0
    [ -f "$f" ] && c=$(cat "$f" 2>/dev/null || echo 0)
    [[ ! "$c" =~ ^[0-9]+$ ]] && c=0
    c=$(( c + 1 ))
    printf '%s\n' "$c" > "$f"
    echo "$c"
}

fail_reset() {
    rm -f "$FAIL_DIR/$1" 2>/dev/null || true
}

warm_singbox_urltest() {
    systemctl is-active --quiet angum-singbox.service 2>/dev/null || return 0
    python3 - << 'PY_WARM' >/dev/null 2>&1 || true
import json, urllib.request, urllib.parse
from concurrent.futures import ThreadPoolExecutor

base = "http://127.0.0.1:9090"
probe_url = urllib.parse.quote("http://www.gstatic.com/generate_204", safe="")

try:
    with urllib.request.urlopen(f"{base}/proxies", timeout=2.0) as r:
        proxies = json.loads(r.read().decode("utf-8")).get("proxies", {})
except Exception:
    proxies = {}

groups = [g for g in ("main-pool-auto", "sites-pool-auto", "main-udp-auto", "sites-udp-auto") if g in proxies]

def warm(g):
    url = f"{base}/group/{g}/delay?url={probe_url}&timeout=3000"
    try:
        with urllib.request.urlopen(url, timeout=4.0) as resp:
            resp.read()
    except Exception:
        pass

if groups:
    with ThreadPoolExecutor(max_workers=len(groups)) as ex:
        list(ex.map(warm, groups))
PY_WARM
}

check_wg_iface_alive() {
    local iface="$1" attempt
    ip link show "$iface" >/dev/null 2>&1 || return 1
    for attempt in 1 2; do
        if ping -c 2 -W 3 -I "$iface" 8.8.4.4 >/dev/null 2>&1 || \
           curl -fsSL --interface "$iface" --connect-timeout 6 --max-time 9 "http://www.gstatic.com/generate_204" >/dev/null 2>&1; then
            return 0
        fi
        [ "$attempt" -eq 1 ] && sleep 3
    done
    return 1
}

check_proxy_alive() {
    local proxy_args="$1" attempt url
    for attempt in 1 2; do
        [ "$attempt" -eq 1 ] && url="http://www.gstatic.com/generate_204" || url="http://cp.cloudflare.com/generate_204"
        # shellcheck disable=SC2086
        if curl -fsSL $proxy_args --connect-timeout 7 --max-time 10 "$url" >/dev/null 2>&1; then
            return 0
        fi
        [ "$attempt" -eq 1 ] && sleep 4
    done
    return 1
}

check_warp_alive() {
    local attempt
    for attempt in 1 2; do
        if curl -fsS --socks5 127.0.0.1:10882 --connect-timeout 6 --max-time 9 "http://1.1.1.1/cdn-cgi/trace" >/dev/null 2>&1; then
            return 0
        fi
        [ "$attempt" -eq 1 ] && sleep 4
    done
    return 1
}

pool_has_other_alive() {
    local pool="$1" item
    IFS=',' read -ra _items <<< "$pool"
    for item in "${_items[@]}"; do
        case "$item" in
            opera)   systemctl is-active --quiet angum-opera.service 2>/dev/null && return 0 ;;
            psiphon) systemctl is-active --quiet angum-psiphon.service 2>/dev/null && return 0 ;;
            wg1)     ip link show extwg1 >/dev/null 2>&1 && return 0 ;;
            wg2)     ip link show extwg2 >/dev/null 2>&1 && return 0 ;;
        esac
    done
    return 1
}

check_and_heal_wg_slot() {
    local iface="$1"
    local cfg_var="$2"
    local other_var="$3"
    local tbl_id="$4"
    local p_oif="$5"
    local p_fwm="$6"
    local ntbl="$7"
    local sb_tag="$8"
    local dst_conf="$CONF_DIR/${iface}.conf"

    systemctl is-enabled --quiet "awg-quick@${iface}" 2>/dev/null || return 0
    [ -f "$dst_conf" ] || return 0

    if ip link show "$iface" >/dev/null 2>&1; then
        if check_wg_iface_alive "$iface"; then
            fail_reset "wg_${iface}"
            return 0
        fi
        local fails
        fails=$(fail_inc "wg_${iface}")
        if (( fails < 2 )); then
            logger -t angum-watchdog "External tunnel ${iface} unresponsive (${fails}/2), waiting for next cycle..."
            return 0
        fi
    fi

    fail_reset "wg_${iface}"
    logger -t angum-watchdog "External tunnel ${iface} unresponsive, restarting current profile..."
    systemctl restart "awg-quick@${iface}" 2>/dev/null
    sleep 3

    if ! check_wg_iface_alive "$iface" && [ -d "$EXTWG_DIR" ] && [ -x "$RENDER_WG" ]; then
        local cur_cfg other_cfg
        cur_cfg=$(grep "^${cfg_var}=" "$SETTINGS_CONF" 2>/dev/null | cut -d'=' -f2- | tr -d '"')
        other_cfg=$(grep "^${other_var}=" "$SETTINGS_CONF" 2>/dev/null | cut -d'=' -f2- | tr -d '"')

        shopt -s nullglob
        local all_cfgs=("$EXTWG_DIR"/*.conf)
        shopt -u nullglob

        if [ ${#all_cfgs[@]} -gt 1 ]; then
            local start_idx=0 idx
            for idx in "${!all_cfgs[@]}"; do
                if [ "$(basename "${all_cfgs[$idx]}" .conf)" = "$cur_cfg" ]; then
                    start_idx=$(( (idx + 1) % ${#all_cfgs[@]} ))
                    break
                fi
            done

            local switched=0 total_cfgs=${#all_cfgs[@]} step pick_idx alt_f alt_name
            for (( step=0; step<total_cfgs; step++ )); do
                pick_idx=$(( (start_idx + step) % total_cfgs ))
                alt_f="${all_cfgs[$pick_idx]}"
                alt_name=$(basename "$alt_f" .conf)
                [ "$alt_name" = "$cur_cfg" ] && continue
                [ -n "$other_cfg" ] && [ "$alt_name" = "$other_cfg" ] && continue

                logger -t angum-watchdog "Testing fallback WG profile for ${iface}: ${alt_name}..."
                systemctl stop "awg-quick@${iface}" 2>/dev/null || true
                sleep 1.5
                "$RENDER_WG" "$alt_f" "$dst_conf" "$tbl_id" "$p_oif" "$p_fwm" "$ntbl"
                systemctl start "awg-quick@${iface}" 2>/dev/null || true
                sleep 3

                if check_wg_iface_alive "$iface"; then
                    sed -i "s|^${cfg_var}=.*|${cfg_var}=\"${alt_name}\"|" "$SETTINGS_CONF" 2>/dev/null || true
                    logger -t angum-watchdog "Switched ${iface} to working profile: ${alt_name}"
                    switched=1
                    break
                fi
            done

            if [ "$switched" -eq 0 ] && [ -n "$cur_cfg" ] && [ -f "$EXTWG_DIR/${cur_cfg}.conf" ]; then
                logger -t angum-watchdog "All fallback WG profiles failed for ${iface}, restoring original: ${cur_cfg}"
                systemctl stop "awg-quick@${iface}" 2>/dev/null || true
                sleep 1
                "$RENDER_WG" "$EXTWG_DIR/${cur_cfg}.conf" "$dst_conf" "$tbl_id" "$p_oif" "$p_fwm" "$ntbl"
                systemctl start "awg-quick@${iface}" 2>/dev/null || true
            fi
        fi
    fi

    # Перезапускаем sing-box только если сам интерфейс ожил, но sing-box не видит его через Clash API
    if systemctl is-active --quiet angum-singbox.service 2>/dev/null; then
        if check_wg_iface_alive "$iface" && \
           ! curl -fsS --connect-timeout 2 --max-time 6 \
               "http://127.0.0.1:9090/proxies/${sb_tag}/delay?url=http%3A%2F%2Fwww.gstatic.com%2Fgenerate_204&timeout=4000" 2>/dev/null | grep -q '"delay"'; then
            logger -t angum-watchdog "Sing-box failed to reach ${sb_tag} after ${iface} recovery, restarting angum-singbox.service..."
            systemctl restart angum-singbox.service 2>/dev/null
            sleep 2
        fi
        warm_singbox_urltest
    fi
    clear_caches
}

# 1. Проверка центрального маршрутизатора sing-box (структурная — рестарт сразу при падении)
if systemctl is-enabled --quiet angum-singbox.service 2>/dev/null; then
    if ! systemctl is-active --quiet angum-singbox.service || \
       ! ip link show sb0 >/dev/null 2>&1 || \
       ! ss -tln 2>/dev/null | grep -qE ":10880([[:space:]]|$)" || \
       ! nft list table ip angum_singbox >/dev/null 2>&1 || \
       ! ip rule show 2>/dev/null | grep -q "lookup 111"; then
        logger -t angum-watchdog "Central sing-box router or routing rules are down, restarting angum-singbox.service..."
        systemctl restart angum-singbox.service 2>/dev/null
        sleep 2
        warm_singbox_urltest
        clear_caches
    fi
fi

# 2. Проверка туннелей внешнего WG (WG1 и WG2): 2 цикла подряд перед рестартом/перебором профилей
check_and_heal_wg_slot "extwg1"  "ACTIVE_EXTWG1_CFG"   "ACTIVE_EXTWG2_CFG" 112 995 996 "angum_extwg1_nat"  "extwg1-out"
check_and_heal_wg_slot "extwg2" "ACTIVE_EXTWG2_CFG" "ACTIVE_EXTWG1_CFG"   114 991 992 "angum_extwg2_nat" "extwg2-out"

# 3. Независимая проверка демона Psiphon (краш -> сразу, таймаут -> 2 цикла подряд + прогрев urltest)
if systemctl is-enabled --quiet angum-psiphon.service 2>/dev/null && [ -f "$PSIPHON_CONF" ]; then
    psi_need_restart=0
    if ! systemctl is-active --quiet angum-psiphon.service; then
        psi_need_restart=1
    elif check_proxy_alive "--socks5-hostname 127.0.0.1:1081"; then
        fail_reset "psiphon"
    else
        psi_fails=$(fail_inc "psiphon")
        if (( psi_fails >= 2 )); then
            psi_need_restart=1
        else
            logger -t angum-watchdog "Psiphon proxy (127.0.0.1:1081) unresponsive (${psi_fails}/2), waiting for next cycle..."
        fi
    fi

    if [ "$psi_need_restart" -eq 1 ]; then
        fail_reset "psiphon"
        logger -t angum-watchdog "Psiphon proxy (127.0.0.1:1081) down/unresponsive, restarting angum-psiphon.service..."
        systemctl restart angum-psiphon.service 2>/dev/null
        for _ in 1 2 3 4 5; do
            sleep 3
            curl -fsSL --socks5-hostname 127.0.0.1:1081 --connect-timeout 2 --max-time 3 "http://www.gstatic.com/generate_204" >/dev/null 2>&1 && break
        done
        warm_singbox_urltest
        clear_caches
    fi
fi

# 4. Независимая проверка демона Opera Proxy (краш -> сразу, таймаут -> 2 цикла подряд + прогрев urltest)
if systemctl is-enabled --quiet angum-opera.service 2>/dev/null && [ -f "$OPERA_CONF" ]; then
    op_mode=$(grep "^OPERA_MODE=" "$OPERA_CONF" 2>/dev/null | cut -d'=' -f2)
    if [ "$op_mode" = "socks5" ]; then
        op_arg="--socks5-hostname 127.0.0.1:18080"
    else
        op_arg="-x http://127.0.0.1:18080"
    fi

    op_need_restart=0
    if ! systemctl is-active --quiet angum-opera.service; then
        op_need_restart=1
    elif check_proxy_alive "$op_arg"; then
        fail_reset "opera"
    else
        op_fails=$(fail_inc "opera")
        if (( op_fails >= 2 )); then
            op_need_restart=1
        else
            logger -t angum-watchdog "Opera proxy (127.0.0.1:18080) unresponsive (${op_fails}/2), waiting for next cycle..."
        fi
    fi

    if [ "$op_need_restart" -eq 1 ]; then
        fail_reset "opera"
        logger -t angum-watchdog "Opera proxy (127.0.0.1:18080) down/unresponsive, restarting angum-opera.service..."
        systemctl restart angum-opera.service 2>/dev/null
        for _ in 1 2 3 4; do
            sleep 3
            # shellcheck disable=SC2086
            curl -fsSL $op_arg --connect-timeout 2 --max-time 3 "http://www.gstatic.com/generate_204" >/dev/null 2>&1 && break
        done
        warm_singbox_urltest
        clear_caches
    fi
fi

# 5. Проверка встроенного Cloudflare WARP: 3 цикла подряд; рестарт sing-box только если WARP — единственный живой выход в пуле
warp_en=$(grep "^WARP_ENABLED=" "$SETTINGS_CONF" 2>/dev/null | cut -d'=' -f2- | tr -d '"')
sb_mpool=$(grep "^SB_MAIN_POOL=" "$SETTINGS_CONF" 2>/dev/null | cut -d'=' -f2- | tr -d '"')
sb_spool=$(grep "^SB_SITES_POOL=" "$SETTINGS_CONF" 2>/dev/null | cut -d'=' -f2- | tr -d '"')
if [ "$warp_en" = "on" ] && [ -s "$WARP_CONF" ] && ss -tln 2>/dev/null | grep -q "127.0.0.1:10882"; then
    if [[ ",${sb_mpool},${sb_spool}," == *",warp,"* ]]; then
        if check_warp_alive; then
            fail_reset "warp"
        else
            w_fails=$(fail_inc "warp")
            if (( w_fails < 3 )); then
                logger -t angum-watchdog "Cloudflare WARP (127.0.0.1:10882) unresponsive (${w_fails}/3), waiting for next cycle..."
            else
                warp_critical=0
                if [[ ",${sb_mpool}," == *",warp,"* ]] && ! pool_has_other_alive "$sb_mpool"; then
                    warp_critical=1
                fi
                if [ -n "$sb_spool" ] && [[ ",${sb_spool}," == *",warp,"* ]] && ! pool_has_other_alive "$sb_spool"; then
                    warp_critical=1
                fi

                if [ "$warp_critical" -eq 1 ]; then
                    fail_reset "warp"
                    logger -t angum-watchdog "Cloudflare WARP is sole active tunnel in pool and unresponsive, restarting angum-singbox.service..."
                    systemctl restart angum-singbox.service 2>/dev/null
                    sleep 2
                    warm_singbox_urltest
                    clear_caches
                else
                    if (( w_fails == 3 || w_fails % 5 == 0 )); then
                        logger -t angum-watchdog "Cloudflare WARP unresponsive (${w_fails} cycles), skipping sing-box restart (other tunnels active in pool)"
                    fi
                    warm_singbox_urltest
                fi
            fi
        fi
    fi
fi
EOF
    chmod 700 "$WATCHDOG_SCRIPT"

    cat << EOF > "$WATCHDOG_SVC"
[Unit]
Description=AmneziaWG sing-box & External Tunnels Watchdog
After=network.target

[Service]
Type=oneshot
ExecStart=$WATCHDOG_SCRIPT
EOF

    cat << 'EOF' > "$WATCHDOG_TMR"
[Unit]
Description=Run AmneziaWG sing-box & Tunnels Watchdog every 2 minutes

[Timer]
OnBootSec=2min
OnUnitActiveSec=2min
Unit=angum-watchdog.service

[Install]
WantedBy=timers.target
EOF

    systemctl daemon-reload 2>/dev/null || true
    systemctl enable --now angum-watchdog.timer >/dev/null 2>&1 || true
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

_format_pool_runtime_line() {
    local eff_pool="$1" active_tag="$2" wan_if="$3"
    local d_op="$4" d_psi="$5" d_warp="$6" d_pr1="$7" d_pr2="$8"

    if [ -z "$eff_pool" ]; then
        echo "${RED}Kill Switch (туннели остановлены)${NC}"
        return 0
    fi
    if [ "$eff_pool" = "direct" ]; then
        echo "${RED}Direct / Открытый IP (${wan_if})${NC}"
        return 0
    fi

    _lbl_full() {
        case "$1" in
            opera)   local s="Opera (${OPERA_COUNTRY:-EU})"; [ "$d_op" = "0" ] && s+=" ${RED}[Нет пинга]${GREEN}"; echo "$s" ;;
            psiphon) local s="Psiphon (${PSIPHON_COUNTRY:-CZ})"; [ "$d_psi" = "0" ] && s+=" ${RED}[Нет пинга]${GREEN}"; echo "$s" ;;
            warp)    local s="WARP"; [ "$d_warp" = "0" ] && s+=" ${RED}[Нет пинга]${GREEN}"; echo "$s" ;;
            wg1)     local s="WG1 (${ACTIVE_EXTWG1_CFG:-wg1})"; [ "$d_pr1" = "0" ] && s+=" ${RED}[Нет пинга]${GREEN}"; echo "$s" ;;
            wg2)     local s="WG2 (${ACTIVE_EXTWG2_CFG:-wg2})"; [ "$d_pr2" = "0" ] && s+=" ${RED}[Нет пинга]${GREEN}"; echo "$s" ;;
        esac
    }
    _lbl_short() {
        case "$1" in
            opera)   [ "$d_op" = "0" ] && echo "Opera:${RED}Нет пинга${GREEN}" || echo "Opera" ;;
            psiphon) [ "$d_psi" = "0" ] && echo "Psiphon:${RED}Нет пинга${GREEN}" || echo "Psiphon" ;;
            warp)    [ "$d_warp" = "0" ] && echo "WARP:${RED}Нет пинга${GREEN}" || echo "WARP" ;;
            wg1)     [ "$d_pr1" = "0" ] && echo "WG1:${RED}Нет пинга${GREEN}" || echo "WG1" ;;
            wg2)     [ "$d_pr2" = "0" ] && echo "WG2:${RED}Нет пинга${GREEN}" || echo "WG2" ;;
        esac
    }

    local active_key=""
    case "$active_tag" in
        opera-out)   active_key="opera" ;;
        psiphon-out) active_key="psiphon" ;;
        warp-out)    active_key="warp" ;;
        extwg1-out)  active_key="wg1" ;;
        extwg2-out) active_key="wg2" ;;
    esac

    local items=() k
    IFS=',' read -ra items <<< "$eff_pool"
    if [ ${#items[@]} -eq 1 ]; then
        echo "${GREEN}$(_lbl_full "${items[0]}")${NC}"
        return 0
    fi

    if [ -n "$active_key" ] && _pool_has "$eff_pool" "$active_key"; then
        local res_str=""
        for k in "${items[@]}"; do
            [ "$k" = "$active_key" ] && continue
            res_str+="${res_str:++}$(_lbl_short "$k")"
        done
        echo "${GREEN}$(_lbl_full "$active_key") [резерв: ${res_str}]${NC}"
    else
        local all_str=""
        for k in "${items[@]}"; do
            all_str+="${all_str:++}$(_lbl_short "$k")"
        done
        echo "${GREEN}${all_str} [авто]${NC}"
    fi
}

get_current_active_tunnel_info() {
    local indent="${1:-15}"
    [[ ! "$indent" =~ ^[0-9]+$ ]] && indent=15

    load_settings 2>/dev/null || true
    local wan_if
    wan_if=$(get_wan_interface)

    local has_op has_psi has_warp has_pr1 has_pr2
    IFS='|' read -r has_op has_psi has_warp has_pr1 has_pr2 <<< "$(_get_active_tunnels)"

    local eff_main eff_sites
    eff_main=$(_pool_filter_active "${SB_MAIN_POOL:-}" "$has_op" "$has_psi" "$has_warp" "$has_pr1" "$has_pr2")
    eff_sites=$(_pool_filter_active "${SB_SITES_POOL:-}" "$has_op" "$has_psi" "$has_warp" "$has_pr1" "$has_pr2")

    if [ -z "$eff_main" ]; then
        echo -e "${RED}Kill Switch (нет активных туннелей в основном пуле)${NC}"
        return 0
    fi

    local main_now="" sites_now="" d_op="-1" d_psi="-1" d_warp="-1" d_pr1="-1" d_pr2="-1"
    if (( has_op + has_psi + has_warp + has_pr1 + has_pr2 > 0 )); then
        IFS='|' read -r main_now sites_now d_op d_psi d_warp d_pr1 d_pr2 <<< "$(_probe_active_tunnels_rtt "$has_op" "$has_psi" "$has_warp" "$has_pr1" "$has_pr2")"
    fi

    local main_line
    main_line=$(_format_pool_runtime_line "$eff_main" "$main_now" "$wan_if" "$d_op" "$d_psi" "$d_warp" "$d_pr1" "$d_pr2")
    echo -e "$main_line"

    if [ -n "$eff_sites" ] && [ "$eff_sites" != "$eff_main" ]; then
        local pad="" sites_line
        printf -v pad '%*s' "$indent" ""
        sites_line=$(_format_pool_runtime_line "$eff_sites" "$sites_now" "$wan_if" "$d_op" "$d_psi" "$d_warp" "$d_pr1" "$d_pr2")
        echo -e "${pad}${GREEN}Сайты: ${sites_line}${NC}"
    fi
}

get_active_tunnel_status_str() {
    load_settings 2>/dev/null || true
    local WAN_IF
    WAN_IF=$(get_wan_interface)

    if ! systemctl is-active --quiet angum-singbox.service 2>/dev/null; then
        echo -e "${RED}Sing-box ОСТАНОВЛЕН${NC}"
        return 0
    fi

    local has_op has_psi has_warp has_pr1 has_pr2
    IFS='|' read -r has_op has_psi has_warp has_pr1 has_pr2 <<< "$(_get_active_tunnels)"

    local eff_main eff_sites
    eff_main=$(_pool_filter_active "${SB_MAIN_POOL:-}" "$has_op" "$has_psi" "$has_warp" "$has_pr1" "$has_pr2")
    eff_sites=$(_pool_filter_active "${SB_SITES_POOL:-}" "$has_op" "$has_psi" "$has_warp" "$has_pr1" "$has_pr2")

    if [ -z "$eff_main" ]; then
        echo -e "${RED}Kill Switch (нет активных туннелей)${NC}"
        return 0
    fi

    local m_txt s_txt
    m_txt=$(_pool_pretty_formula "$eff_main" "Kill Switch")
    if [ "$eff_main" = "direct" ] && { [ -z "$eff_sites" ] || [ "$eff_sites" = "direct" ]; }; then
        echo -e "${RED}Открытый IP -> ${WAN_IF}${NC}"
        return 0
    fi

    if [ -n "$eff_sites" ] && [ "$eff_sites" != "$eff_main" ]; then
        s_txt=$(_pool_pretty_formula "$eff_sites")
        echo -e "${YELLOW}${m_txt} | Сайты: ${s_txt}${NC}"
    else
        echo -e "${YELLOW}${m_txt} (весь трафик)${NC}"
    fi
}

setup_singbox_service() {
    load_settings 2>/dev/null || true
    local MAIN_IF
    MAIN_IF=$(get_wan_interface)

    ensure_singbox_bin "0" || return 1
    ensure_sb_domains_file
    ensure_tunnel_stats_nft
    modprobe tun 2>/dev/null || true

    write_atomic /etc/sysctl.d/99-angum-ext.conf 644 <<EOF
net.ipv4.conf.all.rp_filter = 2
net.ipv4.conf.default.rp_filter = 2
EOF
    for dev_rp in /proc/sys/net/ipv4/conf/*/rp_filter; do
        [ -f "$dev_rp" ] && echo 2 > "$dev_rp" 2>/dev/null || true
    done
    sysctl -p /etc/sysctl.d/99-angum-ext.conf >/dev/null 2>&1 || true

    cat << 'EOF' > "$SINGBOX_UP"
#!/bin/bash
SETTINGS_CONF="/opt/angum/settings.conf"
VPN_SUBNET="10.90"
if [ -f "$SETTINGS_CONF" ]; then
    s_sub=$(grep "^VPN_SUBNET=" "$SETTINGS_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d '"')
    [ -n "$s_sub" ] && VPN_SUBNET="$s_sub"
fi
AWG_SUBNET="${VPN_SUBNET}.0.0/16"

MAIN_IF=$(ip -4 route get 1.1.1.1 2>/dev/null | grep -oP 'dev \K\S+' | grep -vE '^(wg|extwg|psiphon|opera|sb|tun|tap|awg)' | head -n 1)
[ -z "$MAIN_IF" ] && MAIN_IF=$(ip -4 route show default 2>/dev/null | grep -oP 'dev \K\S+' | grep -vE '^(wg|extwg|psiphon|opera|sb|tun|tap|awg)' | head -n 1)
MAIN_IF="${MAIN_IF:-eth0}"

for _ in {1..100}; do
    ip link show dev sb0 >/dev/null 2>&1 && break
    sleep 0.2
done
if ! ip link show dev sb0 >/dev/null 2>&1; then
    logger -t angum-singbox "ERROR: interface sb0 did not appear within 20s, aborting table 111 setup"
    exit 1
fi
ip link set dev sb0 mtu 1280 txqueuelen 1000 up 2>/dev/null || true

sysctl -w net.ipv4.conf.sb0.rp_filter=2 net.ipv4.conf.wg0.rp_filter=2 >/dev/null 2>&1 || true

while ip rule del fwmark 111 table 111 2>/dev/null; do :; done
while ip rule del oif sb0 table 111 2>/dev/null; do :; done
while ip rule del from 198.18.0.1 table 111 2>/dev/null; do :; done
while ip rule del from all table main suppress_prefixlength 0 2>/dev/null; do :; done

ip route replace default dev sb0 table 111
ip link show dev wg0 >/dev/null 2>&1 && ip route replace "$AWG_SUBNET" dev wg0 table 111 2>/dev/null || true
ip rule add from all table main suppress_prefixlength 0 prio 999
ip rule add fwmark 111 table 111 prio 1000
ip rule add oif sb0 table 111 prio 1002

if command -v iptables >/dev/null 2>&1 && ! (command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qiwE "(active|активен)"); then
    iptables -C INPUT -i wg0 -p tcp --dport 10880 -j ACCEPT 2>/dev/null || iptables -I INPUT 1 -i wg0 -p tcp --dport 10880 -j ACCEPT
    iptables -C INPUT -i sb0 -j ACCEPT 2>/dev/null || iptables -I INPUT 1 -i sb0 -j ACCEPT
    iptables -C FORWARD -i wg0 -o sb0 -j ACCEPT 2>/dev/null || iptables -I FORWARD 1 -i wg0 -o sb0 -j ACCEPT
    iptables -C FORWARD -i sb0 -o wg0 -j ACCEPT 2>/dev/null || iptables -I FORWARD 1 -i sb0 -o wg0 -j ACCEPT
fi

[ -x /opt/angum/tunnel_stats_nft.sh ] && /opt/angum/tunnel_stats_nft.sh || true

OF_NFT_RULES=""
of_enabled=$(grep "^OPENFLUX_ENABLED=" "$SETTINGS_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d '"')
of_rmode=$(grep "^OPENFLUX_ROUTE_MODE=" "$SETTINGS_CONF" 2>/dev/null | head -n1 | cut -d'=' -f2- | tr -d '"')
if [ "$of_enabled" = "on" ] && [ "${of_rmode:-skuid}" != "socks5" ] && [ -f /etc/systemd/system/angum-openflux@.service ]; then
    of_uid=$(id -u angum-openflux 2>/dev/null || true)
    if [[ "$of_uid" =~ ^[0-9]+$ ]]; then
        OF_NFT_RULES="
        meta skuid $of_uid ip daddr { 127.0.0.0/8, 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16, 198.18.0.0/15 } accept
        meta skuid $of_uid fib daddr type local accept
        meta skuid $of_uid ct direction reply accept
        meta skuid $of_uid meta l4proto { tcp, udp, icmp } meta mark set 111"
    fi
fi

nft delete table ip angum_singbox 2>/dev/null || true
nft -f - << NFT_EOF
table ip angum_singbox {
    chain prerouting_mangle {
        type filter hook prerouting priority -150; policy accept;
        iifname "wg0" ip daddr $AWG_SUBNET accept
        iifname "wg0" ip daddr { 127.0.0.0/8, 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16 } accept
        iifname "wg0" fib daddr type local accept
        iifname "wg0" meta l4proto udp meta mark set 111
        iifname "wg0" meta l4proto icmp meta mark set 111
    }
    chain dstnat {
        type nat hook prerouting priority dstnat; policy accept;
        iifname "wg0" ip daddr $AWG_SUBNET accept
        iifname "wg0" ip daddr { 127.0.0.0/8, 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 169.254.0.0/16 } accept
        iifname "wg0" fib daddr type local accept
        iifname "wg0" meta l4proto tcp redirect to :10880
    }
    chain input {
        type filter hook input priority -150; policy accept;
        iifname "wg0" meta l4proto tcp tcp dport 10880 accept
        iifname != "wg0" meta l4proto tcp tcp dport 10880 drop
        iifname "sb0" accept
    }
    chain output {
        type route hook output priority -150; policy accept;
        ip saddr 198.18.0.1 ip daddr { 127.0.0.0/8, 198.18.0.0/15 } accept
        ip saddr 198.18.0.1 meta l4proto { tcp, udp, icmp } meta mark set 111${OF_NFT_RULES}
    }
    chain forward {
        type filter hook forward priority -5; policy accept;
        tcp flags syn / syn,rst tcp option maxseg size set rt mtu
        iifname "wg0" oifname "sb0" accept
        iifname "sb0" oifname "wg0" accept
        iifname "wg0" oifname "$MAIN_IF" drop
    }
    chain postrouting {
        type nat hook postrouting priority 100; policy accept;
        oifname "$MAIN_IF" ip saddr 198.18.0.0/15 masquerade
    }
}
NFT_EOF
EOF
    chmod 700 "$SINGBOX_UP"

    cat << 'EOF' > "$SINGBOX_DOWN"
#!/bin/bash
if command -v iptables >/dev/null 2>&1; then
    iptables -D INPUT -i wg0 -p tcp --dport 10880 -j ACCEPT 2>/dev/null || true
    iptables -D INPUT -i sb0 -j ACCEPT 2>/dev/null || true
    iptables -D FORWARD -i wg0 -o sb0 -j ACCEPT 2>/dev/null || true
    iptables -D FORWARD -i sb0 -o wg0 -j ACCEPT 2>/dev/null || true
fi
nft delete table ip angum_singbox 2>/dev/null || true
ip link del dev sb0 2>/dev/null || true
while ip rule del fwmark 111 table 111 2>/dev/null; do :; done
while ip rule del oif sb0 table 111 2>/dev/null; do :; done
while ip rule del from 198.18.0.1 table 111 2>/dev/null; do :; done
while ip rule del from all table main suppress_prefixlength 0 2>/dev/null; do :; done
ip route flush table 111 2>/dev/null || true
EOF
    chmod 700 "$SINGBOX_DOWN"

    generate_singbox_config

    cat << EOF > "$SINGBOX_SVC"
[Unit]
Description=AmneziaWG Central sing-box Router (Client -> sing-box -> Tunnels/Direct)
After=network-online.target awg-quick@extwg1.service awg-quick@extwg2.service angum-opera.service angum-psiphon.service
Wants=network-online.target

[Service]
Type=simple
LimitNOFILE=1048576
ExecStart=$SINGBOX_BIN run -c $SINGBOX_CONF
ExecStartPost=$SINGBOX_UP
ExecStopPost=$SINGBOX_DOWN
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF

    if command -v ufw >/dev/null 2>&1 && ufw status | grep -qiwE "(active|активен)"; then
        ufw allow in on wg0 to any port 10880 proto tcp >/dev/null 2>&1 || true
        ufw allow in on sb0 >/dev/null 2>&1 || true
        ufw route allow in on wg0 out on sb0 >/dev/null 2>&1 || true
        ufw route allow in on sb0 out on wg0 >/dev/null 2>&1 || true
        ufw reload >/dev/null 2>&1 || true
    fi

    systemctl daemon-reload
    systemctl enable --now angum-singbox.service >/dev/null 2>&1
    systemctl restart angum-singbox.service >/dev/null 2>&1 || true

    local w=0
    while (( w < 10 )); do
        if systemctl is-active --quiet angum-singbox.service && ip link show sb0 >/dev/null 2>&1; then
            break
        fi
        sleep 0.5
        ((w++))
    done
    _warm_singbox_urltest
    invalidate_exit_ip_cache

    setup_ext_watchdog >/dev/null 2>&1 || true
    setup_geo_autoupdate >/dev/null 2>&1 || true
    return 0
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

_pool_has() {
    local pool=",$1," item="$2"
    [[ "$pool" == *",$item,"* ]]
}

_pool_normalize() {
    local raw="$1" k out=()
    local order=("opera" "psiphon" "warp" "wg1" "wg2" "direct")
    if _pool_has "$raw" "direct"; then
        echo "direct"
        return 0
    fi
    for k in "${order[@]}"; do
        [ "$k" = "direct" ] && continue
        _pool_has "$raw" "$k" && out+=("$k")
    done
    local IFS=","
    echo "${out[*]}"
}

_pool_toggle_item() {
    local pool="$1" item="$2"
    if [ "$item" = "direct" ]; then
        if _pool_has "$pool" "direct"; then
            echo ""
        else
            echo "direct"
        fi
        return 0
    fi

    local res=() k found=0
    local order=("opera" "psiphon" "warp" "wg1" "wg2")
    for k in "${order[@]}"; do
        if [ "$k" = "$item" ]; then
            if _pool_has "$pool" "$k"; then
                found=1
            else
                res+=("$k")
            fi
        elif _pool_has "$pool" "$k"; then
            res+=("$k")
        fi
    done
    local IFS=","
    echo "${res[*]}"
}

_pool_remove_item() {
    local pool="$1" item="$2" res=() k
    IFS=',' read -ra _arr <<< "$pool"
    for k in "${_arr[@]}"; do
        [ -z "$k" ] && continue
        [ "$k" = "$item" ] && continue
        res+=("$k")
    done
    local IFS=","
    echo "${res[*]}"
}

_pool_add_item() {
    local pool="$1" item="$2"
    if [ "$item" = "direct" ]; then
        echo "direct"
        return 0
    fi
    pool=$(_pool_remove_item "$pool" "direct")
    if ! _pool_has "$pool" "$item"; then
        pool="${pool:+${pool},}${item}"
    fi
    _pool_normalize "$pool"
}

_pool_filter_active() {
    local pool="$1" has_op="$2" has_psi="$3" has_warp="$4" has_pr1="$5" has_pr2="$6"
    local res=() k
    if _pool_has "$pool" "direct"; then
        echo "direct"
        return 0
    fi
    for k in opera psiphon warp wg1 wg2; do
        _pool_has "$pool" "$k" || continue
        case "$k" in
            opera)   [ "$has_op" -eq 1 ] && res+=("opera") ;;
            psiphon) [ "$has_psi" -eq 1 ] && res+=("psiphon") ;;
            warp)    [ "$has_warp" -eq 1 ] && res+=("warp") ;;
            wg1)     [ "$has_pr1" -eq 1 ] && res+=("wg1") ;;
            wg2)     [ "$has_pr2" -eq 1 ] && res+=("wg2") ;;
        esac
    done
    local IFS=","
    echo "${res[*]}"
}

_pool_pretty_formula() {
    local pool="$1" empty_txt="${2:-Kill Switch}"
    if [ -z "$pool" ]; then
        echo "$empty_txt"
        return 0
    fi
    if [ "$pool" = "direct" ]; then
        echo "Direct (Открытый IP)"
        return 0
    fi
    local parts=() k
    IFS=',' read -ra _arr <<< "$pool"
    for k in "${_arr[@]}"; do
        case "$k" in
            opera)   parts+=("Opera") ;;
            psiphon) parts+=("Psiphon") ;;
            warp)    parts+=("WARP") ;;
            wg1)     parts+=("WG1") ;;
            wg2)     parts+=("WG2") ;;
        esac
    done
    if [ ${#parts[@]} -eq 0 ]; then
        echo "$empty_txt"
    elif [ ${#parts[@]} -eq 1 ]; then
        echo "${parts[0]}"
    else
        local IFS="+"
        echo "${parts[*]}"
    fi
}

_apply_sb_pools_live_or_reload() {
    _normalize_sb_pools
    save_settings

    if [ ! -f "$SINGBOX_SVC" ] || [ ! -x "$SINGBOX_BIN" ] || ! systemctl is-active --quiet angum-singbox.service 2>/dev/null; then
        reload_active_singbox
        return $?
    fi

    local has_op has_psi has_warp has_pr1 has_pr2
    IFS='|' read -r has_op has_psi has_warp has_pr1 has_pr2 <<< "$(_get_active_tunnels)"

    local live_res
    live_res=$(python3 - "$SINGBOX_CONF" "$SB_MAIN_POOL" "$SB_SITES_POOL" \
        "$has_op" "$has_psi" "$has_warp" "$has_pr1" "$has_pr2" << 'PY_EOF' 2>/dev/null || echo "RELOAD"
import sys, os, json, tempfile, urllib.request

(conf_path, main_pool_s, sites_pool_s,
 has_op, has_psi, has_warp, has_pr1, has_pr2) = sys.argv[1:9]

TAG_MAP = {
    "opera": "opera-out",
    "psiphon": "psiphon-out",
    "warp": "warp-out",
    "wg1": "extwg1-out",
    "wg2": "extwg2-out",
    "direct": "direct-out",
}
avail = {"direct-out"}
if has_op == "1":   avail.add("opera-out")
if has_psi == "1":  avail.add("psiphon-out")
if has_warp == "1": avail.add("warp-out")
if has_pr1 == "1":  avail.add("extwg1-out")
if has_pr2 == "1":  avail.add("extwg2-out")

def parse_pool(s):
    res = []
    for k in (s or "").split(","):
        k = k.strip().lower()
        t = TAG_MAP.get(k)
        if t and t in avail and t not in res:
            res.append(t)
    return res

eff_main = parse_pool(main_pool_s)
eff_sites = parse_pool(sites_pool_s)

# Если Kill Switch (пустой основной пул без direct) — нужна пересборка правил
if not eff_main:
    print("RELOAD")
    sys.exit(0)

tcp_only = {"opera-out", "psiphon-out"}
wg_tags = {"extwg1-out", "extwg2-out"}
udp_tags = {"extwg1-out", "extwg2-out", "warp-out"}

def calc_udp_route(pool_tags, auto_tag, is_multi):
    if not is_multi or not any(t in tcp_only for t in pool_tags):
        return None, []
    if not any(t in wg_tags for t in pool_tags):
        return None, []
    u_members = [t for t in pool_tags if t in udp_tags]
    if len(u_members) == 1:
        return u_members[0], []
    return auto_tag, u_members

sites_same_as_main = (not eff_sites or set(eff_sites) == set(eff_main))
want_main_udp, want_main_udp_members = calc_udp_route(eff_main, "main-udp-auto", len(eff_main) >= 2)
if sites_same_as_main:
    want_sites_udp, want_sites_udp_members = want_main_udp, []
else:
    want_sites_udp, want_sites_udp_members = calc_udp_route(eff_sites, "sites-udp-auto", len(eff_sites) >= 2)

try:
    with open(conf_path, "r", encoding="utf-8") as f:
        disk_cfg = json.load(f)
except Exception:
    print("RELOAD")
    sys.exit(0)

rules = disk_cfg.get("route", {}).get("rules", [])
if any(isinstance(r, dict) and r.get("action") == "reject" and r.get("ip_version") == 4 for r in rules):
    print("RELOAD")
    sys.exit(0)

has_site_rules = any(isinstance(r, dict) and r.get("outbound") == "sites-select" for r in rules)
if not has_site_rules:
    want_sites_udp, want_sites_udp_members = None, []

disk_main_udp = None
disk_sites_udp = None
for r in rules:
    if isinstance(r, dict) and r.get("network") == ["udp"] and r.get("outbound"):
        if "rule_set" in r or "domain_suffix" in r or "ip_cidr" in r:
            disk_sites_udp = r.get("outbound")
        else:
            disk_main_udp = r.get("outbound")

if want_main_udp != disk_main_udp or want_sites_udp != disk_sites_udp:
    print("RELOAD")
    sys.exit(0)

try:
    with urllib.request.urlopen("http://127.0.0.1:9090/proxies", timeout=1.5) as resp:
        proxies = json.loads(resp.read().decode("utf-8")).get("proxies", {})
except Exception:
    print("RELOAD")
    sys.exit(0)

if want_main_udp_members:
    m_udp = proxies.get("main-udp-auto")
    if not m_udp or set(m_udp.get("all", [])) != set(want_main_udp_members):
        print("RELOAD")
        sys.exit(0)

if want_sites_udp_members:
    s_udp = proxies.get("sites-udp-auto")
    if not s_udp or set(s_udp.get("all", [])) != set(want_sites_udp_members):
        print("RELOAD")
        sys.exit(0)

m_sel = proxies.get("main-select")
s_sel = proxies.get("sites-select")
if not m_sel or not s_sel:
    print("RELOAD")
    sys.exit(0)

m_all = set(m_sel.get("all", []))
s_all = set(s_sel.get("all", []))

if len(eff_main) == 1:
    target_main = eff_main[0]
    if target_main not in m_all:
        print("RELOAD")
        sys.exit(0)
else:
    m_auto = proxies.get("main-pool-auto")
    if not m_auto or set(m_auto.get("all", [])) != set(eff_main) or "main-pool-auto" not in m_all:
        print("RELOAD")
        sys.exit(0)
    target_main = "main-pool-auto"

if not eff_sites or set(eff_sites) == set(eff_main):
    target_sites = "main-select"
    if target_sites not in s_all:
        print("RELOAD")
        sys.exit(0)
elif len(eff_sites) == 1:
    target_sites = eff_sites[0]
    if target_sites not in s_all:
        print("RELOAD")
        sys.exit(0)
else:
    s_auto = proxies.get("sites-pool-auto")
    if not s_auto or set(s_auto.get("all", [])) != set(eff_sites) or "sites-pool-auto" not in s_all:
        print("RELOAD")
        sys.exit(0)
    target_sites = "sites-pool-auto"

def clash_put(group, choice):
    data = json.dumps({"name": choice}).encode("utf-8")
    req = urllib.request.Request(
        f"http://127.0.0.1:9090/proxies/{group}",
        data=data,
        headers={"Content-Type": "application/json"},
        method="PUT"
    )
    with urllib.request.urlopen(req, timeout=2.0) as r:
        if r.status not in (200, 204):
            raise RuntimeError(f"HTTP {r.status}")

try:
    clash_put("main-select", target_main)
    clash_put("sites-select", target_sites)
except Exception:
    print("RELOAD")
    sys.exit(0)

changed = False
for ob in disk_cfg.get("outbounds", []):
    if ob.get("tag") == "main-select" and ob.get("default") != target_main:
        ob["default"] = target_main
        changed = True
    elif ob.get("tag") == "sites-select" and ob.get("default") != target_sites:
        ob["default"] = target_sites
        changed = True

if changed:
    fd, tmp_out = tempfile.mkstemp(dir=os.path.dirname(conf_path) or ".", prefix=".singbox.tmp.")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(disk_cfg, f, indent=2, ensure_ascii=False)
        os.chmod(tmp_out, 0o600)
        os.replace(tmp_out, conf_path)
    except Exception:
        try:
            os.unlink(tmp_out)
        except OSError:
            pass

print(f"CLASH_OK|{target_main}|{target_sites}")
PY_EOF
    )

    if [[ "$live_res" == CLASH_OK\|* ]]; then
        ensure_tunnel_stats_nft
        invalidate_exit_ip_cache
        echo -e " ${GREEN}Переключено мгновенно через Clash API (без разрыва сессий)!${NC}"
        return 0
    fi

    reload_active_singbox
    return $?
}

generate_singbox_config() {
    load_settings 2>/dev/null || true
    ensure_sb_domains_file
    ensure_sb_geo_resources "0" >/dev/null 2>&1 || true
    mkdir -p "$WORKDIR"

    local has_opera has_psiphon has_warp has_extwg1 has_extwg2 opera_type="http"
    IFS='|' read -r has_opera has_psiphon has_warp has_extwg1 has_extwg2 <<< "$(_get_active_tunnels)"

    local op_conf_mode=""
    [ -f "$OPERA_CONF" ] && op_conf_mode=$(grep "^OPERA_MODE=" "$OPERA_CONF" 2>/dev/null | cut -d'=' -f2 | tr -d ' \t\r\n')
    if [ "$op_conf_mode" = "socks5" ]; then
        opera_type="socks"
    elif [ "$op_conf_mode" = "http" ]; then
        opera_type="http"
    elif [ -x "$OPERA_BIN" ] && "$OPERA_BIN" -h 2>&1 | grep -q -- "socks-mode"; then
        opera_type="socks"
    fi

    local of_skuid=0
    if [ "${OPENFLUX_ENABLED:-off}" = "on" ] && [ -f "$OPENFLUX_CONF" ] && \
       [ "${OPENFLUX_ROUTE_MODE:-skuid}" = "skuid" ]; then
        of_skuid=1
    fi

    python3 - "$SINGBOX_CONF" "$has_opera" "$has_psiphon" "$has_warp" "$has_extwg1" "$has_extwg2" \
        "$opera_type" "${SB_MAIN_POOL:-}" "${SB_SITES_POOL:-}" \
        "${SB_TUN_STACK:-system}" "${TORRENT_BLOCK:-on}" \
        "${SB_SITES_PRESETS:-google,youtube,ai,apple,spotify,telegram,geoblock}" \
        "$SB_DOM_SITES" "$SB_RULESETS_DIR" "$WARP_CONF" \
        "${SB_URLTEST_INTERVAL:-60s}" "${SB_URLTEST_TOLERANCE:-100}" \
        "${CLIENT_DNS:-1.1.1.1, 1.0.0.1}" \
        "${VPN_SUBNET:-10.90}" "$of_skuid" "${OPENFLUX_TRANSPORT:-yandex}" "$OPENFLUX_CLIENTS_DIR" << 'PY_EOF'
import json, sys, os, re, tempfile
from urllib.parse import urlparse

(out_file, has_opera, has_psiphon, has_warp, has_extwg1, has_extwg2,
 opera_type, main_pool_str, sites_pool_str, tun_stack, t_block,
 sites_presets_str, f_pr_custom, rulesets_dir, warp_conf_path,
 urltest_interval, urltest_tol_str, client_dns_str,
 vpn_subnet, of_skuid, of_transport, of_clients_dir) = sys.argv[1:23]

PROBE_URL = "http://www.gstatic.com/generate_204"
block_bt = (t_block.lower() == "on")
selected_presets = [x.strip().lower() for x in sites_presets_str.split(",") if x.strip()]

m_int = re.match(r"^(\d+)", str(urltest_interval).strip())
int_sec = max(15, int(m_int.group(1))) if m_int else 60
urltest_interval_str = f"{int_sec}s"

try:
    urltest_tolerance = max(10, int(urltest_tol_str))
except Exception:
    urltest_tolerance = 100

def read_doms(path):
    res = []
    if os.path.exists(path):
        with open(path, "r", encoding="utf-8", errors="ignore") as f:
            for line in f:
                d = line.strip().lower()
                if d and not d.startswith("#"):
                    res.append(d.lstrip("."))
    return res

custom_sites_doms = read_doms(f_pr_custom)

warp_cfg = None
if has_warp == "1" and os.path.exists(warp_conf_path):
    try:
        with open(warp_conf_path, "r", encoding="utf-8") as wf:
            d = json.load(wf)
        if d.get("private_key") and d.get("peer_public_key") and d.get("address_v4") and d.get("endpoint_ip"):
            warp_cfg = d
    except Exception:
        warp_cfg = None
if warp_cfg is None:
    has_warp = "0"

inbounds = [
    {"type": "redirect", "tag": "redirect-in", "listen": "0.0.0.0", "listen_port": 10880},
    {"type": "mixed", "tag": "local-mixed-in", "listen": "127.0.0.1", "listen_port": 10881},
    {
        "type": "tun",
        "tag": "tun-in",
        "interface_name": "sb0",
        "address": ["198.18.0.1/15"],
        "mtu": 1280,
        "auto_route": False,
        "stack": tun_stack
    }
]

if has_warp == "1":
    inbounds.append({"type": "socks", "tag": "warp-probe-in", "listen": "127.0.0.1", "listen_port": 10882})

endpoints = []
outbounds = []
all_tunnel_tags = []

if has_warp == "1":
    ep_ip = str(warp_cfg.get("endpoint_ip", "188.114.97.1"))
    ep_port = int(warp_cfg.get("endpoint_port", 2408))
    addr_v4 = str(warp_cfg.get("address_v4", "172.16.0.2/32"))
    if "/" not in addr_v4:
        addr_v4 += "/32"
    endpoints.append({
        "type": "wireguard",
        "tag": "warp-out",
        "mtu": 1280,
        "address": [addr_v4],
        "private_key": warp_cfg["private_key"],
        "peers": [{
            "address": ep_ip,
            "port": ep_port,
            "public_key": warp_cfg["peer_public_key"],
            "allowed_ips": ["0.0.0.0/0"],
            "persistent_keepalive_interval": 25,
            "reserved": warp_cfg.get("reserved", [0, 0, 0])
        }]
    })
    all_tunnel_tags.append("warp-out")

if has_opera == "1":
    outbounds.append({"type": opera_type, "tag": "opera-out", "server": "127.0.0.1", "server_port": 18080})
    all_tunnel_tags.append("opera-out")

if has_psiphon == "1":
    outbounds.append({"type": "socks", "tag": "psiphon-out", "server": "127.0.0.1", "server_port": 1081})
    all_tunnel_tags.append("psiphon-out")

extwg1_obj = None
if has_extwg1 == "1":
    extwg1_obj = {"type": "direct", "tag": "extwg1-out", "bind_interface": "extwg1"}
    outbounds.append(extwg1_obj)
    all_tunnel_tags.append("extwg1-out")

extwg2_obj = None
if has_extwg2 == "1":
    extwg2_obj = {"type": "direct", "tag": "extwg2-out", "bind_interface": "extwg2"}
    outbounds.append(extwg2_obj)
    all_tunnel_tags.append("extwg2-out")

outbounds.append({"type": "direct", "tag": "direct-out"})

TAG_MAP = {
    "opera": "opera-out", "psiphon": "psiphon-out", "warp": "warp-out",
    "wg1": "extwg1-out", "wg2": "extwg2-out", "direct": "direct-out"
}
avail_tags = set(all_tunnel_tags) | {"direct-out"}

def parse_pool_tags(pool_str):
    res = []
    for k in (pool_str or "").split(","):
        t = TAG_MAP.get(k.strip().lower())
        if t and t in avail_tags and t not in res:
            res.append(t)
    return res

eff_main_tags = parse_pool_tags(main_pool_str)
eff_sites_tags = parse_pool_tags(sites_pool_str)
fail_closed = (len(eff_main_tags) == 0)

has_main_auto = (len(eff_main_tags) >= 2)
has_sites_auto = (len(eff_sites_tags) >= 2 and set(eff_sites_tags) != set(eff_main_tags))

tcp_only = {"opera-out", "psiphon-out"}
wg_tags = {"extwg1-out", "extwg2-out"}
udp_tags = {"extwg1-out", "extwg2-out", "warp-out"}

def calc_udp_route(pool_tags, auto_tag, is_multi):
    if not is_multi or not any(t in tcp_only for t in pool_tags):
        return None, []
    if not any(t in wg_tags for t in pool_tags):
        return None, []
    u_members = [t for t in pool_tags if t in udp_tags]
    if len(u_members) == 1:
        return u_members[0], []
    return auto_tag, u_members

sites_same_as_main = (not eff_sites_tags or set(eff_sites_tags) == set(eff_main_tags))
main_udp_target, main_udp_members = calc_udp_route(eff_main_tags, "main-udp-auto", has_main_auto)
if sites_same_as_main:
    sites_udp_target, sites_udp_members = main_udp_target, []
else:
    sites_udp_target, sites_udp_members = calc_udp_route(eff_sites_tags, "sites-udp-auto", has_sites_auto)

def make_urltest(tag, members):
    return {
        "type": "urltest",
        "tag": tag,
        "outbounds": members,
        "url": PROBE_URL,
        "interval": urltest_interval_str,
        "tolerance": urltest_tolerance,
        "interrupt_exist_connections": False
    }

group_outbounds = []
if has_main_auto:      group_outbounds.append(make_urltest("main-pool-auto", eff_main_tags))
if has_sites_auto:     group_outbounds.append(make_urltest("sites-pool-auto", eff_sites_tags))
if main_udp_members:   group_outbounds.append(make_urltest("main-udp-auto", main_udp_members))
if sites_udp_members:  group_outbounds.append(make_urltest("sites-udp-auto", sites_udp_members))

def dedup_list(seq):
    return list(dict.fromkeys(seq))

main_default = "main-pool-auto" if has_main_auto else (eff_main_tags[0] if len(eff_main_tags) == 1 else "direct-out")
if sites_same_as_main:
    sites_default = "main-select"
elif has_sites_auto:
    sites_default = "sites-pool-auto"
else:
    sites_default = eff_sites_tags[0]

main_sel_members = dedup_list((["main-pool-auto"] if has_main_auto else []) + all_tunnel_tags + ["direct-out"])
sites_sel_members = dedup_list((["sites-pool-auto"] if has_sites_auto else []) + ["main-select"] + all_tunnel_tags + ["direct-out"])

group_outbounds.insert(0, {"type": "selector", "tag": "sites-select", "outbounds": sites_sel_members, "default": sites_default, "interrupt_exist_connections": False})
group_outbounds.insert(0, {"type": "selector", "tag": "main-select", "outbounds": main_sel_members, "default": main_default, "interrupt_exist_connections": False})
outbounds = group_outbounds + outbounds

DOH_IP_MAP = {
    "1.1.1.1": "1.1.1.1", "1.0.0.1": "1.1.1.1",
    "1.1.1.2": "1.1.1.2", "1.0.0.2": "1.1.1.2",
    "1.1.1.3": "1.1.1.3", "1.0.0.3": "1.1.1.3",
    "94.140.14.14": "94.140.14.14", "94.140.15.15": "94.140.14.14",
    "94.140.14.15": "94.140.14.15", "94.140.15.16": "94.140.14.15",
    "94.140.14.140": "94.140.14.140", "94.140.14.141": "94.140.14.140",
    "9.9.9.9": "9.9.9.9", "149.112.112.112": "9.9.9.9",
    "8.8.8.8": "8.8.8.8", "8.8.4.4": "8.8.8.8"
}
m_dns_ip = re.search(r"\b(\d{1,3}(?:\.\d{1,3}){3})\b", client_dns_str or "")
primary_dns_ip = m_dns_ip.group(1) if m_dns_ip else "1.1.1.1"
doh_ip = DOH_IP_MAP.get(primary_dns_ip)

def make_dns_server(tag, detour_tag):
    if doh_ip:
        srv = {"type": "https", "tag": tag, "server": doh_ip, "server_port": 443, "path": "/dns-query"}
    else:
        srv = {"type": "tcp", "tag": tag, "server": primary_dns_ip, "server_port": 53}
    if detour_tag and detour_tag != "direct-out":
        srv["detour"] = detour_tag
    return srv

dns_servers = [make_dns_server("dns-main", "direct-out" if fail_closed else "main-select")]
dns_rules = []

if not fail_closed:
    dns_servers.append(make_dns_server("dns-sites", "sites-select"))
if has_extwg1 == "1":
    dns_servers.append(make_dns_server("dns-extwg1", "extwg1-out"))
    extwg1_obj["domain_resolver"] = {"server": "dns-extwg1", "strategy": "ipv4_only"}
if has_extwg2 == "1":
    dns_servers.append(make_dns_server("dns-extwg2", "extwg2-out"))
    extwg2_obj["domain_resolver"] = {"server": "dns-extwg2", "strategy": "ipv4_only"}

all_srs_defs = {}
available_srs = set()
srs_map = {
    "geosite-google": "geosite-google.srs", "geosite-youtube": "geosite-youtube.srs",
    "geosite-openai": "geosite-openai.srs", "geosite-anthropic": "geosite-anthropic.srs",
    "geosite-apple": "geosite-apple.srs", "geosite-spotify": "geosite-spotify.srs",
    "geosite-telegram": "geosite-telegram.srs", "geoip-telegram": "geoip-telegram.srs",
    "geosite-discord": "geosite-discord.srs", "geosite-netflix": "geosite-netflix.srs",
    "geosite-instagram": "geosite-instagram.srs", "geosite-facebook": "geosite-facebook.srs",
    "geosite-twitter": "geosite-twitter.srs", "geosite-ru-geoblock": "geosite-ru-geoblock.srs"
}
for tag_name, fname in srs_map.items():
    fpath = os.path.join(rulesets_dir, fname)
    if os.path.exists(fpath) and os.path.getsize(fpath) > 64:
        all_srs_defs[tag_name] = {"type": "local", "tag": tag_name, "format": "binary", "path": fpath}
        available_srs.add(tag_name)

CATEGORY_DOMAINS = {
    "google": ["google.com", "google.ru", "googleapis.com", "gstatic.com", "googleusercontent.com", "ggpht.com", "gvt1.com", "1e100.net"],
    "youtube": ["youtube.com", "googlevideo.com", "ytimg.com", "youtu.be", "youtube-nocookie.com", "youtubei.googleapis.com"],
    "ai": [
        "cloudflare-ech.com", "openai.com", "chatgpt.com", "oaistatic.com", "oaiusercontent.com",
        "anthropic.com", "claude.ai", "gemini.google.com", "notebooklm.google.com",
        "deepmind.google", "aistudio.google.com", "perplexity.ai", "pplx.ai",
        "grok.com", "x.ai", "copilot.microsoft.com", "deepseek.com",
        "mistral.ai", "poe.com", "midjourney.com", "huggingface.co", "cursor.sh", "cursor.com"
    ],
    "apple": ["apple.com", "icloud.com", "mzstatic.com", "itunes.com", "cdn-apple.com", "apple-dns.net", "aaplimg.com"],
    "spotify": ["spotify.com", "scdn.co", "spoti.fi", "spotifycdn.com", "pscdn.co"],
    "telegram": ["telegram.org", "t.me", "tdesktop.com", "telegra.ph", "telegram.me", "telesco.pe", "cdn-telegram.org"],
    "discord": ["discord.com", "discordapp.com", "discord.gg", "discordapp.net", "discord.media"],
    "netflix": ["netflix.com", "nflxvideo.net", "nflximg.net", "nflxso.net", "nflxext.com"],
    "meta": ["instagram.com", "cdninstagram.com", "facebook.com", "fbcdn.net", "fb.com", "whatsapp.com", "whatsapp.net"],
    "twitter": ["x.com", "twitter.com", "twimg.com", "t.co"],
    "geoblock": [
        "jetbrains.com", "canva.com", "notion.so", "figma.com", "intel.com",
        "nvidia.com", "adobe.com", "dell.com", "hp.com", "cisco.com",
        "oracle.com", "mongodb.com", "docker.com", "docker.io", "quay.io"
    ]
}

CATEGORY_SRS = {
    "google": ["geosite-google"], "youtube": ["geosite-youtube"],
    "ai": ["geosite-openai", "geosite-anthropic"], "apple": ["geosite-apple"],
    "spotify": ["geosite-spotify"], "telegram": ["geosite-telegram", "geoip-telegram"],
    "discord": ["geosite-discord"], "netflix": ["geosite-netflix"],
    "meta": ["geosite-instagram", "geosite-facebook"], "twitter": ["geosite-twitter"],
    "geoblock": ["geosite-ru-geoblock"]
}

TELEGRAM_CIDRS = [
    "91.108.4.0/22", "91.108.8.0/22", "91.108.12.0/22",
    "91.108.16.0/22", "91.108.20.0/22", "91.108.56.0/22",
    "91.105.192.0/23", "149.154.160.0/20", "185.76.151.0/24"
]

rules = [
    {"action": "sniff", "timeout": "300ms"},
    {"ip_is_private": True, "action": "reject"},
    {"domain": ["localhost"], "domain_suffix": [".local", ".localhost"], "action": "reject"}
]

if has_warp == "1":
    rules.append({"inbound": ["warp-probe-in"], "outbound": "warp-out"})

if fail_closed:
    rules.extend([
        {"network": ["tcp", "udp"], "action": "reject"},
        {"ip_version": 4, "action": "reject"},
        {"ip_version": 6, "action": "reject"}
    ])
    final_tag = "direct-out"
else:
    rules.extend([
        {"protocol": "dns", "action": "hijack-dns"},
        {"port": [53], "action": "hijack-dns"}
    ])

    if of_skuid == "1":
        OF_TRANSPORT_DOMAINS = {
            "yandex":     ["yandex.ru", "yandex.net", "yandex.com", "ya.ru", "yastatic.net", "yandex.st", "yandexcloud.net"],
            "vyandex":    ["yandex.ru", "yandex.net", "yandex.com", "ya.ru", "yastatic.net", "yandex.st", "yandexcloud.net"],
            "boards":     ["yandex.ru", "yandex.net", "yandex.com", "ya.ru", "yastatic.net", "yandex.st", "yandexcloud.net"],
            "telemost":   ["yandex.ru", "yandex.net", "yandex.com", "ya.ru", "yastatic.net", "yandex.st", "yandexcloud.net"],
            "mailru":     ["mail.ru", "imgsmail.ru", "datacloudmail.ru", "cldmail.ru", "vk.com", "vk.ru", "mycdn.me", "userapi.com", "vk-cdn.net"],
            "cupsonline": ["cups.online"],
            "avito":      ["avito.ru", "avito.st"],
            "oneme":      ["oneme.ru", "max.ru", "ok.ru", "mycdn.me", "vk.com", "vk.ru", "userapi.com", "vk-cdn.net"],
        }
        of_doms = set(OF_TRANSPORT_DOMAINS.get((of_transport or "").strip().lower(), []))
        if os.path.isdir(of_clients_dir):
            for entry in os.listdir(of_clients_dir):
                cf = os.path.join(of_clients_dir, entry, "client.conf")
                if not os.path.isfile(cf):
                    continue
                c_tr, c_url, c_paused = "", "", "0"
                with open(cf, "r", encoding="utf-8", errors="ignore") as f:
                    for ln in f:
                        if "=" not in ln or ln.lstrip().startswith("#"):
                            continue
                        k, v = ln.split("=", 1)
                        k, v = k.strip(), v.strip().strip('"')
                        if k == "OPENFLUX_TRANSPORT":
                            c_tr = v.lower()
                        elif k == "OPENFLUX_URL":
                            c_url = v
                        elif k == "OPENFLUX_PAUSED":
                            c_paused = v
                if c_paused == "1":
                    continue
                of_doms.update(OF_TRANSPORT_DOMAINS.get(c_tr, []))
                if c_url:
                    try:
                        u_parsed = urlparse(c_url if "://" in c_url else f"https://{c_url}")
                        if u_parsed.hostname and not re.match(r"^\d{1,3}(?:\.\d{1,3}){3}$", u_parsed.hostname):
                            of_doms.add(u_parsed.hostname.lower().strip("."))
                    except Exception:
                        pass
        if of_doms:
            sub_clean = vpn_subnet if re.match(r"^\d{1,3}\.\d{1,3}$", vpn_subnet or "") else "10.90"
            rules.append({
                "type": "logical",
                "mode": "and",
                "rules": [
                    {"inbound": ["tun-in"]},
                    {"source_ip_cidr": [f"{sub_clean}.0.0/16"], "invert": True},
                    {"domain_suffix": sorted(of_doms)},
                ],
                "outbound": "direct-out",
            })

    if block_bt:
        rules.extend([
            {"protocol": ["bittorrent"], "action": "reject"},
            {"port": [1337, 2710, 6771, 6969, 51413], "port_range": ["6881:6889"], "action": "reject"},
            {
                "domain_suffix": [
                    "retracker.local", "openbittorrent.com", "opentrackr.org",
                    "publicbt.com", "demonii.com", "coppersurfer.tk",
                    "leechers-paradise.org", "exodus.desync.com", "bttrack.com"
                ],
                "domain_regex": [r"^(tracker|bt[0-9]*|announce|retracker)[0-9.-]*\."],
                "action": "reject"
            }
        ])

    if selected_presets or custom_sites_doms:
        pr_doms = set(custom_sites_doms)
        pr_srs = []
        use_tg_ip = ("telegram" in selected_presets)
        for c in selected_presets:
            pr_doms.update(CATEGORY_DOMAINS.get(c, []))
            for s_tag in CATEGORY_SRS.get(c, []):
                if s_tag in available_srs and s_tag not in pr_srs:
                    pr_srs.append(s_tag)

        pr_dns_srs = [s for s in pr_srs if not s.startswith("geoip-")]
        if pr_dns_srs:
            dns_rules.append({"rule_set": pr_dns_srs, "server": "dns-sites"})
        if pr_doms:
            dns_rules.append({"domain_suffix": sorted(pr_doms), "server": "dns-sites"})

        if sites_udp_target:
            if pr_srs:    rules.append({"rule_set": pr_srs, "network": ["udp"], "outbound": sites_udp_target})
            if pr_doms:   rules.append({"domain_suffix": sorted(pr_doms), "network": ["udp"], "outbound": sites_udp_target})
            if use_tg_ip: rules.append({"ip_cidr": TELEGRAM_CIDRS, "network": ["udp"], "outbound": sites_udp_target})

        if pr_srs:    rules.append({"rule_set": pr_srs, "outbound": "sites-select"})
        if pr_doms:   rules.append({"domain_suffix": sorted(pr_doms), "outbound": "sites-select"})
        if use_tg_ip: rules.append({"ip_cidr": TELEGRAM_CIDRS, "outbound": "sites-select"})

    if main_udp_target:
        rules.append({"network": ["udp"], "outbound": main_udp_target})

    final_tag = "main-select"

used_srs_tags = set()
for r in rules + dns_rules:
    rs_val = r.get("rule_set") if isinstance(r, dict) else None
    if isinstance(rs_val, list):
        used_srs_tags.update(rs_val)
    elif isinstance(rs_val, str):
        used_srs_tags.add(rs_val)

rule_sets = [all_srs_defs[t] for t in sorted(used_srs_tags) if t in all_srs_defs]

dns_block = {"servers": dns_servers, "final": "dns-main", "strategy": "ipv4_only", "cache_capacity": 4096}
if dns_rules:
    dns_block["rules"] = dns_rules

route_block = {
    "rules": rules,
    "final": final_tag,
    "default_domain_resolver": {"server": "dns-main", "strategy": "ipv4_only"}
}
if rule_sets:
    route_block["rule_set"] = rule_sets

cfg = {
    "log": {"level": "error"},
    "experimental": {"clash_api": {"external_controller": "127.0.0.1:9090"}},
    "dns": dns_block,
    "inbounds": inbounds,
    "outbounds": outbounds,
    "route": route_block
}
if endpoints:
    cfg["endpoints"] = endpoints

fd, tmp_out = tempfile.mkstemp(dir=os.path.dirname(out_file) or ".", prefix=".singbox.tmp.")
try:
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(cfg, f, indent=2, ensure_ascii=False)
    os.chmod(tmp_out, 0o600)
    os.replace(tmp_out, out_file)
except Exception:
    try:
        os.unlink(tmp_out)
    except OSError:
        pass
    raise
PY_EOF

    chmod 600 "$SINGBOX_CONF"
}

configure_singbox_timings() {
    load_settings 2>/dev/null || true
    local cur_int="${SB_URLTEST_INTERVAL:-60s}"
    cur_int="${cur_int%s}"
    local cur_tol="${SB_URLTEST_TOLERANCE:-100}"

    clear
    echo -e "${CYAN}=========================================================${NC}"
    echo -e " Настройка таймингов сплитов"
    echo -e "${CYAN}=========================================================${NC}"
    echo -e " Алгоритм: автовыбор по минимальному пингу"
    echo -e " Текущий интервал проверки пинга: ${YELLOW}${cur_int} сек.${NC} (мин: 15 сек)"
    echo -e " Допустимая разница пинга (tolerance): ${YELLOW}${cur_tol} мс${NC}"
    echo -e "${CYAN}=========================================================${NC}"

    local new_int
    while true; do
        echo -e " Введите интервал проверки в секундах >=15"
        read -r -p " Enter - оставить $cur_int: " new_int
        if [ -z "$new_int" ]; then
            new_int="$cur_int"
            break
        fi
        new_int="${new_int%s}"
        if [[ "$new_int" =~ ^[0-9]+$ ]] && (( 10#$new_int >= 15 && 10#$new_int <= 3600 )); then
            break
        else
            echo -e "${RED} Ошибка: введите число от 15 до 3600.${NC}"
            echo -e "${RED} Частота пингов не может быть ниже 15 секунд${NC}"
        fi
    done

    local new_tol
    echo -e " Введите порог переключения (tolerance) в мс (10-1000)"
    read -r -p " Enter - оставить $cur_tol: " new_tol
    if [ -z "$new_tol" ]; then
        new_tol="$cur_tol"
    elif ! [[ "$new_tol" =~ ^[0-9]+$ ]] || (( 10#$new_tol < 10 || 10#$new_tol > 1000 )); then
        echo -e " ${YELLOW}Некорректное значение, оставлено ${cur_tol} мс.${NC}"
        new_tol="$cur_tol"
    fi

    SB_URLTEST_INTERVAL="${new_int}s"
    SB_URLTEST_TOLERANCE="$new_tol"
    save_settings
    reload_active_singbox
    echo -e " ${GREEN}Тайминги Sing-box успешно обновлены${NC}"
    echo -e " ${GREEN}Интервал ${SB_URLTEST_INTERVAL}, порог ${SB_URLTEST_TOLERANCE} мс!${NC}"
    sleep 1
}

external_routing_menu() {
    load_settings 2>/dev/null || true
    local draft_main="${SB_MAIN_POOL:-}"
    local draft_sites="${SB_SITES_POOL:-}"
    local active_col="main"
    local need_refresh=1

    local act_op=0 act_psi=0 act_warp=0 act_pr1=0 act_pr2=0
    local _m="" _s="" d_op="-1" d_psi="-1" d_warp="-1" d_pr1="-1" d_pr2="-1"
    local sb_ver="Н/Д" exit_ip="" sec_ip="" preset_cnt=0 custom_cnt=0 srs_cnt=0

    _ctor_chk() {
        local pool="$1" key="$2" is_up="$3" is_win="${4:-0}"
        if _pool_has "$pool" "$key"; then
            if [ "$key" = "direct" ]; then
                echo "${RED}  [ ● ]   ${NC}"
            elif [ "$is_up" -eq 1 ]; then
                if [ "$is_win" -eq 1 ]; then
                    echo "${GREEN}  [ ★ ]   ${NC}"
                else
                    echo "${GREEN}  [ ● ]   ${NC}"
                fi
            else
                echo "${YELLOW}  [ ● ]   ${NC}"
            fi
        else
            echo "  [   ]   "
        fi
    }

    _ctor_ping_parts() {
        local val="$1" is_up="$2"
        if [ "$is_up" -ne 1 ]; then
            echo "NONE|—"
        elif [[ "$val" =~ ^[0-9]+$ ]] && (( val > 0 )); then
            echo "CYAN|${val} мс"
        elif [ "$val" = "0" ]; then
            echo "RED|таймаут"
        else
            echo "NONE|—"
        fi
    }

    while true; do
        if [ "$need_refresh" -eq 1 ]; then
            load_settings 2>/dev/null || true
            sb_ver="Не уст."
            [ -x "$SINGBOX_BIN" ] && sb_ver=$("$SINGBOX_BIN" version 2>/dev/null | awk '/sing-box version/ {print "v"$3}' | head -n1 || echo "ОК")

            IFS='|' read -r act_op act_psi act_warp act_pr1 act_pr2 <<< "$(_get_active_tunnels)"

            _m=""; _s=""; d_op="-1"; d_psi="-1"; d_warp="-1"; d_pr1="-1"; d_pr2="-1"
            if (( act_op + act_psi + act_warp + act_pr1 + act_pr2 > 0 )); then
                IFS='|' read -r _m _s d_op d_psi d_warp d_pr1 d_pr2 <<< "$(_probe_active_tunnels_rtt "$act_op" "$act_psi" "$act_warp" "$act_pr1" "$act_pr2")"
            fi

            exit_ip=$(get_real_exit_ip "0")
            sec_ip=$(get_secondary_exit_ip "0")

            preset_cnt=0
            IFS=',' read -ra _p_arr <<< "${SB_SITES_PRESETS:-}"
            for _pi in "${_p_arr[@]}"; do [ -n "$_pi" ] && ((preset_cnt++)); done
            custom_cnt=$(awk '!/^(#|[[:space:]]*$)/ {c++} END {print c+0}' "$SB_DOM_SITES" 2>/dev/null)
            srs_cnt=0
            [ -d "$SB_RULESETS_DIR" ] && srs_cnt=$(find "$SB_RULESETS_DIR" -name "*.srs" -size +64c 2>/dev/null | wc -l)

            need_refresh=0
        fi

        local h_col1 h_col2
        if [ "$active_col" = "main" ]; then
            h_col1="${YELLOW}»Основной«${NC}"
            h_col2="  Сайты   "
        else
            h_col1=" Основной "
            h_col2="${YELLOW} »Сайты«  ${NC}"
        fi

        local st_op_t="ВЫКЛ" st_op_c="$YELLOW"
        [ "$act_op" -eq 1 ] && { st_op_t="ВКЛ (${OPERA_COUNTRY:-EU})"; st_op_c="$GREEN"; }

        local psi_c_lbl="${PSIPHON_COUNTRY:-CZ}"
        local st_psi_t="ВЫКЛ" st_psi_c="$YELLOW"
        if [ "$act_psi" -eq 1 ]; then
            [ "$psi_c_lbl" = "AUTO" ] && st_psi_t="ВКЛ(AUTO)" || st_psi_t="ВКЛ (${psi_c_lbl})"
            st_psi_c="$GREEN"
        fi

        local st_warp_t="ВЫКЛ" st_warp_c="$YELLOW"
        [ "$act_warp" -eq 1 ] && { st_warp_t="ВКЛ(авто)"; st_warp_c="$GREEN"; }

        local w1_name="WG1" st_pr1_t="ВЫКЛ" st_pr1_c="$YELLOW"
        [ -n "${ACTIVE_EXTWG1_CFG:-}" ] && w1_name="WG1 ${ACTIVE_EXTWG1_CFG}"
        [ "$act_pr1" -eq 1 ] && { st_pr1_t="ВКЛ"; st_pr1_c="$GREEN"; }

        local w2_name="WG2" st_pr2_t="ВЫКЛ" st_pr2_c="$YELLOW"
        [ -n "${ACTIVE_EXTWG2_CFG:-}" ] && w2_name="WG2 ${ACTIVE_EXTWG2_CFG}"
        [ "$act_pr2" -eq 1 ] && { st_pr2_t="ВКЛ"; st_pr2_c="$GREEN"; }

        local eff_m_draft eff_s_draft f_main f_sites
        eff_m_draft=$(_pool_filter_active "$draft_main" "$act_op" "$act_psi" "$act_warp" "$act_pr1" "$act_pr2")
        eff_s_draft=$(_pool_filter_active "$draft_sites" "$act_op" "$act_psi" "$act_warp" "$act_pr1" "$act_pr2")
        f_main=$(_pool_pretty_formula "$eff_m_draft" "Kill Switch (нет активных)")
        if [ -z "$eff_s_draft" ] || [ "$eff_s_draft" = "$eff_m_draft" ]; then
            f_sites="как Основной"
        else
            f_sites=$(_pool_pretty_formula "$eff_s_draft")
        fi

        local win_main="" win_sites=""
        case "$_m" in
            opera-out)   win_main="opera" ;;
            psiphon-out) win_main="psiphon" ;;
            warp-out)    win_main="warp" ;;
            extwg1-out)  win_main="wg1" ;;
            extwg2-out) win_main="wg2" ;;
        esac
        case "$_s" in
            opera-out)   win_sites="opera" ;;
            psiphon-out) win_sites="psiphon" ;;
            warp-out)    win_sites="warp" ;;
            extwg1-out)  win_sites="wg1" ;;
            extwg2-out) win_sites="wg2" ;;
        esac

        clear
        echo -e "${CYAN}=========================================================${NC}"
        echo -e " Конструктор маршрутизации Sing-box ${YELLOW}${sb_ver}${NC}"
        echo -e "${CYAN}=========================================================${NC}"
        echo -e " Туннель        Статус / Пинг       ${h_col1} ${h_col2}"
        echo -e " -------------------------------------------------------"

        local _rows=(
            "1|opera|Opera|${st_op_t}|${st_op_c}|${d_op}|${act_op}"
            "2|psiphon|Psiphon|${st_psi_t}|${st_psi_c}|${d_psi}|${act_psi}"
            "3|warp|WARP CF|${st_warp_t}|${st_warp_c}|${d_warp}|${act_warp}"
            "4|wg1|${w1_name}|${st_pr1_t}|${st_pr1_c}|${d_pr1}|${act_pr1}"
            "5|wg2|${w2_name}|${st_pr2_t}|${st_pr2_c}|${d_pr2}|${act_pr2}"
            "6|direct|Direct VPS|Открыт IP|${RED}|-1|1"
        )
        local _row r_num r_key r_name r_st r_stc r_d r_up
        local p_name p_st p_pc p_pt p_ping p_pclr c1 c2 w1 w2
        for _row in "${_rows[@]}"; do
            IFS='|' read -r r_num r_key r_name r_st r_stc r_d r_up <<< "$_row"
            p_name=$(_pad_right "$r_name" 12)
            p_st=$(_pad_right "$r_st" 9)
            if [ "$r_key" = "direct" ]; then
                p_pclr=""
                p_ping=$(_pad_right "—" 8)
            else
                IFS='|' read -r p_pc p_pt <<< "$(_ctor_ping_parts "$r_d" "$r_up")"
                case "$p_pc" in
                    CYAN) p_pclr="$CYAN" ;;
                    RED)  p_pclr="$RED" ;;
                    *)    p_pclr="" ;;
                esac
                p_ping=$(_pad_right "$p_pt" 8)
            fi
            w1=0; w2=0
            if [ "$draft_main" = "${SB_MAIN_POOL:-}" ] && [[ "$eff_m_draft" == *,* ]] && [ "$r_key" = "$win_main" ]; then
                w1=1
            fi
            if [ "$draft_sites" = "${SB_SITES_POOL:-}" ] && [[ "$eff_s_draft" == *,* ]] && [ "$r_key" = "$win_sites" ]; then
                w2=1
            fi
            c1=$(_ctor_chk "$draft_main" "$r_key" "$r_up" "$w1")
            c2=$(_ctor_chk "$draft_sites" "$r_key" "$r_up" "$w2")
            echo -e " ${YELLOW}${r_num}.${NC} ${p_name}${r_stc}${p_st}${NC} ${p_pclr}${p_ping}${NC}  ${c1} ${c2}"
        done

        echo -e "${CYAN}=========================================================${NC}"
        echo -e " IP выхода:  ${GREEN}${exit_ip}${NC}"
        [ -n "$sec_ip" ] && echo -e " IP сайтов:  ${GREEN}${sec_ip}${NC}"
        if [ "$draft_main" != "${SB_MAIN_POOL:-}" ] || [ "$draft_sites" != "${SB_SITES_POOL:-}" ]; then
            echo -e " ${YELLOW}* Есть несохраненные изменения — Enter применить (X - сброс)${NC}"
        fi
        echo -e "${CYAN}=========================================================${NC}"
        echo -e " ${YELLOW}[TAB/C]${NC} колонка  ${YELLOW}[1-6]${NC} галочка  (${GREEN}★${NC} активный)"
        echo -e " ${YELLOW}[Enter]${NC} применить"
        echo -e " ${YELLOW}[T]${NC} Туннели (страны/профили/трафик)"
        echo -e " ${YELLOW}[S]${NC} Выборочные сайты или сервисы (${preset_cnt}+${custom_cnt})"
        echo -e " ${YELLOW}[E]${NC} Настройки (DNS/тайминги/Geo/торренты)"
        echo -e " ${YELLOW}[R]${NC} Обновить   ${YELLOW}[0]${NC} Назад"
        echo -e "${CYAN}=========================================================${NC}"
        printf " Нажмите клавишу: "

        local key="" seq=""
        IFS= read -rsn1 key || break

        if [[ "$key" == $'\x1b' ]]; then
            IFS= read -rsn2 -t 0.05 seq || true
            if [[ "$seq" == "[C" || "$seq" == "[D" ]]; then
                [ "$active_col" = "main" ] && active_col="sites" || active_col="main"
            fi
            continue
        fi

        case "$key" in
            $'\t'|c|C)
                [ "$active_col" = "main" ] && active_col="sites" || active_col="main"
                ;;
            1|2|3|4|5|6)
                local t_key=""
                case "$key" in
                    1) t_key="opera" ;;
                    2) t_key="psiphon" ;;
                    3) t_key="warp" ;;
                    4) t_key="wg1" ;;
                    5) t_key="wg2" ;;
                    6) t_key="direct" ;;
                esac
                if [ "$active_col" = "main" ]; then
                    draft_main=$(_pool_toggle_item "$draft_main" "$t_key")
                else
                    draft_sites=$(_pool_toggle_item "$draft_sites" "$t_key")
                fi
                ;;
            "")
                echo ""
                local norm_m norm_s
                norm_m=$(_pool_normalize "$draft_main")
                norm_s=$(_pool_normalize "$draft_sites")
                [ "$norm_s" = "$norm_m" ] && norm_s=""

                if [ "$norm_m" = "${SB_MAIN_POOL:-}" ] && [ "$norm_s" = "${SB_SITES_POOL:-}" ]; then
                    draft_main="$norm_m"
                    draft_sites="$norm_s"
                    need_refresh=1
                    continue
                fi

                local eff_m_chk
                eff_m_chk=$(_pool_filter_active "$norm_m" "$act_op" "$act_psi" "$act_warp" "$act_pr1" "$act_pr2")

                if [ "$norm_m" = "direct" ] && [ "${SB_MAIN_POOL:-}" != "direct" ]; then
                    local dir_conf
                    echo -e "\n ${RED}ВНИМАНИЕ: Основной трафик пойдет напрямую с IP VPS!${NC}"
                    read -r -p " Подтвердить переключение на Открытый IP? (y/N): " dir_conf
                    if [[ ! "$dir_conf" =~ ^[yY]$ ]]; then
                        draft_main="${SB_MAIN_POOL:-}"
                        draft_sites="${SB_SITES_POOL:-}"
                        continue
                    fi
                elif [ -z "$eff_m_chk" ]; then
                    local ks_conf
                    echo -e "\n ${RED}ВНИМАНИЕ: В «Основном» нет ни одного активного туннеля!${NC}"
                    echo -e " ${YELLOW}Включится Kill Switch (весь трафик клиентов будет заблокирован).${NC}"
                    read -r -p " Применить такой режим? (y/N): " ks_conf
                    if [[ ! "$ks_conf" =~ ^[yY]$ ]]; then
                        continue
                    fi
                fi

                SB_MAIN_POOL="$norm_m"
                SB_SITES_POOL="$norm_s"
                _apply_sb_pools_live_or_reload
                draft_main="${SB_MAIN_POOL:-}"
                draft_sites="${SB_SITES_POOL:-}"
                sleep 1
                need_refresh=1
                ;;
            x|X)
                draft_main="${SB_MAIN_POOL:-}"
                draft_sites="${SB_SITES_POOL:-}"
                ;;
            t|T)
                echo ""
                tunnels_management_menu
                load_settings 2>/dev/null || true
                draft_main="${SB_MAIN_POOL:-}"
                draft_sites="${SB_SITES_POOL:-}"
                need_refresh=1
                ;;
            s|S)
                echo ""
                ensure_sb_geo_resources "0"
                select_sites_pool_rules
                load_settings 2>/dev/null || true
                draft_main="${SB_MAIN_POOL:-}"
                draft_sites="${SB_SITES_POOL:-}"
                need_refresh=1
                ;;
            e|E)
                echo ""
                singbox_engineering_menu
                load_settings 2>/dev/null || true
                draft_main="${SB_MAIN_POOL:-}"
                draft_sites="${SB_SITES_POOL:-}"
                need_refresh=1
                ;;
            r|R)
                invalidate_exit_ip_cache
                need_refresh=1
                ;;
            0|q|Q)
                echo ""
                return
                ;;
        esac
    done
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

singbox_engineering_menu() {
    while true; do
        clear
        load_settings 2>/dev/null || true

        local WD_STATUS="${YELLOW}ОТКЛЮЧЕН${NC}"
        systemctl is-active --quiet angum-watchdog.timer 2>/dev/null && WD_STATUS="${GREEN}АКТИВЕН (каждые 2 мин)${NC}"

        local GEO_UPD_STATUS="${YELLOW}ОТКЛЮЧЕНО${NC}"
        systemctl is-active --quiet angum-geo-update.timer 2>/dev/null && GEO_UPD_STATUS="${GREEN}АКТИВНО (раз в неделю)${NC}"

        local BT_STATUS="${GREEN}Блокировка ВКЛ${NC}"
        [ "${TORRENT_BLOCK:-on}" != "on" ] && BT_STATUS="${YELLOW}Блокировка ВЫКЛ${NC}"

        local srs_cnt=0 gb_cnt=""
        [ -d "$SB_RULESETS_DIR" ] && srs_cnt=$(find "$SB_RULESETS_DIR" -name "*.srs" -size +64c 2>/dev/null | wc -l)
        [ -f "$SB_RULESETS_DIR/geoblock.count" ] && gb_cnt=" | GeoBlock: $(cat "$SB_RULESETS_DIR/geoblock.count" 2>/dev/null) доменов"

        echo -e "${CYAN}=========================================================${NC}"
        echo -e " Инженерные настройки маршрутизатора Sing-box"
        echo -e "${CYAN}=========================================================${NC}"
        echo -e " Тайминги:    Интервал: ${YELLOW}${SB_URLTEST_INTERVAL:-60s}${NC} | Порог: ${YELLOW}${SB_URLTEST_TOLERANCE:-100} мс${NC}"
        echo -e " Стек TUN:    ${CYAN}${SB_TUN_STACK:-system}${NC} | DNS: ${CYAN}${CLIENT_DNS:-1.1.1.1, 1.0.0.1}${NC}"
        echo -e " Базы Geo:    ${GREEN}${srs_cnt}${NC}${gb_cnt}"
        echo -e " Торренты:    $BT_STATUS"
        echo -e " Watchdog:    $WD_STATUS"
        echo -e " Geo-апдейт:  $GEO_UPD_STATUS"
        echo -e "${CYAN}=========================================================${NC}"
        echo " 1. Настроить тайминги сплитов"
        echo " 2. GeoIP / Geosite / GeoBlock: обновить базы сейчас"
        echo " 3. Автообновление Geo-баз (раз в неделю): вкл / выкл"
        echo " 4. Изменить DNS-серверы для клиентов"
        echo " 5. Watchdog туннелей: включить / отключить"
        echo " 6. Блокировка торрентов: включить / отключить"
        echo " 7. Сменить стек TUN sb0 (system/mixed/gvisor)"
        echo " 8. Показать конфиг $SINGBOX_CONF"
        echo " 9. Принудительно перезапустить службу Sing-box"
        echo " 0. Назад в конструктор"
        echo -e "${CYAN}=========================================================${NC}"

        local e_opt
        read -r -p " Выберите действие (0-9): " e_opt
        case "${e_opt:-0}" in
            1) configure_singbox_timings ;;
            2)
                ensure_sb_geo_resources "1"
                reload_active_singbox
                echo -e " ${GREEN}Базы доменов GeoIP/Geosite/GeoBlock обновлены!${NC}"
                read -r -p " Нажмите Enter..."
                ;;
            3)
                if systemctl is-active --quiet angum-geo-update.timer 2>/dev/null; then
                    remove_geo_autoupdate
                    echo -e " ${YELLOW}Автообновление Geo-баз отключено.${NC}"
                else
                    setup_geo_autoupdate
                    echo -e " ${GREEN}Еженедельное автообновление Geo-баз активировано!${NC}"
                fi
                sleep 1
                ;;
            4) change_dns_settings ;;
            5)
                if systemctl is-active --quiet angum-watchdog.timer 2>/dev/null; then
                    remove_ext_watchdog
                    echo -e " ${YELLOW}Watchdog отключен.${NC}"
                else
                    setup_ext_watchdog
                    echo -e " ${GREEN}Watchdog активирован!${NC}"
                fi
                sleep 1
                ;;
            6)
                if [ "${TORRENT_BLOCK:-on}" = "on" ]; then
                    TORRENT_BLOCK="off"
                    echo -e " ${YELLOW}Блокировка торрент-трафика отключена.${NC}"
                else
                    TORRENT_BLOCK="on"
                    echo -e " ${GREEN}Блокировка торрент-трафика включена!${NC}"
                fi
                save_settings
                reload_active_singbox
                sleep 1
                ;;
            7)
                local st_s
                read -r -p " Введите стек (1 - system, 2 - mixed, 3 - gvisor, Enter - отмена): " st_s
                case "$st_s" in
                    1) SB_TUN_STACK="system" ;;
                    2) SB_TUN_STACK="mixed" ;;
                    3) SB_TUN_STACK="gvisor" ;;
                    *) continue ;;
                esac
                save_settings
                reload_active_singbox
                sleep 1
                ;;
            8)
                echo ""
                if [ -f "$SINGBOX_CONF" ]; then
                    "$SINGBOX_BIN" check -c "$SINGBOX_CONF" 2>&1 && echo -e " ${GREEN}[OK] Синтаксис singbox.json корректен!${NC}\n"
                    cat "$SINGBOX_CONF"
                fi
                read -r -p " Нажмите Enter..."
                ;;
            9) reload_active_singbox; sleep 1 ;;
            0) return ;;
            *) echo -e " ${RED}Неверный выбор!${NC}"; sleep 1 ;;
        esac
    done
}

select_sites_pool_rules() {
    load_settings 2>/dev/null || true
    ensure_sb_domains_file

    while true; do
        local cur_p=",${SB_SITES_PRESETS:-google,youtube,ai,apple,spotify,telegram,geoblock},"
        local gb_cnt_txt=""
        if [ -f "$SB_RULESETS_DIR/geoblock.count" ]; then
            gb_cnt_txt=" (~$(cat "$SB_RULESETS_DIR/geoblock.count" 2>/dev/null) доменов)"
        fi
        local keys=("google" "youtube" "ai" "apple" "spotify" "telegram" "discord" "netflix" "meta" "twitter" "geoblock")
        local titles=(
            "Google (Поиск, Gmail, Карты, Play)"
            "YouTube (Видео и стримы без рекламы)"
            "Все AI (OpenAI, Claude, Gemini, Grok, Copilot)"
            "Apple (iCloud, AppStore, Apple Music)"
            "Spotify (Музыка и подкасты)"
            "Telegram (Домены + GeoIP подсети мессенджера)"
            "Discord (Голосовые чаты и сообщения)"
            "Netflix (Стриминг видео)"
            "Meta (Instagram, Facebook, WhatsApp)"
            "X / Twitter"
            "GeoBlock (Сервисы, ограничившие доступ из РФ${gb_cnt_txt})"
        )

        clear
        echo -e "${CYAN}=========================================================${NC}"
        echo -e " Настройка сайтов и категорий для пула «Сайты»"
        echo -e "${CYAN}=========================================================${NC}"
        echo -e " Текущая схема: $(get_active_tunnel_status_str)"
        echo -e " Отмеченные категории и свои домены направляются через"
        echo -e " туннели, отмеченные в колонке ${CYAN}«Сайты»${NC} конструктора.\n"

        local idx k badge
        for idx in "${!keys[@]}"; do
            k="${keys[$idx]}"
            if [[ "$cur_p" == *",$k,"* ]]; then
                badge="${GREEN}[ВКЛ] ${NC}"
            else
                badge="${YELLOW}[ВЫКЛ]${NC}"
            fi
            printf " %b%2d)%b %b %s\n" "${YELLOW}" "$((idx + 1))" "${NC}" "$badge" "${titles[$idx]}"
        done

        local custom_cnt
        custom_cnt=$(awk '!/^(#|[[:space:]]*$)/ {c++} END {print c+0}' "$SB_DOM_SITES" 2>/dev/null)
        echo -e "---------------------------------------------------------"
        echo -e " ${YELLOW}C)${NC} Редактировать свой список доменов, сейчас: ${CYAN}${custom_cnt} шт.${NC}"
        echo -e " ${YELLOW}U)${NC} Обновить базу GeoBlock из GitHub прямо сейчас"
        echo -e " ${YELLOW}A)${NC} Включить ВСЕ категории"
        echo -e " ${YELLOW}0)${NC} Сохранить и применить"
        echo -e "${CYAN}=========================================================${NC}"

        local sel
        echo -e " Введите номер категории (1-11) для переключения, C/U/A"
        read -r -p " или 0 для сохранения: " sel
        case "$sel" in
            0|"")
                save_settings
                reload_active_singbox
                if [ -z "${SB_SITES_POOL:-}" ]; then
                    echo -e " ${YELLOW}Список сохранен. Отметьте туннель в колонке «Сайты»,${NC}"
					echo -e " ${YELLOW}чтобы пустить список Сайтов в отдельный туннель.${NC}"
                    sleep 3
                fi
                break
                ;;
            [cC])
                _edit_domain_list_file "$SB_DOM_SITES" "Свои домены для пула «Сайты»"
                ;;
            [uU])
                ensure_sb_geo_resources "1"
                sleep 1
                ;;
            [aA])
                SB_SITES_PRESETS="google,youtube,ai,apple,spotify,telegram,discord,netflix,meta,twitter,geoblock"
                save_settings
                ;;
            *)
                if [[ "$sel" =~ ^[0-9]+$ ]] && (( sel >= 1 && sel <= 11 )); then
                    local t_key="${keys[$((sel - 1))]}"
                    local new_list=()
                    local item found=0
                    IFS=',' read -ra cur_arr <<< "${SB_SITES_PRESETS:-}"
                    for item in "${cur_arr[@]}"; do
                        [ -z "$item" ] && continue
                        if [ "$item" = "$t_key" ]; then
                            found=1
                        else
                            new_list+=("$item")
                        fi
                    done
                    [ "$found" -eq 0 ] && new_list+=("$t_key")
                    local IFS=","
                    SB_SITES_PRESETS="${new_list[*]}"
                    save_settings
                fi
                ;;
        esac
    done
}

ensure_sb_domains_file() {
    mkdir -p "$WORKDIR"
    if [ ! -f "$SB_DOM_SITES" ]; then
        cat << 'EOF' > "$SB_DOM_SITES"
linkedin.com
habr.com
speedtest.net
EOF
        chmod 600 "$SB_DOM_SITES"
    fi
}

_edit_domain_list_file() {
    local target_file="$1"
    local list_title="$2"
    ensure_sb_domains_file
    while true; do
        clear
        echo -e "${CYAN}=========================================================${NC}"
        echo -e " Редактирование списка: ${YELLOW}${list_title}${NC}"
        echo -e " Файл: ${CYAN}${target_file}${NC}"
        echo -e "${CYAN}=========================================================${NC}"
        if [ -s "$target_file" ]; then
            nl -ba "$target_file"
        else
            echo -e " ${YELLOW}(Список пуст)${NC}"
        fi
        echo -e "${CYAN}=========================================================${NC}"
        echo " 1. Добавить свой домен (например, rezka.ag)"
        echo " 2. Удалить домен по номеру строки или имени"
        echo " 3. Сбросить этот список к значениям по умолчанию"
        echo " 0. Назад (сохранить и применить)"
        local d_act
        read -r -p " Выбор (0-3): " d_act
        case "$d_act" in
            1)
                local new_d
                read -r -p "Введите домен (например, rezka.ag): " new_d
                new_d=$(echo "$new_d" | tr '[:upper:]' '[:lower:]' | sed -E 's|^https?://||; s|/.*$||; s/^[[:space:]]+//; s/[[:space:]]+$//')
                if [[ "$new_d" =~ ^(\.[a-z0-9-]{2,}|[a-z0-9.-]+\.[a-z0-9-]{2,})$ ]]; then
                    if ! grep -qxF "$new_d" "$target_file"; then
                        echo "$new_d" >> "$target_file"
                        echo -e " ${GREEN}Домен $new_d добавлен!${NC}"
                    else
                        echo -e " ${YELLOW}Такой домен уже есть в списке.${NC}"
                    fi
                else
                    echo -e " ${RED}Некорректный формат домена!${NC}"
                fi
                sleep 1
                ;;
            2)
                local del_target
                read -r -p " Введите номер строки или точное имя домена для удаления: " del_target
                if [[ "$del_target" =~ ^[0-9]+$ ]]; then
                    sed -i "${del_target}d" "$target_file"
                    echo -e " ${GREEN}Строка $del_target удалена.${NC}"
                elif [ -n "$del_target" ]; then
                    grep -vxF "$del_target" "$target_file" | write_atomic "$target_file" 600
                    echo -e " ${GREEN}Домен $del_target удален.${NC}"
                fi
                sleep 1
                ;;
            3)
                rm -f "$target_file"
                ensure_sb_domains_file
                echo -e " ${GREEN}Список восстановлен по умолчанию!${NC}"
                sleep 1
                ;;
            0|"")
                reload_active_singbox
                break
                ;;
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

setup_geo_autoupdate() {
    cat << EOF > /etc/systemd/system/angum-geo-update.service
[Unit]
Description=AmneziaWG Sing-box GeoIP/Geosite/GeoBlock Auto-Update
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$SHORTCUT_BIN --update-geo
EOF

    cat << 'EOF' > /etc/systemd/system/angum-geo-update.timer
[Unit]
Description=Weekly auto-update of Sing-box GeoIP/Geosite/GeoBlock databases

[Timer]
OnCalendar=weekly
RandomizedDelaySec=6h
Persistent=true
Unit=angum-geo-update.service

[Install]
WantedBy=timers.target
EOF

    systemctl daemon-reload 2>/dev/null || true
    systemctl enable --now angum-geo-update.timer >/dev/null 2>&1 || true
}

remove_geo_autoupdate() {
    systemctl disable --now angum-geo-update.timer >/dev/null 2>&1 || true
    systemctl stop angum-geo-update.service >/dev/null 2>&1 || true
    rm -f /etc/systemd/system/angum-geo-update.timer /etc/systemd/system/angum-geo-update.service
    systemctl daemon-reload 2>/dev/null || true
}
