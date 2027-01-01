#!/bin/bash
# Angum — Sing-box Router, Pools, Clash API, Geo Rulesets & Constructor UI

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

_normalize_sb_pools() {
    SB_MAIN_POOL=$(_pool_normalize "${SB_MAIN_POOL:-}")
    SB_SITES_POOL=$(_pool_normalize "${SB_SITES_POOL:-}")
    [ "$SB_SITES_POOL" = "$SB_MAIN_POOL" ] && SB_SITES_POOL=""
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
StartLimitIntervalSec=0

[Service]
Type=simple
Environment=GOMEMLIMIT=$(_angum_go_memlimit singbox)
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
    if not pool_tags or not any(t in tcp_only for t in pool_tags):
        return None, []
    u_members = [t for t in pool_tags if t in udp_tags or t == "direct-out"]
    if not u_members:
        return "__REJECT__", []
    if not is_multi:
        return None, []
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
    local target_conf="${1:-$SINGBOX_CONF}"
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

    python3 - "$target_conf" "$has_opera" "$has_psiphon" "$has_warp" "$has_extwg1" "$has_extwg2" \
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
    if not pool_tags or not any(t in tcp_only for t in pool_tags):
        return None, []
    u_members = [t for t in pool_tags if t in udp_tags or t == "direct-out"]
    if not u_members:
        return "__REJECT__", []
    if not is_multi:
        return None, []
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
if has_warp == "1":
    dns_servers.append(make_dns_server("dns-warp", "warp-out"))
    dns_rules.append({"inbound": ["warp-probe-in"], "server": "dns-warp"})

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
    {"ip_cidr": ["198.18.0.0/15", "100.64.0.0/10"], "action": "reject"},
    {"ip_version": 6, "action": "reject"},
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
            if not any(s.get("tag") == "dns-direct" for s in dns_servers):
                dns_servers.append(make_dns_server("dns-direct", "direct-out"))
            dns_rules.append({
                "type": "logical",
                "mode": "and",
                "rules": [
                    {"inbound": ["tun-in"]},
                    {"source_ip_cidr": [f"{sub_clean}.0.0/16"], "invert": True},
                    {"domain_suffix": sorted(of_doms)},
                ],
                "server": "dns-direct",
            })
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

        if sites_udp_target == "__REJECT__":
            if pr_srs:    rules.append({"rule_set": pr_srs, "network": ["udp"], "action": "reject"})
            if pr_doms:   rules.append({"domain_suffix": sorted(pr_doms), "network": ["udp"], "action": "reject"})
            if use_tg_ip: rules.append({"ip_cidr": TELEGRAM_CIDRS, "network": ["udp"], "action": "reject"})
        elif sites_udp_target:
            if pr_srs:    rules.append({"rule_set": pr_srs, "network": ["udp"], "outbound": sites_udp_target})
            if pr_doms:   rules.append({"domain_suffix": sorted(pr_doms), "network": ["udp"], "outbound": sites_udp_target})
            if use_tg_ip: rules.append({"ip_cidr": TELEGRAM_CIDRS, "network": ["udp"], "outbound": sites_udp_target})

        if pr_srs:    rules.append({"rule_set": pr_srs, "outbound": "sites-select"})
        if pr_doms:   rules.append({"domain_suffix": sorted(pr_doms), "outbound": "sites-select"})
        if use_tg_ip: rules.append({"ip_cidr": TELEGRAM_CIDRS, "outbound": "sites-select"})

    if main_udp_target == "__REJECT__":
        rules.append({"network": ["udp"], "action": "reject"})
    elif main_udp_target:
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

    chmod 600 "$target_conf"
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

singbox_engineering_menu() {
    while true; do
        clear
        load_settings 2>/dev/null || true

        local GEO_UPD_STATUS="${YELLOW}ОТКЛЮЧЕНО${NC}"
        systemctl is-active --quiet angum-geo-update.timer 2>/dev/null && GEO_UPD_STATUS="${GREEN}АКТИВНО (раз в неделю)${NC}"

        local BT_STATUS="${GREEN}Блокировка ВКЛ${NC}"
        [ "${TORRENT_BLOCK:-on}" != "on" ] && BT_STATUS="${YELLOW}Блокировка ВЫКЛ${NC}"

        local srs_cnt=0 gb_cnt=""
        [ -d "$SB_RULESETS_DIR" ] && srs_cnt=$(find "$SB_RULESETS_DIR" -name "*.srs" -size +64c 2>/dev/null | wc -l)
        [ -f "$SB_RULESETS_DIR/geoblock.count" ] && gb_cnt=" | GeoBlock: $(cat "$SB_RULESETS_DIR/geoblock.count" 2>/dev/null)"

        echo -e "${CYAN}=========================================================${NC}"
        echo -e " Инженерные настройки маршрутизатора Sing-box"
        echo -e "${CYAN}=========================================================${NC}"
        echo -e " Тайминги:    ${YELLOW}${SB_URLTEST_INTERVAL:-60s}${NC} | порог: ${YELLOW}${SB_URLTEST_TOLERANCE:-100} мс${NC}"
        echo -e " DNS клиентов:${CYAN} ${CLIENT_DNS:-1.1.1.1, 1.0.0.1}${NC}"
        echo -e " Базы Geo:    ${GREEN}${srs_cnt}${NC}${gb_cnt}"
        echo -e " Торренты:    $BT_STATUS"
        echo -e " Geo-апдейт:  $GEO_UPD_STATUS"
        echo -e "${CYAN}=========================================================${NC}"
        echo " 1. Настроить тайминги сплитов"
        echo " 2. Обновить базы GeoIP / Geosite / GeoBlock"
        echo " 3. Автообновление Geo-баз: вкл / выкл"
        echo " 4. Изменить DNS-серверы для клиентов"
        echo " 5. Блокировка торрентов: вкл / выкл"
        echo " 6. Показать конфиг Sing-box"
        echo " 7. Перезапустить службу Sing-box"
        echo " 0. Назад в конструктор"
        echo -e "${CYAN}=========================================================${NC}"

        local e_opt
        read -r -p " Выберите действие (0-7): " e_opt
        case "${e_opt:-0}" in
            1) configure_singbox_timings ;;
            2)
                ensure_sb_geo_resources "1"
                reload_active_singbox
                echo -e " ${GREEN}Geo-базы обновлены и применены!${NC}"
                sleep 1.5
                ;;
            3)
                if systemctl is-active --quiet angum-geo-update.timer 2>/dev/null; then
                    remove_geo_autoupdate
                    echo -e " ${YELLOW}Автообновление Geo-баз отключено.${NC}"
                else
                    setup_geo_autoupdate
                    echo -e " ${GREEN}Автообновление Geo-баз включено!${NC}"
                fi
                sleep 1.5
                ;;
            4) change_dns_settings ;;
            5)
                if [ "${TORRENT_BLOCK:-on}" = "on" ]; then
                    TORRENT_BLOCK="off"
                    echo -e " ${YELLOW}Блокировка торрентов отключена.${NC}"
                else
                    TORRENT_BLOCK="on"
                    echo -e " ${GREEN}Блокировка торрентов включена.${NC}"
                fi
                save_settings
                reload_active_singbox
                sleep 1.5
                ;;
            6)
                clear
                if [ -f "$SINGBOX_CONF" ]; then
                    cat "$SINGBOX_CONF"
                else
                    echo -e " ${RED}Файл $SINGBOX_CONF не найден.${NC}"
                fi
                echo ""
                read -r -p " Нажмите Enter..."
                ;;
            7)
                reload_active_singbox
                echo -e " ${GREEN}Служба Sing-box перезапущена!${NC}"
                sleep 1.5
                ;;
            0) return ;;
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
