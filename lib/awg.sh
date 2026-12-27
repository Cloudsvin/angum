#!/bin/bash
# Angum — AmneziaWG 3.1 (PPA, DKMS, Obfuscation, CPS, Port & DNS)

ensure_kernel_dkms_sync() {
    local mode="${1:-full}"
    if [ "$mode" = "quick" ] && modinfo amneziawg >/dev/null 2>&1; then
        if [ -f /etc/apt/apt.conf.d/99-angum-kernel-sync ] && ! grep -q "'\$k'" /etc/apt/apt.conf.d/99-angum-kernel-sync 2>/dev/null; then
            return 0
        fi
    fi

    command -v dkms >/dev/null 2>&1 || return 0
    local dkms_src
    dkms_src=$(find /usr/src -maxdepth 1 -type d -name "amneziawg-*" 2>/dev/null | head -n 1)
    [ -z "$dkms_src" ] && return 0

    local awg_ver="${dkms_src##*/amneziawg-}"
    local k_img k_ver hdr_cand
    for k_img in /boot/vmlinuz-*; do
        [ -e "$k_img" ] || continue
        k_ver="${k_img#/boot/vmlinuz-}"
        if [ ! -d "/lib/modules/${k_ver}/build" ]; then
            hdr_cand=$(apt-cache policy "linux-headers-${k_ver}" 2>/dev/null | awk '/Candidate:/ {print $2}')
            if [ -n "$hdr_cand" ] && [ "$hdr_cand" != "(none)" ]; then
                apt_safe install -y "linux-headers-${k_ver}" >> "$LOG_FILE" 2>&1 || true
            fi
        fi
        if [ -d "/lib/modules/${k_ver}/build" ] && ! dkms status -m amneziawg -v "$awg_ver" -k "$k_ver" 2>/dev/null | grep -q "installed"; then
            echo -e " Адаптация к новому ядру ${k_ver}..."
            echo -e " Автоматическая сборка модуля AWG 3.1 (DKMS)..."
            dkms add -m amneziawg -v "$awg_ver" >> "$LOG_FILE" 2>&1 || true
            dkms build -m amneziawg -v "$awg_ver" -k "$k_ver" >> "$LOG_FILE" 2>&1 || true
            dkms install -m amneziawg -v "$awg_ver" -k "$k_ver" >> "$LOG_FILE" 2>&1 || true
            depmod -a "$k_ver" >> "$LOG_FILE" 2>&1 || true
        fi
    done

    if [ ! -f /etc/apt/apt.conf.d/99-angum-kernel-sync ] || grep -qE "(\\\\\"|'\\\$k')" /etc/apt/apt.conf.d/99-angum-kernel-sync 2>/dev/null; then
        cat << 'EOF' > /etc/apt/apt.conf.d/99-angum-kernel-sync
DPkg::Post-Invoke {
    "if command -v dkms >/dev/null 2>&1; then for k in /lib/modules/*/build; do [ -d $k ] && dkms autoinstall -k $(basename $(dirname $k)) >/dev/null 2>&1 || true; done; fi";
};
EOF
    fi
}

check_h_overlap() {
    local vals=("$1" "$2" "$3" "$4")
    local mins=()
    local maxs=()
    local v
    for v in "${vals[@]}"; do
        if [[ "$v" =~ ^([0-9]+)-([0-9]+)$ ]]; then
            mins+=("${BASH_REMATCH[1]}")
            maxs+=("${BASH_REMATCH[2]}")
        elif [[ "$v" =~ ^[0-9]+$ ]]; then
            mins+=("$v")
            maxs+=("$v")
        else
            return 1
        fi
    done

    local i j
    for (( i=0; i<4; i++ )); do
        if (( 10#${mins[i]} > 10#${maxs[i]} || 10#${maxs[i]} > 4294967295 )); then
            return 1
        fi
        for (( j=i+1; j<4; j++ )); do
            if (( 10#${mins[i]} <= 10#${maxs[j]} && 10#${mins[j]} <= 10#${maxs[i]} )); then
                return 1
            fi
        done
    done
    return 0
}

check_valid_num_or_range() {
    local val="$1"
    local min_allowed="${2:-0}"
    local max_allowed="${3:-4294967295}"
    if [[ "$val" =~ ^([0-9]+)(-([0-9]+))?$ ]]; then
        local r_min="${BASH_REMATCH[1]}"
        local r_max="${BASH_REMATCH[3]:-${BASH_REMATCH[1]}}"
        if (( 10#$r_min <= 10#$r_max && 10#$r_min >= 10#$min_allowed && 10#$r_max <= 10#$max_allowed )); then
            return 0
        fi
    fi
    return 1
}

get_range_bounds() {
    local val="$1"
    if [[ "$val" =~ ^([0-9]+)-([0-9]+)$ ]]; then
        echo "${BASH_REMATCH[1]} ${BASH_REMATCH[2]}"
    elif [[ "$val" =~ ^[0-9]+$ ]]; then
        echo "$val $val"
    else
        echo "0 0"
    fi
}

validate_cps_safety() {
    local total_bytes=0 idx var val rest mat tag arg hex
    for idx in 1 2 3 4 5; do
        var="I$idx"
        val="${!var:-}"
        [ -z "$val" ] && continue

        # Разрешены только переносимые теги: <b 0x...>, <r N>, <rc N>, <rd N>, <t> (без <c>)
        if ! [[ "$val" =~ ^(\<(b[[:space:]]+0x[0-9a-fA-F]+|r[[:space:]]+[0-9]+|rc[[:space:]]+[0-9]+|rd[[:space:]]+[0-9]+|t)\>)+$ ]]; then
            echo " Недопустимый синтаксис или тег (например <c>) в $var"
            return 1
        fi

        rest="$val"
        while [[ "$rest" =~ \<([a-zA-Z]+)[[:space:]]*([^\>]*)\> ]]; do
            mat="${BASH_REMATCH[0]}"
            tag="${BASH_REMATCH[1]}"
            arg="${BASH_REMATCH[2]//[[:space:]]/}"
            rest="${rest#*"$mat"}"

            case "$tag" in
                b)
                    hex="${arg#0x}"; hex="${hex#0X}"
                    if (( ${#hex} == 0 || ${#hex} % 2 != 0 )); then
                        echo " Нечетное число hex-символов в теге <b ...> параметра $var"
                        return 1
                    fi
                    total_bytes=$(( total_bytes + ${#hex} / 2 ))
                    ;;
                r|rc|rd)
                    if ! [[ "$arg" =~ ^[0-9]{1,4}$ ]] || (( 10#$arg <= 0 || 10#$arg > 1000 )); then
                        echo " Длина в теге <$tag $arg> ($var) должна быть от 1 до 1000"
                        return 1
                    fi
                    total_bytes=$(( total_bytes + 10#$arg ))
                    ;;
                t)
                    total_bytes=$(( total_bytes + 4 ))
                    ;;
            esac
        done
    done

    if (( total_bytes > 1024 )); then
        echo " Суммарный декодированный вес I1-I5 ($total_bytes байт) превышает безопасный лимит 1024 байта (риск зависания awg show)"
        return 1
    fi
    return 0
}

_awg_size_collisions() {
    local s1="$1" s2="$2" s3="$3" s4="$4" p
    p=$(( 10#$s1 - 10#$s4 + 116 ))
    (( p >= 32 && p % 16 == 0 && p != 128 )) && { echo "init ($p байт)"; return 1; }
    p=$(( 10#$s2 - 10#$s4 + 60 ))
    (( p >= 32 && p % 16 == 0 )) && { echo "response ($p байт)"; return 1; }
    p=$(( 10#$s3 - 10#$s4 + 32 ))
    (( p >= 48 && p % 16 == 0 )) && { echo "cookie ($p байт)"; return 1; }
    return 0
}

validate_obfuscation_params() {
    local quiet="${1:-0}"
    local errors=()

    for s_var in S1 S2 S3 S4; do
        local s_val="${!s_var:-}"
        if ! [[ "$s_val" =~ ^[0-9]+$ ]] || (( 10#$s_val < 12 || 10#$s_val > 1200 )); then
            errors+=("Параметр $s_var ('$s_val') должен быть числом от 12 до 1200 (требование HeaderProtectionKey)")
        fi
    done

    if [[ "${S1:-}" =~ ^[0-9]+$ && "${S2:-}" =~ ^[0-9]+$ && "${S3:-}" =~ ^[0-9]+$ && "${S4:-}" =~ ^[0-9]+$ ]]; then
        (( 10#$S1 + 56 == 10#$S2 )) && errors+=("Коллизия init/response: S1 + 56 == S2 ($S1 + 56 = $S2)")
        (( 10#$S2 + 28 == 10#$S3 )) && errors+=("Коллизия response/cookie: S2 + 28 == S3 ($S2 + 28 = $S3)")
        local col_type
        if ! col_type=$(_awg_size_collisions "$S1" "$S2" "$S3" "$S4"); then
            errors+=(" Коллизия длины пакетов данных с пакетом $col_type при S4=$S4")
        fi
    fi

    for h_var in H1 H2 H3 H4; do
        local h_val="${!h_var:-}"
        if ! check_valid_num_or_range "$h_val" 1 4294967295; then
            errors+=(" Некорректный формат или выход за 32-битный диапазон в $h_var ('$h_val')")
        fi
    done

    if ! check_h_overlap "${H1:-}" "${H2:-}" "${H3:-}" "${H4:-}"; then
        errors+=(" Диапазоны/значения заголовков H1-H4 пересекаются или некорректны")
    fi

    local cps_count=0 _ci _cvar
    for _ci in 1 2 3 4 5; do
        _cvar="I${_ci}"
        [ -n "${!_cvar:-}" ] && ((cps_count++))
    done

    if ! [[ "${JC:-}" =~ ^[0-9]+$ ]] || (( 10#$JC < 0 || 10#$JC > 122 )); then
        errors+=(" Некорректное значение Jc ('${JC:-}'), допустимо 0..122 (обход бага буфера amneziawg-go#111)")
    elif (( 10#$JC + cps_count + 1 > 128 )); then
        errors+=(" Сумма Jc ($JC) + сигнатур I1-I5 ($cps_count) + 1 превышает буфер 128 пакетов (amneziawg-go#111)")
    fi
    if ! [[ "${JMIN:-}" =~ ^[0-9]+$ ]] || (( 10#$JMIN < 0 || 10#$JMIN > 1150 )); then
        errors+=(" Некорректное значение Jmin ('${JMIN:-}'), допустимо 0..1150")
    fi
    if ! [[ "${JMAX:-}" =~ ^[0-9]+$ ]] || (( 10#$JMAX < 0 || 10#$JMAX > 1200 )); then
        errors+=(" Некорректное значение Jmax ('${JMAX:-}'), допустимо 0..1200")
    fi
    if [[ "${JMIN:-}" =~ ^[0-9]+$ && "${JMAX:-}" =~ ^[0-9]+$ ]] && (( 10#$JMIN > 10#$JMAX )); then
        errors+=(" Jmin ($JMIN) не может быть больше Jmax ($JMAX)")
    fi

    check_valid_num_or_range "${CONTENT_PADDING:-}" 0 1200 || errors+=("Некорректный ContentPaddingAddition ('${CONTENT_PADDING:-}')")
    check_valid_num_or_range "${PERSISTENT_KEEPALIVE:-}" 0 3600 || errors+=("Некорректный PersistentKeepalive ('${PERSISTENT_KEEPALIVE:-}')")
    check_valid_num_or_range "${REKEY_AFTER_TIME:-}" 10 86400 || errors+=("Некорректный RekeyAfterTime ('${REKEY_AFTER_TIME:-}')")
    check_valid_num_or_range "${REKEY_TIMEOUT:-}" 1 300 || errors+=("Некорректный RekeyTimeout ('${REKEY_TIMEOUT:-}')")
    check_valid_num_or_range "${REJECT_AFTER_TIME:-}" 20 172800 || errors+=("Некорректный RejectAfterTime ('${REJECT_AFTER_TIME:-}')")
    check_valid_num_or_range "${KEEPALIVE_TIMEOUT:-}" 1 600 || errors+=("Некорректный KeepaliveTimeout ('${KEEPALIVE_TIMEOUT:-}')")
    check_valid_num_or_range "${MAX_HANDSHAKE_ATTEMPTS:-}" 1 100 || errors+=("Некорректный MaxHandshakeAttempts ('${MAX_HANDSHAKE_ATTEMPTS:-}')")

    local rat_bounds rejat_bounds rat_max rejat_min
    rat_bounds=$(get_range_bounds "${REKEY_AFTER_TIME:-0}")
    rejat_bounds=$(get_range_bounds "${REJECT_AFTER_TIME:-0}")
    rat_max=$(echo "$rat_bounds" | awk '{print $2}')
    rejat_min=$(echo "$rejat_bounds" | awk '{print $1}')
    if (( 10#$rat_max > 0 && 10#$rejat_min > 0 && 10#$rejat_min <= 10#$rat_max )); then
        errors+=("RejectAfterTime ($REJECT_AFTER_TIME) должен быть строго больше RekeyAfterTime ($REKEY_AFTER_TIME)")
    fi

    [[ "${RANDOM_TRAILERS:-on}" =~ ^(on|off)$ ]] || errors+=("RandomTrailers должен быть on или off")
    [[ "${DISABLE_COOKIES:-on}" =~ ^(on|off)$ ]] || errors+=("DisableCookies должен быть on или off")

    local cps_err
    if ! cps_err=$(validate_cps_safety); then
        errors+=("$cps_err")
    fi

    if [ ${#errors[@]} -gt 0 ]; then
        if [ "$quiet" != "1" ]; then
            echo -e " ${RED}Ошибки логической проверки параметров обфускации:${NC}"
            for err in "${errors[@]}"; do
                echo -e " - ${YELLOW}$err${NC}"
            done
        fi
        return 1
    fi
    return 0
}

validate_params_with_kernel() {
    local quiet="${1:-0}"
    if ! command -v awg >/dev/null 2>&1; then
        [ "$quiet" != "1" ] && echo -e " ${RED}Ошибка: Утилита awg не найдена для ядерной проверки.${NC}"
        return 1
    fi

    if ! lsmod 2>/dev/null | grep -q "^amneziawg"; then
        modprobe amneziawg 2>/dev/null || {
            [ "$quiet" != "1" ] && echo -e " ${RED}Ошибка: Модуль ядра amneziawg не загружается.${NC}"
            return 1
        }
    fi

    local test_if="angumtst$$"
    local tmp_conf="$SESSION_TMP/${test_if}.conf"
    local err_out

    local test_priv test_hkey
    test_priv=$(awg genkey 2>/dev/null)
    test_hkey="${HEADER_KEY:-$(awg genkey 2>/dev/null)}"

    cat <<EOF > "$tmp_conf"
[Interface]
PrivateKey = $test_priv
Jc = $JC
Jmin = $JMIN
Jmax = $JMAX
S1 = $S1
S2 = $S2
S3 = $S3
S4 = $S4
H1 = $H1
H2 = $H2
H3 = $H3
H4 = $H4
HeaderProtectionKey = $test_hkey
ContentPaddingAddition = $CONTENT_PADDING
RekeyAfterTime = $REKEY_AFTER_TIME
RekeyTimeout = $REKEY_TIMEOUT
RejectAfterTime = $REJECT_AFTER_TIME
KeepaliveTimeout = $KEEPALIVE_TIMEOUT
MaxHandshakeAttempts = $MAX_HANDSHAKE_ATTEMPTS
RandomTrailers = ${RANDOM_TRAILERS:-on}
DisableCookies = ${DISABLE_COOKIES:-on}
EOF
    [ -n "${I1:-}" ] && echo "I1 = $I1" >> "$tmp_conf"
    [ -n "${I2:-}" ] && echo "I2 = $I2" >> "$tmp_conf"
    [ -n "${I3:-}" ] && echo "I3 = $I3" >> "$tmp_conf"
    [ -n "${I4:-}" ] && echo "I4 = $I4" >> "$tmp_conf"
    [ -n "${I5:-}" ] && echo "I5 = $I5" >> "$tmp_conf"
    chmod 600 "$tmp_conf"

    ip link del dev "$test_if" 2>/dev/null || true
    if ! ip link add dev "$test_if" type amneziawg 2>/dev/null; then
        rm -f "$tmp_conf"
        [ "$quiet" != "1" ] && echo -e " ${RED}Ошибка: Не удалось создать тестовый интерфейс ядра amneziawg.${NC}"
        return 1
    fi

    if ! err_out=$(awg setconf "$test_if" "$tmp_conf" 2>&1); then
        ip link del dev "$test_if" 2>/dev/null || true
        rm -f "$tmp_conf"
        [ "$quiet" != "1" ] && echo -e " ${RED}Ядро AWG 3.1 отклонило параметры обфускации: ${YELLOW}${err_out}${NC}"
        return 1
    fi

    ip link del dev "$test_if" 2>/dev/null || true
    rm -f "$tmp_conf"
    return 0
}

verify_obfuscation_full() {
    local quiet="${1:-0}"
    if ! validate_obfuscation_params "$quiet"; then
        return 1
    fi
    if command -v awg >/dev/null 2>&1 && modinfo amneziawg >/dev/null 2>&1; then
        if ! validate_params_with_kernel "$quiet"; then
            return 1
        fi
    fi
    return 0
}

generate_random_params() {
    local attempt=0
    while :; do
        attempt=$((attempt + 1))

        # Единый размер S1=S2=S3=S4 (12..28) для стабильной работы RandomTrailers
        # и соблюдения лимитов ядра (min 12 для HeaderProtectionKey, max 32 для S4)
        local s_common
        s_common=$(rand_range 12 28)
		[ "$s_common" -eq 16 ] && s_common=17
        S1="$s_common"
        S2="$s_common"
        S3="$s_common"
        S4="$s_common"

        # Значения H1-H4 по умолчанию (при HeaderProtectionKey)
        H1="1"
        H2="2"
        H3="3"
        H4="4"

        # Мусорные пакеты рукопожатия (Jc 5..7 для стабильного рекеинга)
        JC=$(rand_range 5 7)
        JMIN=$(rand_range 10 35)
        JMAX=$(( JMIN + $(rand_range 25 75) ))
        [ "$JMAX" -gt 1200 ] && JMAX=1200

        # Минимальный оверхед ContentPaddingAddition на пакетах данных
        local cp_min cp_max
        cp_min=$(rand_range 2 8)
        cp_max=$(( cp_min + $(rand_range 8 20) ))
        CONTENT_PADDING="${cp_min}-${cp_max}"

        # Фиксированный диапазон PersistentKeepalive для удержания UDP NAT
        PERSISTENT_KEEPALIVE="20-29"

        # Тайминги: RekeyAfterTime 90-112 с, RejectAfterTime 165-180 с (гарантированный запас >= 53 с на рекей)
        local rat_min rat_max rto_min rto_max rejat_min rejat_max kat_min kat_max mha_min mha_max

        rat_min=$(rand_range 90 100)
        rat_max=$(( rat_min + $(rand_range 6 12) ))
        if (( rat_max > 112 )); then rat_max=112; fi
        REKEY_AFTER_TIME="${rat_min}-${rat_max}"

        rto_min=$(rand_range 3 5)
        rto_max=$(( rto_min + $(rand_range 2 4) ))
        REKEY_TIMEOUT="${rto_min}-${rto_max}"

        rejat_min=$(rand_range 165 172)
        rejat_max=$(( rejat_min + $(rand_range 5 10) ))
        if (( rejat_max > 180 )); then rejat_max=180; fi
        REJECT_AFTER_TIME="${rejat_min}-${rejat_max}"

        kat_min=$(rand_range 5 10)
        kat_max=$(( kat_min + $(rand_range 5 10) ))
        KEEPALIVE_TIMEOUT="${kat_min}-${kat_max}"

        mha_min=$(rand_range 15 17)
        mha_max=$(( mha_min + $(rand_range 3 5) ))
        if (( mha_max > 22 )); then mha_max=22; fi
        MAX_HANDSHAKE_ATTEMPTS="${mha_min}-${mha_max}"

        RANDOM_TRAILERS="on"
        DISABLE_COOKIES="on"

        if verify_obfuscation_full "1" || [ "$attempt" -ge 5 ]; then
            break
        fi
    done
}

generate_mobile_dns_i1() {
    local label answers hex qtail ttl o1 o2 o3 o4 i
    label=$(rand_range 20 62)
    answers=$(rand_range 1 2)
    hex=$(printf '85800001%04x00000000%02x' "$answers" "$label")
    qtail='0463646e730669636c6f756403636f6d0000010001'

    case $(rand_range 1 4) in
        1) ttl='0000003c' ;;
        2) ttl='0000012c' ;;
        3) ttl='00000384' ;;
        *) ttl='00000e10' ;;
    esac

    for (( i = 0; i < answers; i++ )); do
        o1=$(rand_range 1 221)
        [[ "$o1" -eq 10 ]] && o1=222
        [[ "$o1" -eq 127 ]] && o1=223
        o2=$(rand_range 0 255)
        o3=$(rand_range 0 255)
        o4=$(rand_range 1 254)
        qtail="${qtail}$(printf 'c00c00010001%s0004%02x%02x%02x%02x' "$ttl" "$o1" "$o2" "$o3" "$o4")"
    done

    printf '<r 2><b 0x%s><rc %s><b 0x%s>' "$hex" "$label" "$qtail"
}

_awg_apply_cps_preset() {
    local preset="$1"
    case "$preset" in
        1)
            I1="<b 0x000100082112a442><r 12><b 0x80280004><r 4>"
            I2="<b 0x0001001c2112a442><r 12><b 0x00060009><rc 9><b 0x00000080280004><r 4>"
            I3="<b 0x8002><t><r 16>"
            I4=""; I5=""
            ;;
        2)
            I1="<b 0x16feff0000000000000000003a0100002e000000000000002efefd><t><r 28><b 0x000004c02bc02f0100>"
            I2="<b 0x16fefd00000000000000010020><r 32>"
            I3=""; I4=""; I5=""
            ;;
        3)
            I1="<b 0x23000020000000000000000000000000000000000000000000000000000000000000000000000000><t><r 4>"
            I2="<b 0xffffffff><t><r 12>"
            I3="<b 0xfeff0001><r 20>"
            I4=""; I5=""
            ;;
        4)
            I1=$(generate_mobile_dns_i1)
            I2=""; I3=""; I4=""; I5=""
            ;;
        5)
            # RakNet Unconnected Ping (0x01) + Timestamp + RakNet Magic + Client GUID / Open Connection Request 1 & 2
            I1="<b 0x01><t><r 4><b 0x00ffff00fefefefefdfdfdfd12345678><r 8>"
            I2="<b 0x0500ffff00fefefefefdfdfdfd123456780b><r 46>"
            I3="<b 0x0700ffff00fefefefefdfdfdfd12345678><r 14>"
            I4=""; I5=""
            ;;
        clear|0|7)
            I1=""; I2=""; I3=""; I4=""; I5=""
            ;;
        *)
            return 1
            ;;
    esac
    return 0
}

_awg_detect_cps_preset_name() {
    local i1="${I1:-}" i2="${I2:-}" i3="${I3:-}" i4="${I4:-}" i5="${I5:-}"
    if [ -z "${i1}${i2}${i3}${i4}${i5}" ]; then
        echo "Не используются"
        return 0
    fi
    if [ "$i1" = "<b 0x000100082112a442><r 12><b 0x80280004><r 4>" ] && \
       [ "$i2" = "<b 0x0001001c2112a442><r 12><b 0x00060009><rc 9><b 0x00000080280004><r 4>" ] && \
       [ "$i3" = "<b 0x8002><t><r 16>" ] && [ -z "${i4}${i5}" ]; then
        echo "STUN / WebRTC (VoIP)"
    elif [ "$i1" = "<b 0x16feff0000000000000000003a0100002e000000000000002efefd><t><r 28><b 0x000004c02bc02f0100>" ] && \
         [ "$i2" = "<b 0x16fefd00000000000000010020><r 32>" ] && [ -z "${i3}${i4}${i5}" ]; then
        echo "DTLS 1.2 (Client Hello)"
    elif [ "$i1" = "<b 0x23000020000000000000000000000000000000000000000000000000000000000000000000000000><t><r 4>" ] && \
         [ "$i2" = "<b 0xffffffff><t><r 12>" ] && \
         [ "$i3" = "<b 0xfeff0001><r 20>" ] && [ -z "${i4}${i5}" ]; then
        echo "NTPv4 + Gaming UDP"
    elif [[ "$i1" == "<r 2><b 0x85800001"*"0463646e730669636c6f756403636f6d"* ]] && [ -z "${i2}${i3}${i4}${i5}" ]; then
        echo "Mobile RU (iCloud DNS)"
    elif [ "$i1" = "<b 0x01><t><r 4><b 0x00ffff00fefefefefdfdfdfd12345678><r 8>" ] && \
         [ "$i2" = "<b 0x0500ffff00fefefefefdfdfdfd123456780b><r 46>" ] && \
         [ "$i3" = "<b 0x0700ffff00fefefefefdfdfdfd12345678><r 14>" ] && [ -z "${i4}${i5}" ]; then
        echo "Minecraft Bedrock (RakNet)"
    else
        echo "Пользовательский"
    fi
}

prompt_cps_presets() {
    echo -e "\n${CYAN}=========================================================${NC}"
    echo -e " Настройка Custom Signature Packets (I1-I5)"
    echo -e "${CYAN}=========================================================${NC}"
    if [ -n "$I1$I2$I3$I4$I5" ]; then
        echo -e " Текущие сигнатуры: ${GREEN}Заданы${NC}"
    else
        echo -e " Текущие сигнатуры: ${YELLOW}Не используются${NC}"
    fi
    echo -e " Выберите готовый пресет маскировки или режим настройки:"
    echo -e " ${YELLOW}1.${NC} STUN / WebRTC (VoIP)"
    echo -e "    маскировка под аудио/видеозвонки"
    echo -e " ${YELLOW}2.${NC} DTLS 1.2 (Client Hello)"
    echo -e "    маскировка под медиа-стриминг и WebRTC"
    echo -e " ${YELLOW}3.${NC} NTPv4 + Gaming UDP"
    echo -e "    маскировка под синхронизацию времени и игровой трафик"
    echo -e " ${YELLOW}4.${NC} Mobile RU (iCloud DNS)"
    echo -e "    динамический пресет под мобильных операторов РФ"
    echo -e " ${YELLOW}5.${NC} Minecraft Bedrock (RakNet)"
    echo -e "    маскировка под серверы Minecraft Bedrock (UDP 19132)"
    echo -e " ${YELLOW}6.${NC} Ввести свои сигнатуры I1-I5 вручную"
    echo -e " ${YELLOW}7.${NC} Очистить все сигнатуры (отключить I1-I5)"
    echo -e " ${YELLOW}0.${NC} Оставить текущие значения без изменений (Enter)"
    echo -e "${CYAN}=========================================================${NC}"

    local cps_choice
    read -r -p " Ваш выбор (0-7, Enter - 0): " cps_choice
    case "${cps_choice:-0}" in
        1)
            I1="<b 0x000100082112a442><r 12><b 0x80280004><r 4>"
            I2="<b 0x0001001c2112a442><r 12><b 0x00060009><rc 9><b 0x00000080280004><r 4>"
            I3="<b 0x8002><t><r 16>"
            I4=""; I5=""
            echo -e " ${GREEN}Применен пресет: STUN / WebRTC (без тега <c>)${NC}"
            ;;
        2)
            I1="<b 0x16feff0000000000000000003a0100002e000000000000002efefd><t><r 28><b 0x000004c02bc02f0100>"
            I2="<b 0x16fefd00000000000000010020><r 32>"
            I3=""; I4=""; I5=""
            echo -e " ${GREEN}Применен пресет: DTLS 1.2 (Client Hello)${NC}"
            ;;
        3)
            I1="<b 0x23000020000000000000000000000000000000000000000000000000000000000000000000000000><t><r 4>"
            I2="<b 0xffffffff><t><r 12>"
            I3="<b 0xfeff0001><r 20>"
            I4=""; I5=""
            echo -e " ${GREEN}Применен пресет: NTPv4 + Gaming UDP (без тега <c>)${NC}"
            ;;
        4)
            I1=$(generate_mobile_dns_i1)
            I2=""; I3=""; I4=""; I5=""
            echo -e " ${GREEN}Применен динамический пресет: Mobile RU (iCloud DNS Response)${NC}"
            ;;
        5)
            # RakNet Unconnected Ping (0x01) + Timestamp + RakNet Magic + Client GUID / Open Connection Request 1 & 2
            I1="<b 0x01><t><r 4><b 0x00ffff00fefefefefdfdfdfd12345678><r 8>"
            I2="<b 0x0500ffff00fefefefefdfdfdfd123456780b><r 46>"
            I3="<b 0x0700ffff00fefefefefdfdfdfd12345678><r 14>"
            I4=""; I5=""
            echo -e " ${GREEN}Применен пресет: Minecraft Bedrock (RakNet UDP)${NC}"
            ;;
        6)
            echo -e " Нажмите Enter для сохранения значения или введите '-' (дефис) для очистки."
            for i_idx in 1 2 3 4 5; do
                local var_name="I$i_idx"
                local def_val="${!var_name-}"
                local new_val
                read -r -p "I$i_idx (текущее: '$def_val'): " new_val
                new_val=$(echo "$new_val" | tr -d '"'\''`$\r\n\t' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
                if [[ "$new_val" == "-" || "$new_val" == "none" ]]; then
                    printf -v "$var_name" '%s' ""
                elif [[ -n "$new_val" ]]; then
                    printf -v "$var_name" '%s' "$new_val"
                else
                    printf -v "$var_name" '%s' "$def_val"
                fi
            done
            ;;
        7)
            I1=""; I2=""; I3=""; I4=""; I5=""
            echo -e " ${YELLOW}Сигнатуры I1-I5 очищены.${NC}"
            ;;
        *)
            echo -e " ${CYAN}Сигнатуры I1-I5 оставлены без изменений.${NC}"
            ;;
    esac
}

prompt_obfuscation_params() {
    while :; do
        clear
        echo -e "${CYAN}=========================================================${NC}"
        echo -e " Настройка параметров обфускации AmneziaWG 3.1"
        echo -e "${CYAN}=========================================================${NC}"
        echo -e " ${YELLOW}Нажмите Enter для установки значений или введите свои.${NC}"

    while :; do
            get_number "S1 (12-1200)" "${S1:-145}" S1
            get_number "S2 (12-1200)" "${S2:-123}" S2
            get_number "S3 (12-1200)" "${S3:-20}" S3
            get_number "S4 (12-1200)" "${S4:-12}" S4
            if (( 10#$S1 < 12 || 10#$S2 < 12 || 10#$S3 < 12 || 10#$S4 < 12 )); then
                echo -e " ${RED}Ошибка: S1-S4 должны быть не меньше 12${NC}"
            elif (( 10#$S1 + 56 == 10#$S2 )); then
                echo -e " ${RED}Ошибка: S1 + 56 не должно равняться S2 ($S1 + 56 = $S2)!${NC}"
            elif (( 10#$S2 + 28 == 10#$S3 )); then
                echo -e " ${RED}Ошибка: S2 + 28 не должно равняться S3 ($S2 + 28 = $S3)!${NC}"
            elif ! _awg_size_collisions "$S1" "$S2" "$S3" "$S4" >/dev/null; then
                echo -e " ${RED}Ошибка: При S4=$S4 длина пакетов данных конфликтует с пакетами рукопожатия! Выберите другой S4.${NC}"
            else
                break
            fi
        done

        while :; do
            get_number_or_range "H1" "${H1:-1}" H1
            get_number_or_range "H2" "${H2:-2}" H2
            get_number_or_range "H3" "${H3:-3}" H3
            get_number_or_range "H4" "${H4:-4}" H4
            if check_h_overlap "$H1" "$H2" "$H3" "$H4"; then
                break
            else
                echo -e " ${RED}Ошибка: Значения или диапазоны H1-H4 не должны пересекаться${NC}"
				echo -e " ${RED}или выходить за 32-битный предел! Повторите ввод.${NC}"
            fi
        done

        get_number " Jc (рекомендуется 3-9, макс. 122)" "${JC:-4}" JC
        if [ "$JC" -gt 122 ]; then
            echo -e " ${YELLOW}Внимание:${NC} Jc ($JC) превышает безопасный порог 122 (баг amneziawg-go#111)."
            echo -e "          Jc скорректирован до 122."
            JC=122
        fi
        get_number " Jmin (макс. 1150)" "${JMIN:-10}" JMIN
        if [ "$JMIN" -gt 1150 ]; then
            echo -e " ${YELLOW}Внимание:${NC} Jmin ($JMIN) слишком велик для MTU 1280."
			echo -e "          Jmin Скорректирован до 1150."
            JMIN=1150
        fi

        get_number "Jmax (макс. 1200)" "${JMAX:-50}" JMAX
        if [ "$JMAX" -gt 1200 ]; then
            echo -e " ${YELLOW}Внимание:${NC} Jmax ($JMAX) превышает безопасный порог для MTU 1280"
			echo -e "          это риск фрагментации пакетов. Скорректирован до 1200."
            JMAX=1200
        fi

        if [ "$JMIN" -gt "$JMAX" ]; then
            echo -e " ${YELLOW}Внимание:${NC} Jmin ($JMIN) больше Jmax ($JMAX). Jmax скорректирован до $JMIN."
            JMAX="$JMIN"
        fi

        get_number_or_range "ContentPaddingAddition" "${CONTENT_PADDING:-10-100}" CONTENT_PADDING
        get_number_or_range "PersistentKeepalive (для клиентов)" "${PERSISTENT_KEEPALIVE:-20-30}" PERSISTENT_KEEPALIVE

        echo -e "\n ${YELLOW}Параметры AmneziaWG 3.1:${NC}"
        local def_rt="${RANDOM_TRAILERS:-on}"
        local new_rt
        read -r -p " RandomTrailers (дописывать случайный хвост к пакетам, on/off) [текущее: $def_rt]: " new_rt
        if [[ "$new_rt" =~ ^(on|off)$ ]]; then
            RANDOM_TRAILERS="$new_rt"
        else
            RANDOM_TRAILERS="$def_rt"
        fi

        local def_dc="${DISABLE_COOKIES:-on}"
        local new_dc
        read -r -p " DisableCookies (отключить cookie-ответы сервера, on/off) [текущее: $def_dc]: " new_dc
        if [[ "$new_dc" =~ ^(on|off)$ ]]; then
            DISABLE_COOKIES="$new_dc"
        else
            DISABLE_COOKIES="$def_dc"
        fi

        echo -e "\n ${YELLOW}Настройка таймингов (Timings):${NC}"
        while :; do
            get_number_or_range "RekeyAfterTime" "${REKEY_AFTER_TIME:-100-120}" REKEY_AFTER_TIME
            get_number_or_range "RekeyTimeout" "${REKEY_TIMEOUT:-3-7}" REKEY_TIMEOUT
            get_number_or_range "RejectAfterTime" "${REJECT_AFTER_TIME:-150-180}" REJECT_AFTER_TIME
            local rat_b rejat_b rat_mx rejat_mn
            rat_b=$(get_range_bounds "$REKEY_AFTER_TIME")
            rejat_b=$(get_range_bounds "$REJECT_AFTER_TIME")
            rat_mx=$(echo "$rat_b" | awk '{print $2}')
            rejat_mn=$(echo "$rejat_b" | awk '{print $1}')
            if (( 10#$rejat_mn > 10#$rat_mx )); then
                break
            else
                echo -e " ${RED}Ошибка: RejectAfterTime ($REJECT_AFTER_TIME) должен быть строго больше RekeyAfterTime ($REKEY_AFTER_TIME)!${NC}"
            fi
        done
        get_number_or_range "KeepaliveTimeout" "${KEEPALIVE_TIMEOUT:-5-15}" KEEPALIVE_TIMEOUT
        get_number_or_range "MaxHandshakeAttempts" "${MAX_HANDSHAKE_ATTEMPTS:-15-20}" MAX_HANDSHAKE_ATTEMPTS

        prompt_cps_presets

        echo -e "\n Проверка параметров обфускации (логика + тестовый интерфейс ядра AWG 3.1)..."
        if verify_obfuscation_full "0"; then
            echo -e " ${GREEN}Все параметры успешно прошли проверку ядром AWG 3.1!${NC}"
            sleep 1
            break
        else
            echo -e " ${RED}Параметры не прошли валидацию.${NC}"
			echo -e " Пожалуйста, скорректируйте значения."
            read -r -p " Нажмите Enter для повторной настройки..."
        fi
    done
}

check_awg31_support() {
    local awg_bin
    awg_bin=$(command -v awg 2>/dev/null || true)
    if [ -z "$awg_bin" ] || ! command -v awg-quick >/dev/null 2>&1; then
        return 1
    fi

    # 1. Жесткая проверка утилит awg на поддержку спецификации AWG 3.1
    if ! grep -qa "HeaderProtectionKey" "$awg_bin" 2>/dev/null || \
       ! grep -qa "DisableCookies" "$awg_bin" 2>/dev/null || \
       ! grep -qa "RandomTrailers" "$awg_bin" 2>/dev/null; then
        return 1
    fi

    # 2. Жесткая проверка наличия модуля ядра под ТЕКУЩЕЕ ядро
    local cur_k mod_file
    cur_k=$(uname -r)
    mod_file=$(modinfo -k "$cur_k" -F filename amneziawg 2>/dev/null || true)
    if [ -z "$mod_file" ] || [ ! -f "$mod_file" ]; then
        return 1
    fi

    # 3. Проверка исходников DKMS или бинарника модуля на поддержку AWG 3.1
    if compgen -G "/usr/src/amneziawg-*" >/dev/null 2>&1; then
        if ! grep -rq "disable_cookies" /usr/src/amneziawg-* 2>/dev/null; then
            return 1
        fi
    fi

    return 0
}

_verify_amnezia_ppa_key_fpr() {
    local key_file="$1"
    local expected_fpr="${2:-$AMNEZIA_PPA_FPR}"
    [ -s "$key_file" ] || return 1

    local tmp_gnupg parse_out pub_cnt primary_fpr
    tmp_gnupg=$(mktemp -d "${SESSION_TMP:-/tmp}/gnupg.XXXXXX") || return 1
    chmod 700 "$tmp_gnupg"

    parse_out=$(GNUPGHOME="$tmp_gnupg" gpg --batch --show-keys --with-colons "$key_file" 2>/dev/null | awk -F: '
        $1 == "pub" { pub_cnt++; wait_fpr = 1; next }
        $1 == "sub" { wait_fpr = 0; next }
        $1 == "fpr" && wait_fpr { primary_fpr = toupper($10); wait_fpr = 0 }
        END { print (pub_cnt + 0) "|" primary_fpr }
    ')
    rm -rf "$tmp_gnupg"

    IFS='|' read -r pub_cnt primary_fpr <<< "$parse_out"
    # Принимаем блок только если в нём ровно один первичный ключ (pub) с точным 40-символьным отпечатком
    if [ "${pub_cnt:-0}" -ne 1 ] || [ "$primary_fpr" != "${expected_fpr^^}" ]; then
        return 1
    fi
    return 0
}

_install_amnezia_ppa_key() {
    local codename tmp_asc tmp_gpg url dl_ok=0
    codename=$(. /etc/os-release && echo "${VERSION_CODENAME:-noble}")
    mkdir -p /etc/apt/keyrings && chmod 755 /etc/apt/keyrings

    tmp_asc=$(mktemp "${SESSION_TMP:-/tmp}/amnezia-ppa.asc.XXXXXX") || return 1
    tmp_gpg=$(mktemp "${SESSION_TMP:-/tmp}/amnezia-ppa.gpg.XXXXXX") || { rm -f "$tmp_asc"; return 1; }

    for url in \
        "https://keyserver.ubuntu.com/pks/lookup?op=get&options=mr&search=0x${AMNEZIA_PPA_FPR}" \
        "https://keyserver.ubuntu.com/pks/lookup?op=get&search=0x${AMNEZIA_PPA_FPR}" \
        "https://keys.openpgp.org/vks/v1/by-fingerprint/${AMNEZIA_PPA_FPR}"; do
        if curl -fsSL --connect-timeout 8 --max-time 20 "$url" -o "$tmp_asc" 2>>"$LOG_FILE" && [ -s "$tmp_asc" ]; then
            dl_ok=1
            break
        fi
    done

    if [ "$dl_ok" -ne 1 ]; then
        rm -f "$tmp_asc" "$tmp_gpg"
        return 1
    fi

    if ! _verify_amnezia_ppa_key_fpr "$tmp_asc" "$AMNEZIA_PPA_FPR"; then
        echo -e " ${RED}[SECURITY] Отпечаток GPG-ключа PPA Amnezia не совпал с ${AMNEZIA_PPA_FPR}! Ключ отклонён.${NC}"
        rm -f "$tmp_asc" "$tmp_gpg"
        return 1
    fi

    local tmp_gnupg_d
    tmp_gnupg_d=$(mktemp -d "${SESSION_TMP:-/tmp}/gnupg-d.XXXXXX") || { rm -f "$tmp_asc" "$tmp_gpg"; return 1; }
    chmod 700 "$tmp_gnupg_d"
    if ! GNUPGHOME="$tmp_gnupg_d" gpg --batch --dearmor --yes -o "$tmp_gpg" "$tmp_asc" 2>>"$LOG_FILE"; then
        rm -rf "$tmp_gnupg_d" "$tmp_asc" "$tmp_gpg"
        return 1
    fi
    rm -rf "$tmp_gnupg_d"

    if ! _verify_amnezia_ppa_key_fpr "$tmp_gpg" "$AMNEZIA_PPA_FPR"; then
        rm -f "$tmp_asc" "$tmp_gpg"
        return 1
    fi

    chmod 644 "$tmp_gpg"
    mv -f "$tmp_gpg" "$AMNEZIA_PPA_KEYRING"
    rm -f "$tmp_asc" /etc/apt/trusted.gpg.d/amnezia-ppa.gpg /etc/apt/trusted.gpg.d/amnezia-ubuntu-ppa.gpg 2>/dev/null || true

    write_atomic /etc/apt/sources.list.d/amnezia-ubuntu-ppa.list 644 <<EOF
deb [signed-by=${AMNEZIA_PPA_KEYRING}] https://ppa.launchpadcontent.net/amnezia/ppa/ubuntu ${codename} main
EOF
    return 0
}

install_awg_ppa() {
    echo -e " Установка AmneziaWG 3.1 через официальный репозиторий"
	echo -e " Amnezia (ppa:amnezia/ppa)..."

    apt_safe install -y software-properties-common gnupg2 ca-certificates curl dkms >> "$LOG_FILE" 2>&1 || return 1

    if ! dpkg -l 2>/dev/null | grep -qE "^ii[[:space:]]+amneziawg-dkms"; then
        if command -v dkms >/dev/null 2>&1; then
            for dkms_mod in /usr/src/amneziawg-*; do
                [ -d "$dkms_mod" ] || continue
                local m_ver="${dkms_mod##*/amneziawg-}"
                dkms remove -m amneziawg -v "$m_ver" --all >/dev/null 2>&1 || true
            done
        fi
        rm -rf /usr/src/amneziawg-* /var/lib/dkms/amneziawg 2>/dev/null || true
    fi

    if ! _install_amnezia_ppa_key; then
        echo -e " ${YELLOW}Не удалось получить ключ напрямую с keyserver, пробуем add-apt-repository...${NC}"
        if ! add-apt-repository -y ppa:amnezia/ppa >> "$LOG_FILE" 2>&1; then
            echo -e " ${RED}Ошибка подключения репозитория ppa:amnezia/ppa!${NC}"
            return 1
        fi
    fi

    apt_safe update -q >> "$LOG_FILE" 2>&1 || true
    if ! apt_safe install -y amneziawg amneziawg-dkms amneziawg-tools >> "$LOG_FILE" 2>&1; then
        apt_safe install -y amneziawg-dkms amneziawg-tools >> "$LOG_FILE" 2>&1 || return 1
    fi

    ensure_kernel_dkms_sync
    depmod -a >> "$LOG_FILE" 2>&1 || true

    # Проверяем, действительно ли из PPA встала версия 3.1
    if ! check_awg31_support; then
        echo -e " ${RED}Ошибка: Пакет из PPA не установлен или не поддерживает спецификацию AmneziaWG 3.1!${NC}"
        return 1
    fi

    local pkg_ver
    pkg_ver=$(dpkg-query -W -f='${Version}' amneziawg-tools 2>/dev/null || echo "ppa-3.1")

    systemctl daemon-reload >> "$LOG_FILE" 2>&1 || true
    echo -e " ${GREEN}AmneziaWG 3.1 установлен из официального репозитория${NC}"
	echo -e " ${GREEN}${pkg_ver}${NC}"
    return 0
}

install_deps() {
    local force="${1:-}"
    echo -e "${CYAN}=========================================================${NC}"
    echo -e " Установка/Обновление базовых зависимостей (Ubuntu)..."
    echo -e "${CYAN}=========================================================${NC}"

    apt_safe update -q >> "$LOG_FILE" 2>&1 || echo -e "${YELLOW}Предупреждение: apt-get update завершился с ошибками, продолжаем...${NC}"
    apt_safe install -y curl gpg ca-certificates qrencode nftables iproute2 iputils-ping kmod zstd python3 gawk tar git build-essential dkms libmnl-dev libelf-dev pkg-config dpkg-dev psmisc lsof ethtool >> "$LOG_FILE" 2>&1 || return 1

    if ! command -v ufw >/dev/null 2>&1; then
        apt_safe install -y ufw >> "$LOG_FILE" 2>&1 || return 1
    fi

    setup_traffic_accounting

    if ! check_awg31_support || [ "$force" == "force" ]; then
        echo -e " Проверка заголовков текущего ядра ($(uname -r))..."
        local kheaders="linux-headers-$(uname -r)"
        local hdr_cand=""

        if [ ! -d "/lib/modules/$(uname -r)/build" ]; then
            hdr_cand=$(apt-cache policy "$kheaders" 2>/dev/null | awk '/Candidate:/ {print $2}')
            if [ -n "$hdr_cand" ] && [ "$hdr_cand" != "(none)" ]; then
                apt_safe install -y "$kheaders" >> "$LOG_FILE" 2>&1 || true
            fi
        fi

        if [ ! -d "/lib/modules/$(uname -r)/build" ]; then
            echo -e " ${YELLOW}Заголовки для текущего ядра ($(uname -r)) отсутствуют в зеркалах. Установка актуального ядра Ubuntu...${NC}"
            apt_safe upgrade -y --with-new-pkgs linux-image-generic linux-headers-generic >> "$LOG_FILE" 2>&1 || \
            apt_safe install -y --with-new-pkgs linux-image-generic linux-headers-generic >> "$LOG_FILE" 2>&1 || {
                echo -e "${RED}Ошибка: Не удалось установить linux-image-generic и linux-headers-generic! Проверьте подключение к зеркалам APT.${NC}"
                return 1
            }

            if [ ! -d "/lib/modules/$(uname -r)/build" ]; then
                echo -e " ${RED}Для применения нового ядра и сборки модуля требуется перезагрузка сервера.${NC}"
                local REBOOT_CONF
                read -r -p " Перезагрузить систему сейчас? (y/n): " REBOOT_CONF
                if [[ "$REBOOT_CONF" =~ ^[yY]$ ]]; then
                    reboot
                    exit 0
                else
                    echo -e " ${YELLOW}Установка прервана. Перезагрузите сервер вручную и запустите скрипт заново.${NC}"
                    exit 1
                fi
            fi
        fi

        install_awg_ppa || return 1
    fi

    depmod -a >> "$LOG_FILE" 2>&1 || true
    if lsmod 2>/dev/null | grep -q "^amneziawg" && ! ip link show wg0 >/dev/null 2>&1; then
        modprobe -r amneziawg 2>/dev/null || true
    fi
    modprobe amneziawg || { echo -e " ${RED}КРИТИЧЕСКАЯ ОШИБКА: Не удалось загрузить модуль ядра amneziawg! Проверьте логи.${NC}"; return 1; }
    echo "amneziawg" > /etc/modules-load.d/amneziawg.conf
}

get_iface_params_fingerprint() {
    local conf_file="$1"
    awk '
        /^\[Interface\]/ { in_if=1; next }
        /^\[/ { in_if=0 }
        in_if && /^[[:space:]]*(Jc|Jmin|Jmax|S[1-4]|H[1-4]|I[1-5]|HeaderProtectionKey|ContentPaddingAddition|RekeyAfterTime|RekeyTimeout|RejectAfterTime|KeepaliveTimeout|MaxHandshakeAttempts|RandomTrailers|DisableCookies)[[:space:]]*=/ {
            sub(/=.*/, "", $0)
            gsub(/[[:space:]]/, "", $0)
            print tolower($0)
        }
    ' "$conf_file" 2>/dev/null | sort -u | tr '\n' ' '
}

sync_wg_config() {
    if ! systemctl is-active --quiet awg-quick@wg0; then
        return 0
    fi

    mkdir -p "$WORKDIR"
    local live_conf tmp_conf
    live_conf=$(mktemp "$WORKDIR/wg_live.$$.XXXXXX") || return 1
    chmod 600 "$live_conf"

    if awg showconf wg0 > "$live_conf" 2>/dev/null; then
        local live_fp file_fp removed_param=0 p
        live_fp=" $(get_iface_params_fingerprint "$live_conf") "
        file_fp=" $(get_iface_params_fingerprint "$WG_CONF") "

        # 1. Проверяем, не был ли удален какой-либо параметр обфускации (например, очищены I1-I5)
        for p in $live_fp; do
            if [[ "$file_fp" != *" $p "* ]]; then
                removed_param=1
                break
            fi
        done

        # 2. Проверяем, не изменился ли HeaderProtectionKey
        local live_hpk file_hpk
        live_hpk=$(grep -m1 -i "^[[:space:]]*HeaderProtectionKey" "$live_conf" | cut -d'=' -f2- | tr -d ' \t\r\n')
        file_hpk=$(grep -m1 -i "^[[:space:]]*HeaderProtectionKey" "$WG_CONF" | cut -d'=' -f2- | tr -d ' \t\r\n')

        if [ "$removed_param" -eq 1 ] || [ "$live_hpk" != "$file_hpk" ]; then
            rm -f "$live_conf"
            echo -e " ${YELLOW}Обнаружено снятие параметров обфускации или смена HeaderProtectionKey.${NC}"
            echo -e " ${CYAN}Выполняется пересоздание интерфейса (restart вместо syncconf)...${NC}"
            systemctl restart awg-quick@wg0
            return $?
        fi
    fi
    rm -f "$live_conf"

    tmp_conf=$(mktemp "$WORKDIR/wg_sync.$$.XXXXXX") || return 1
    chmod 600 "$tmp_conf"

    if ! awg-quick strip "$WG_CONF" > "$tmp_conf"; then
        echo -e " ${RED}Ошибка парсинга конфига!${NC}"
        rm -f "$tmp_conf"
        return 1
    fi

    if ! awg syncconf wg0 "$tmp_conf"; then
        echo -e " ${YELLOW}syncconf не сработал, перезапускаем службу awg-quick@wg0...${NC}"
        rm -f "$tmp_conf"
        systemctl restart awg-quick@wg0
        return $?
    fi
    rm -f "$tmp_conf"
}

get_awg_clients_counts() {
    local total=0 paused=0 online=0
    if [ -f "$WG_CONF" ]; then
        local c_comments c_peers c_files
        c_comments=$(grep -cE '^[[:space:]]*#[[:space:]]*Client:' "$WG_CONF" 2>/dev/null || true)
        c_peers=$(grep -cE '^[[:space:]]*(#PAUSED#[[:space:]]*)?\[Peer\]' "$WG_CONF" 2>/dev/null || true)
        c_comments=${c_comments:-0}
        c_peers=${c_peers:-0}
        c_files=0
        if [ -d "$CLIENTS_DIR" ]; then
            shopt -s nullglob
            local f_arr=("$CLIENTS_DIR"/*.conf)
            shopt -u nullglob
            c_files=${#f_arr[@]}
        fi
        total="$c_comments"
        (( c_peers > total )) && total="$c_peers"
        (( c_files > total )) && total="$c_files"
        paused=$(grep -cE '^[[:space:]]*#[[:space:]]*Client:.*\[PAUSED\]' "$WG_CONF" 2>/dev/null || true)
        paused=${paused:-0}
        if systemctl is-active --quiet awg-quick@wg0 2>/dev/null && command -v awg >/dev/null 2>&1; then
            local now_ts
            now_ts=$(date +%s)
            online=$(awg show wg0 latest-handshakes 2>/dev/null | awk -v now="$now_ts" '{if ($2 > 0 && (now - $2) <= 180) c++} END {print c+0}')
        fi
    fi
    echo "${total}|${online}|${paused}"
}

write_server_interface_section() {
    local out_file="$1"
    local priv_key="$2"
    local port="$3"
    local h_key="$4"
    local gro_flags="rx-udp-gro-forwarding off"
    [ "${AWG_UDP_GRO:-off}" = "on" ] && gro_flags="rx-udp-gro-forwarding on rx-gro-list off"

    cat <<EOF > "$out_file"
[Interface]
PrivateKey = $priv_key
Address = $VPN_SUBNET.0.1/16
ListenPort = $port
MTU = 1280
Jc = $JC
Jmin = $JMIN
Jmax = $JMAX
S1 = $S1
S2 = $S2
S3 = $S3
S4 = $S4
H1 = $H1
H2 = $H2
H3 = $H3
H4 = $H4
HeaderProtectionKey = $h_key
ContentPaddingAddition = $CONTENT_PADDING
RekeyAfterTime = $REKEY_AFTER_TIME
RekeyTimeout = $REKEY_TIMEOUT
RejectAfterTime = $REJECT_AFTER_TIME
KeepaliveTimeout = $KEEPALIVE_TIMEOUT
MaxHandshakeAttempts = $MAX_HANDSHAKE_ATTEMPTS
RandomTrailers = $RANDOM_TRAILERS
DisableCookies = $DISABLE_COOKIES
EOF
    [ -n "$I1" ] && echo "I1 = $I1" >> "$out_file"
    [ -n "$I2" ] && echo "I2 = $I2" >> "$out_file"
    [ -n "$I3" ] && echo "I3 = $I3" >> "$out_file"
    [ -n "$I4" ] && echo "I4 = $I4" >> "$out_file"
    [ -n "$I5" ] && echo "I5 = $I5" >> "$out_file"

    cat <<EOF >> "$out_file"
PostUp = sysctl -w net.ipv4.conf.%i.rp_filter=2 >/dev/null 2>&1 || true
PostUp = bash -c 'w=\$(ip -4 route show default | grep -oP "dev \\K\\S+" | head -n1); [ -n "\$w" ] && command -v ethtool >/dev/null 2>&1 && ethtool -K "\$w" ${gro_flags} >/dev/null 2>&1 || true'
PostUp = bash -c "ip link show dev sb0 >/dev/null 2>&1 && ip route replace $VPN_SUBNET.0.0/16 dev %i table 111 2>/dev/null || true"
PostUp = nft "delete table ip angum-wg-%i" 2>/dev/null || true
PostUp = nft "add table ip angum-wg-%i"
PostUp = nft "add chain ip angum-wg-%i forward { type filter hook forward priority 0; policy accept; }"
PostUp = nft "add rule ip angum-wg-%i forward tcp flags syn / syn,rst tcp option maxseg size set rt mtu"
PostUp = nft "add rule ip angum-wg-%i forward iifname %i oifname %i drop"
PostUp = nft "add rule ip angum-wg-%i forward iifname %i oifname \"sb0\" accept"
PostUp = nft "add rule ip angum-wg-%i forward iifname \"sb0\" oifname %i accept"
PostUp = nft "add rule ip angum-wg-%i forward iifname %i drop"
PostUp = nft "delete table ip6 angum-wg-%i" 2>/dev/null || true
PostUp = nft "add table ip6 angum-wg-%i" 2>/dev/null || true
PostUp = nft "add chain ip6 angum-wg-%i input { type filter hook input priority 0; policy accept; }" 2>/dev/null || true
PostUp = nft "add rule ip6 angum-wg-%i input iifname %i drop" 2>/dev/null || true
PostUp = nft "add chain ip6 angum-wg-%i forward { type filter hook forward priority 0; policy accept; }" 2>/dev/null || true
PostUp = nft "add rule ip6 angum-wg-%i forward iifname %i drop" 2>/dev/null || true
PostUp = nft "add rule ip6 angum-wg-%i forward oifname %i drop" 2>/dev/null || true
PostDown = nft "delete table ip angum-wg-%i" 2>/dev/null || true
PreDown = [ -x /opt/angum/traffic_flush.sh ] && /opt/angum/traffic_flush.sh 2>/dev/null || true
PostDown = nft "delete table ip6 angum-wg-%i" 2>/dev/null || true

EOF
}

configure_params() {
    if [ ! -f "$SETTINGS_CONF" ] || [ ! -f "$WG_CONF" ]; then
        echo -e "${RED}Сервер не установлен!${NC}"
        sleep 2
        return
    fi
	
	load_settings
    local cps_name cps_status
    cps_name=$(_awg_detect_cps_preset_name)
    if [ "$cps_name" = "Не используются" ]; then
        cps_status="${YELLOW}${cps_name}${NC}"
    else
        cps_status="${GREEN}${cps_name}${NC}"
    fi
	
    clear
    echo -e "${CYAN}=========================================================${NC}"
    echo -e " Настройка параметров обфускации и таймингов AWG 3.1"
    echo -e "${CYAN}=========================================================${NC}"
    echo -e " Текущие S1-S4:   ${YELLOW}S1=$S1, S2=$S2, S3=$S3, S4=$S4${NC}"
    echo -e " Текущие H1-H4:   ${YELLOW}H1=$H1, H2=$H2, H3=$H3, H4=$H4${NC}"
    echo -e " Текущие Junk:    ${YELLOW}Jc=$JC, Jmin=$JMIN, Jmax=$JMAX, Padding=$CONTENT_PADDING${NC}"
    echo -e " Сигнатуры CPS:   ${YELLOW}${cps_status}${NC}"
    echo -e "${CYAN}=========================================================${NC}"
    echo " 1. Сгенерировать новые случайные параметры автоматически"
    echo " 2. Изменить текущие параметры вручную (пошагово)"
    echo " 3. Сгенерировать случайные параметры и изменить вручную"
    echo " 4. Изменить только пресет сигнатур (I1-I5)"
    echo " 0. Назад в главное меню (или нажмите Enter)"
    echo -e "${CYAN}=========================================================${NC}"

    local mode_choice
    read -r -p " Выберите действие (0-4, Enter - выход в меню): " mode_choice

    if [[ -z "$mode_choice" || "$mode_choice" == "0" ]]; then
        return
    fi

    case "$mode_choice" in
        1)
            generate_random_params
            echo -e " ${CYAN}Проверка сгенерированных параметров через ядро AWG 3.1...${NC}"
            if ! verify_obfuscation_full "0"; then
                echo -e " ${RED}Ошибка проверки параметров! Изменения отменены.${NC}"
                read -r -p " Нажмите Enter..."
                return 1
            fi
            echo -e " ${GREEN}Новые случайные параметры успешно${NC}"
			echo -e " ${GREEN}сгенерированы и проверены ядром AWG 3.1!${NC}"
            ;;
        2)
            prompt_obfuscation_params
            ;;
        3)
            generate_random_params
            prompt_obfuscation_params
            ;;
        4)
            prompt_cps_presets
            echo -e " ${CYAN}Проверка сигнатур через ядро AWG 3.1...${NC}"
            if ! verify_obfuscation_full "0"; then
                echo -e " ${RED}Ошибка проверки сигнатур! Изменения отменены.${NC}"
                read -r -p " Нажмите Enter..."
                return 1
            fi
            ;;
        *)
            echo -e " ${RED}Неверный выбор!${NC}"
            sleep 1
            return
            ;;
    esac

    save_settings

    local server_priv_key current_header_key listen_port
    server_priv_key=$(grep -m1 "^[[:space:]]*PrivateKey" "$WG_CONF" | cut -d '=' -f 2- | tr -d ' \t\r\n')
    current_header_key=$(grep -m1 "^[[:space:]]*HeaderProtectionKey" "$WG_CONF" | cut -d '=' -f 2- | tr -d ' \t\r\n')
    listen_port=$(grep -m1 "^[[:space:]]*ListenPort" "$WG_CONF" | cut -d '=' -f 2- | tr -d ' \t\r\n')

    local peers_block
    peers_block=$(awk '/^# Client:|^\[Peer\]|^#PAUSED# \[Peer\]/{flag=1} flag{print}' "$WG_CONF")

    local tmp_conf
    tmp_conf=$(mktemp "${WG_CONF}.tmp.$$.XXXXXX") || return 1

    write_server_interface_section "$tmp_conf" "$server_priv_key" "${listen_port:-$SERVER_PORT}" "${current_header_key:-$HEADER_KEY}"

    if [ -n "$peers_block" ]; then
        printf '%s\n' "$peers_block" >> "$tmp_conf"
    fi

    chmod 600 "$tmp_conf"
    mv -f "$tmp_conf" "$WG_CONF"

    echo -e " ${GREEN}Параметры сервера обновлены.${NC}"
    echo -e " ${YELLOW}ВАЖНО: Для работы туннеля клиенты должны${NC}"
    echo -e " ${YELLOW}       использовать эти же параметры.${NC}"
    echo " 1. Автоматически обновить параметры во всех"
	echo "    существующих конфигурациях клиентов (Рекомендуется)"
    echo " 2. Удалить всех клиентов"
    echo " 3. Оставить конфигурации клиентов без изменений"
    local sync_choice
    read -r -p " Выберите действие (1-3, Enter - 1): " sync_choice
    case "${sync_choice:-1}" in
        1)
            update_all_clients_obfuscation
            ;;
        2)
            delete_all_clients "silent"
            echo -e " ${GREEN}Все клиенты удалены.${NC}"
            ;;
        *)
            echo -e " ${YELLOW}Клиентские файлы оставлены без изменений.${NC}"
            ;;
    esac

    echo -e " ${CYAN}Перезапуск службы awg-quick@wg0...${NC}"
    if ! systemctl restart awg-quick@wg0; then
        echo -e "${RED}Ошибка при перезапуске службы!${NC}"
        read -r -p " Нажмите Enter, чтобы продолжить..."
        return 1
    fi
    echo -e " ${GREEN}Служба успешно перезапущена!${NC}"
    read -r -p " Нажмите Enter, чтобы продолжить..."
}

update_all_clients_obfuscation() {
    shopt -s nullglob
    local client_files=("$CLIENTS_DIR"/*.conf)
    shopt -u nullglob

    if [ ${#client_files[@]} -eq 0 ]; then
        return 0
    fi

    load_settings 2>/dev/null || true
    ensure_vpn_gen
    echo -e " ${CYAN}Обновление конфигурации во всех клиентских файлах...${NC}"

    python3 - "$WG_CONF" "$CLIENTS_DIR" "$SETTINGS_CONF" "$WORKDIR" << 'PY_EOF'
import sys, os, re, glob, subprocess, tempfile

wg_conf, clients_dir, settings_conf, workdir = sys.argv[1:5]
sys.path.insert(0, workdir)
from vpn_gen import load_settings_dict, render_client_conf

def clean_key(val):
    if not val:
        return ""
    m = re.match(r"^([A-Za-z0-9+/]{43})=?", str(val).strip())
    return (m.group(1) + "=") if m else ""

def clean_ip(val):
    if not val:
        return ""
    m = re.search(r"(\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3})", str(val))
    return m.group(1) if m else ""

def pubkey_from_priv(priv):
    if not priv:
        return ""
    try:
        return subprocess.check_output(["awg", "pubkey"], input=priv, text=True, stderr=subprocess.DEVNULL).strip()
    except Exception:
        return ""

cfg = load_settings_dict(settings_conf)

srv_priv = ""
peers_by_name = {}
if os.path.exists(wg_conf):
    cur_client = None
    with open(wg_conf, "r", encoding="utf-8", errors="ignore") as f:
        for raw_line in f:
            s = raw_line.strip()
            if s.startswith("# Client:"):
                cname = s.split(":", 1)[1].strip()
                if cname.endswith("[PAUSED]"):
                    cname = cname[:-8].strip()
                cur_client = cname
                peers_by_name.setdefault(cur_client, {})
                continue
            if s.startswith("#PAUSED#"):
                s = s[8:].strip()
            if "=" in s and not s.startswith("#"):
                k, v = [x.strip() for x in s.split("=", 1)]
                kl = k.lower()
                if cur_client is None and kl == "privatekey" and not srv_priv:
                    srv_priv = clean_key(v)
                elif cur_client:
                    if kl == "publickey":
                        peers_by_name[cur_client]["pub"] = clean_key(v)
                    elif kl == "presharedkey":
                        peers_by_name[cur_client]["psk"] = clean_key(v)
                    elif kl == "allowedips":
                        peers_by_name[cur_client]["ip"] = clean_ip(v)

srv_pub = pubkey_from_priv(srv_priv)

for c_path in sorted(glob.glob(os.path.join(clients_dir, "*.conf"))):
    c_name = os.path.splitext(os.path.basename(c_path))[0]
    c_addr = c_priv = c_pub = c_psk = ""
    c_allowed = "0.0.0.0/0"

    in_peer = False
    with open(c_path, "r", encoding="utf-8", errors="ignore") as f:
        for raw in f:
            s = raw.strip()
            if not s or s.startswith("#"):
                continue
            if s.lower() == "[peer]":
                in_peer = True
                continue
            elif s.startswith("["):
                in_peer = False
                continue
            if "=" not in s:
                continue
            k, v = [x.strip() for x in s.split("=", 1)]
            kl = k.lower()
            if not in_peer:
                if kl == "address":
                    c_addr = clean_ip(v)
                elif kl == "privatekey":
                    c_priv = clean_key(v)
            else:
                if kl == "publickey":
                    c_pub = clean_key(v)
                elif kl == "presharedkey":
                    c_psk = clean_key(v)
                elif kl == "allowedips":
                    c_allowed = "0.0.0.0/0" if "::" in v else (v.strip() or "0.0.0.0/0")

    peer_info = peers_by_name.get(c_name, {})
    if not c_addr and peer_info.get("ip"):
        c_addr = peer_info["ip"]
    if not c_psk and peer_info.get("psk"):
        c_psk = peer_info["psk"]

    conf_text = render_client_conf(cfg, c_addr, c_priv, srv_pub or c_pub, c_psk, c_allowed)
    fd, tmp_path = tempfile.mkstemp(dir=clients_dir, prefix=f".{c_name}.tmp.")
    with os.fdopen(fd, "w", encoding="utf-8") as wf:
        wf.write(conf_text)
    os.chmod(tmp_path, 0o600)
    os.replace(tmp_path, c_path)
PY_EOF

    rebuild_client_subscriptions >/dev/null 2>&1 || true
    echo -e " ${GREEN}Все клиентские файлы успешно синхронизированы!${NC}"
}

change_port() {
    load_settings
    local ACTUAL_OLD_PORT
    ACTUAL_OLD_PORT=$(grep -m1 "^[[:space:]]*ListenPort" "$WG_CONF" | cut -d '=' -f 2- | tr -d ' \t\r\n')
    ACTUAL_OLD_PORT="${ACTUAL_OLD_PORT:-$SERVER_PORT}"

    clear
    echo -e "${CYAN}=========================================================${NC}"
    echo -e " Изменение UDP-порта сервера"
    echo -e "${CYAN}=========================================================${NC}"
    echo -e " Текущий порт: ${YELLOW}$ACTUAL_OLD_PORT${NC}"

    local NEW_PORT
	echo -e " Введите новый порт (1024-65535), 'R' для случайного"
    read -r -p " свободного порта или Enter для отмены: " NEW_PORT

    if [[ -z "$NEW_PORT" ]]; then
        return
    elif [[ "$NEW_PORT" =~ ^[rR]$ ]]; then
        NEW_PORT=$(get_free_udp_port)
        echo -e "Выбран случайный свободный порт: ${YELLOW}$NEW_PORT${NC}"
    fi

    if ! [[ "$NEW_PORT" =~ ^[0-9]+$ ]] || [ "$NEW_PORT" -lt 1024 ] || [ "$NEW_PORT" -gt 65535 ]; then
        echo -e " ${RED}Ошибка: Неверный формат порта!${NC}"
        read -r -p " Нажмите Enter, чтобы продолжить..."
        return
    fi

    if [ "$NEW_PORT" -eq "$ACTUAL_OLD_PORT" ]; then
        echo -e " ${YELLOW}Этот порт ($NEW_PORT) уже установлен.${NC}"
        read -r -p " Нажмите Enter, чтобы продолжить..."
        return
    fi

    if ss -lun | grep -q -E ":$NEW_PORT(\s|$)"; then
        echo -e " ${RED}Ошибка: Порт $NEW_PORT уже занят другой службой!${NC}"
        read -r -p " Нажмите Enter, чтобы продолжить..."
        return
    fi

    if command -v ufw >/dev/null 2>&1; then
        echo -e " ${CYAN}Обновление правил UFW...${NC}"
        ufw --force delete allow "$ACTUAL_OLD_PORT/udp" >> "$LOG_FILE" 2>&1
        ufw allow "$NEW_PORT/udp" >> "$LOG_FILE" 2>&1
    fi

    SERVER_PORT="$NEW_PORT"
    save_settings

    sed "s|^[[:space:]]*ListenPort[[:space:]]*=.*|ListenPort = $NEW_PORT|" "$WG_CONF" | write_atomic "$WG_CONF" 600

    if [ -d "$CLIENTS_DIR" ]; then
        shopt -s nullglob
        local c_files=("$CLIENTS_DIR"/*.conf)
        shopt -u nullglob
        if [ ${#c_files[@]} -gt 0 ]; then
            sed -i -E "s|^([[:space:]]*Endpoint[[:space:]]*=[[:space:]]*.*):[0-9]+[[:space:]]*$|\1:$NEW_PORT|" "${c_files[@]}"
        fi
        echo -e " ${GREEN}Порт во всех клиентских файлах обновлен на $NEW_PORT!${NC}"
    fi
    rebuild_client_subscriptions >/dev/null 2>&1 || true

    if ! sync_wg_config; then
        systemctl restart awg-quick@wg0
    else
        echo -e " ${GREEN}Новый порт ($NEW_PORT) применен без разрыва сессий!${NC}"
    fi
    read -r -p " Нажмите Enter, чтобы продолжить..."
}

change_endpoint_host() {
    load_settings
    clear
    echo -e "${CYAN}=========================================================${NC}"
    echo -e " Изменение внешнего адреса сервера (IP / Домен)"
    echo -e "${CYAN}=========================================================${NC}"
    echo -e " Текущий адрес в конфигах: ${YELLOW}$SERVER_IP${NC}"
    echo ""
    get_network_info
    save_settings

    if [ -d "$CLIENTS_DIR" ]; then
        shopt -s nullglob
        local c_files=("$CLIENTS_DIR"/*.conf)
        shopt -u nullglob
        if [ ${#c_files[@]} -gt 0 ]; then
            sed -i -E "s|^([[:space:]]*Endpoint[[:space:]]*=[[:space:]]*).*:[0-9]+[[:space:]]*$|\1${SERVER_IP}:${SERVER_PORT}|" "${c_files[@]}"
        fi
        echo -e " Endpoint во всех клиентских файлах обновлен на:"
		echo -e "${GREEN} ${SERVER_IP}:${SERVER_PORT}!${NC}"
    fi
    rebuild_client_subscriptions >/dev/null 2>&1 || true
    read -r -p " Нажмите Enter, чтобы продолжить..."
}

_core_set_client_dns() {
    local raw_dns="$1"
    raw_dns=$(echo "$raw_dns" | tr -d '"'\''`$\r\n\t' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
    local valid_dns=1 ip_part _di
    local cleaned_dns=()
    IFS=',' read -ra _dns_arr <<< "$raw_dns"
    for ip_part in "${_dns_arr[@]}"; do
        ip_part=$(echo "$ip_part" | tr -d ' \t')
        [ -z "$ip_part" ] && continue
        if [[ "$ip_part" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] && \
           (( 10#${BASH_REMATCH[1]} <= 255 && 10#${BASH_REMATCH[2]} <= 255 && \
              10#${BASH_REMATCH[3]} <= 255 && 10#${BASH_REMATCH[4]} <= 255 )); then
            cleaned_dns+=("$ip_part")
        else
            valid_dns=0
            break
        fi
    done
    if [ "$valid_dns" -ne 1 ] || [ ${#cleaned_dns[@]} -eq 0 ]; then
        return 1
    fi
    load_settings 2>/dev/null || true
    CLIENT_DNS="${cleaned_dns[0]}"
    for (( _di=1; _di<${#cleaned_dns[@]}; _di++ )); do
        CLIENT_DNS+=", ${cleaned_dns[$_di]}"
    done
    save_settings
    [ -f "$SINGBOX_SVC" ] && reload_active_singbox >/dev/null 2>&1 || true
    if [ -d "$CLIENTS_DIR" ]; then
        shopt -s nullglob
        local c_files=("$CLIENTS_DIR"/*.conf)
        shopt -u nullglob
        if [ ${#c_files[@]} -gt 0 ]; then
            sed -i -E "s|^[[:space:]]*DNS[[:space:]]*=.*|DNS = $CLIENT_DNS|" "${c_files[@]}"
        fi
    fi
    rebuild_client_subscriptions >/dev/null 2>&1 || true
    return 0
}

change_dns_settings() {
    load_settings
    clear
    echo -e "${CYAN}=========================================================${NC}"
    echo -e " Настройка DNS-серверов для клиентов"
    echo -e "${CYAN}=========================================================${NC}"
    echo -e " Текущие DNS: ${YELLOW}$CLIENT_DNS${NC}\n"
    echo -e " ${YELLOW}1.${NC} Cloudflare (1.1.1.1, 1.0.0.1)"
	echo -e "    — по умолчанию"
    echo -e " ${YELLOW}2.${NC} AdGuard DNS (94.140.14.14, 94.140.15.15)"
	echo -e "    — блокировка рекламы и трекеров"
    echo -e " ${YELLOW}3.${NC} Quad9 Security (9.9.9.9, 149.112.112.112)"
	echo -e "    — защита от фишинга и вредоносов"
    echo -e " ${YELLOW}4.${NC} Cloudflare Malware Block (1.1.1.2, 1.0.0.2)"
	echo -e "    — фильтрация вредоносных доменов"
    echo -e " ${YELLOW}5.${NC} Ввести свои DNS-серверы вручную"
    echo -e " ${YELLOW}0.${NC} Отмена"
    echo -e "${CYAN}=========================================================${NC}"

    local dns_opt
    read -r -p " Выберите вариант (0-5): " dns_opt
    case "$dns_opt" in
        1) CLIENT_DNS="1.1.1.1, 1.0.0.1" ;;
        2) CLIENT_DNS="94.140.14.14, 94.140.15.15" ;;
        3) CLIENT_DNS="9.9.9.9, 149.112.112.112" ;;
        4) CLIENT_DNS="1.1.1.2, 1.0.0.2" ;;
        5)
            local custom_dns
            echo -e " Введите DNS через запятую,"
            read -r -p " например: 1.1.1.1, 1.0.0.1: " custom_dns
            custom_dns=$(echo "$custom_dns" | tr -d '"'\''`$\r\n\t' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
            local valid_dns=1 ip_part _di
            local cleaned_dns=()
            IFS=',' read -ra _dns_arr <<< "$custom_dns"
            for ip_part in "${_dns_arr[@]}"; do
                ip_part=$(echo "$ip_part" | tr -d ' \t')
                [ -z "$ip_part" ] && continue
                if [[ "$ip_part" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] && \
                   (( 10#${BASH_REMATCH[1]} <= 255 && 10#${BASH_REMATCH[2]} <= 255 && \
                      10#${BASH_REMATCH[3]} <= 255 && 10#${BASH_REMATCH[4]} <= 255 )); then
                    cleaned_dns+=("$ip_part")
                else
                    valid_dns=0
                    break
                fi
            done
            if [ "$valid_dns" -eq 1 ] && [ ${#cleaned_dns[@]} -gt 0 ]; then
                CLIENT_DNS="${cleaned_dns[0]}"
                for (( _di=1; _di<${#cleaned_dns[@]}; _di++ )); do
                    CLIENT_DNS+=", ${cleaned_dns[$_di]}"
                done
            else
                echo -e " ${RED}Некорректный формат IPv4 DNS! Изменения отменены.${NC}"
                sleep 2
                return
            fi
            ;;
        *) return ;;
    esac

    save_settings
	[ -f "$SINGBOX_SVC" ] && reload_active_singbox
    if [ -d "$CLIENTS_DIR" ]; then
        shopt -s nullglob
        local c_files=("$CLIENTS_DIR"/*.conf)
        shopt -u nullglob
        if [ ${#c_files[@]} -gt 0 ]; then
            sed -i -E "s|^[[:space:]]*DNS[[:space:]]*=.*|DNS = $CLIENT_DNS|" "${c_files[@]}"
        fi
        echo -e " ${GREEN}DNS во всех клиентских файлах обновлены на:${NC}"
		echo -e " ${GREEN}$CLIENT_DNS${NC}"
    fi
    rebuild_client_subscriptions >/dev/null 2>&1 || true
    read -r -p " Нажмите Enter, чтобы продолжить..."
}

install_server_awg() {
    if [ -f "$WG_CONF" ]; then
        echo -e " ${YELLOW}AmneziaWG уже установлен!${NC}"
        read -r -p " Нажмите Enter, чтобы продолжить..."
        return
    fi

    UFW_WAS_ACTIVE=false
    if command -v ufw >/dev/null 2>&1; then
        if ufw status | grep -qiwE "(active|активен)"; then
            UFW_WAS_ACTIVE=true
        fi
    fi

    echo "=== Установка AmneziaWG 3.1: $(date) ===" >> "$LOG_FILE"
    install_deps || return 1
    load_settings 2>/dev/null || true
    get_network_info
    VPN_SUBNET="10.$(rand_range 20 250)"
    CLIENT_COUNTER=0
    SERVER_PORT=$(get_free_udp_port)
    CLIENT_DNS="1.1.1.1, 1.0.0.1"
    SERVER_PRIV_KEY=$(awg genkey)
    HEADER_KEY=$(awg genkey)
    TORRENT_BLOCK="on"
    OPERA_COUNTRY="${OPERA_COUNTRY:-EU}"
    PSIPHON_COUNTRY="${PSIPHON_COUNTRY:-CZ}"
    SB_SITES_PRESETS="${SB_SITES_PRESETS:-google,youtube,ai,apple,spotify,telegram,geoblock}"
    generate_random_params
    echo -e " ${GREEN}Параметры обфускации сгенерированы автоматически!${NC}"
    prompt_cps_presets
    echo -e "\n Проверка параметров обфускации и сигнатур I1-I5..."
    if ! verify_obfuscation_full "0"; then
        echo -e " ${YELLOW}Сигнатуры I1-I5 не прошли проверку, выполняется сброс...${NC}"
        I1=""; I2=""; I3=""; I4=""; I5=""
        generate_random_params
    fi

    apply_sysctl_tuning
    _vps_apply_base_system_hardening
    save_settings

    mkdir -p "$CONF_DIR"
    local tmp_srv_conf
    tmp_srv_conf=$(mktemp "${WG_CONF}.tmp.$$.XXXXXX") || return 1
    write_server_interface_section "$tmp_srv_conf" "$SERVER_PRIV_KEY" "$SERVER_PORT" "$HEADER_KEY"
    chmod 600 "$tmp_srv_conf"
    mv -f "$tmp_srv_conf" "$WG_CONF"

    ensure_vpn_gen "force"
    check_file_permissions

    if command -v ufw >/dev/null 2>&1; then
        echo " Настройка правил фаервола UFW..."
        _ensure_ufw_ssh_ports_allowed
        ufw allow "$SERVER_PORT/udp" >> "$LOG_FILE" 2>&1
        if [ "$UFW_WAS_ACTIVE" = false ]; then
            ufw --force enable >> "$LOG_FILE" 2>&1
        fi
    fi

    echo " Запуск службы протокола AWG..."
    systemctl enable --now awg-quick@wg0 >> "$LOG_FILE" 2>&1
    setup_traffic_accounting

    prompt_default_tunnels_on_install

    invalidate_exit_ip_cache
    sync_existing_clients_across_protocols

    if systemctl is-active --quiet awg-quick@wg0; then
        echo -e " ${GREEN}Сервер AWG 3.1 и Sing-box успешно запущены!${NC}"
    else
        echo -e " ${RED}Ошибка запуска службы! Проверьте лог: $LOG_FILE${NC}"
    fi
    if [ "${CHAINED_INSTALL:-0}" != "1" ]; then
        read -r -p " Нажмите Enter, чтобы продолжить..."
    fi
}

_core_uninstall_awg() {
    [ -f "$WG_CONF" ] || return 1
    load_settings 2>/dev/null || true
    local cfg_port=""
    cfg_port=$(grep -m1 "^[[:space:]]*ListenPort" "$WG_CONF" | cut -d '=' -f 2- | tr -d ' \t\r\n')

    [ -x "$WORKDIR/traffic_flush.sh" ] && "$WORKDIR/traffic_flush.sh" >/dev/null 2>&1 || true
    systemctl disable --now awg-quick@wg0 >/dev/null 2>&1 || true
    awg-quick down wg0 >/dev/null 2>&1 || true
    ip link delete wg0 2>/dev/null || true

    nft delete table ip angum-wg-wg0 2>/dev/null || true
    nft delete table ip6 angum-wg-wg0 2>/dev/null || true

    if command -v ufw >/dev/null 2>&1; then
        [ -n "${SERVER_PORT:-}" ] && ufw --force delete allow "$SERVER_PORT/udp" >/dev/null 2>&1 || true
        [ -n "$cfg_port" ] && [ "$cfg_port" != "${SERVER_PORT:-}" ] && ufw --force delete allow "$cfg_port/udp" >/dev/null 2>&1 || true
        ufw delete allow in on wg0 to any port 10880 proto tcp >/dev/null 2>&1 || true
        ufw route delete allow in on wg0 out on sb0 >/dev/null 2>&1 || true
        ufw route delete allow in on sb0 out on wg0 >/dev/null 2>&1 || true
        ufw reload >/dev/null 2>&1 || true
    fi

    rm -f "$WG_CONF"
    rm -rf "$CLIENTS_DIR"

    _modify_client_traffic_db "clear_awg"
    [ -x "$WORKDIR/traffic_flush.sh" ] && "$WORKDIR/traffic_flush.sh" >/dev/null 2>&1 || true

    if ! ip link show extwg1 >/dev/null 2>&1 && [ ! -f "$CONF_DIR/extwg1.conf" ] && \
       ! ip link show extwg2 >/dev/null 2>&1 && [ ! -f "$CONF_DIR/extwg2.conf" ]; then
        modprobe -r amneziawg 2>/dev/null || true
    fi

    reload_active_singbox >/dev/null 2>&1 || true
    rebuild_client_subscriptions >/dev/null 2>&1 || true
    invalidate_exit_ip_cache
    return 0
}

uninstall_awg_server() {
    if [ ! -f "$WG_CONF" ]; then
        echo -e " ${RED}AmneziaWG 3.1 не установлен!${NC}"
        sleep 2
        return 1
    fi

    if [ ! -f "$NAIVE_CADDYFILE" ] && [ ! -f "$XRAY_CONF" ] && [ ! -f "$OPENFLUX_CONF" ]; then
        echo -e " ${YELLOW}Внимание: другие протоколы (NaiveProxy / OpenFlux) не установлены.${NC}"
        echo -e " ${YELLOW}Удаление AWG 3.1 приведет к полному удалению VPN-сервера.${NC}"
        uninstall
        return $?
    fi

    local rem_protos=()
    [ -f "$NAIVE_CADDYFILE" ] && rem_protos+=("NaiveProxy")
    [ -f "$XRAY_CONF" ]       && rem_protos+=("Xray XHTTP")
    [ -f "$OPENFLUX_CONF" ]   && rem_protos+=("OpenFlux")
    local rem_str="${rem_protos[0]}"
    [ ${#rem_protos[@]} -gt 1 ] && rem_str="${rem_protos[0]} и ${rem_protos[1]}"

    warn_if_ssh_over_vpn
    local confirm
    echo -e " Удалить сервер AmneziaWG 3.1?"
    read -r -p "  (работа ${rem_str} останется нетронутой) (y/N): " confirm
    [[ ! "$confirm" =~ ^[yY]$ ]] && return 0

    echo -e " ${YELLOW}Остановка протокола AWG и удаление сетевого интерфейса wg0...${NC}"
    _core_uninstall_awg
    echo -e " ${GREEN}Компонент AmneziaWG 3.1 успешно удален!${NC}"
    echo -e " ${GREEN}Сервер продолжает работу (${rem_str}).${NC}"
    sleep 2
    return 0
}

awg_server_menu() {
    if [ ! -f "$WG_CONF" ]; then
        echo -e " ${RED}AmneziaWG 3.1 не установлен!${NC}"
        sleep 2
        return
    fi

    while true; do
        load_settings
        local svc_st="${RED}ОСТАНОВЛЕН${NC}"
        systemctl is-active --quiet awg-quick@wg0 && svc_st="${GREEN}РАБОТАЕТ${NC}"

        clear
        echo -e "${CYAN}=========================================================${NC}"
        echo -e " Настройки и управление сервером AmneziaWG 3.1"
        echo -e "${CYAN}=========================================================${NC}"
        echo -e " Статус AWG:           $svc_st"
        echo -e " Endpoint:             ${YELLOW}${SERVER_IP}:${SERVER_PORT}${NC}"
        echo -e " Внутренняя подсеть:   ${CYAN}${VPN_SUBNET}.0.0/16${NC}"
        echo -e " Клиентские DNS:       ${CYAN}${CLIENT_DNS}${NC}"
        echo -e " UDP GRO Forwarding:   ${CYAN}${AWG_UDP_GRO:-off}${NC}"
        echo -e "${CYAN}=========================================================${NC}"
        echo " 1. Настройки обфускации, таймингов и сигнатур (I1-I5)"
        echo " 2. Изменить UDP-порт сервера"
        echo " 3. Изменить домен или IP-адрес подключения (Endpoint)"
        echo " 4. Перезапустить протокол AmneziaWG"
        echo " 5. Остановить / Запустить протокол AmneziaWG"
        echo " 6. Обновить модуль ядра и утилиты AWG 3.1"
        echo " 7. Переключить UDP GRO Forwarding (сейчас: ${AWG_UDP_GRO:-off})"
        if [ -f "$NAIVE_CADDYFILE" ]; then
            echo -e " 8. ${RED}Удалить AmneziaWG 3.1 (оставить только NaiveProxy)${NC}"
        else
            echo -e " 8. ${RED}Удалить AmneziaWG 3.1${NC}"
        fi
        echo " 0. Назад в главное меню"
        echo -e "${CYAN}=========================================================${NC}"

        local awg_opt
        read -r -p " Выберите действие (0-8): " awg_opt
        case "${awg_opt:-0}" in
            1) configure_params ;;
            2) change_port ;;
            3) change_endpoint_host ;;
            4) warn_if_ssh_over_vpn; restart_server ;;
            5) stop_vpn_server ;;
            6) update_system ;;
            7)
                if [ "${AWG_UDP_GRO:-off}" = "on" ]; then AWG_UDP_GRO="off"; else AWG_UDP_GRO="on"; fi
                save_settings
                local _wan_if
                _wan_if=$(get_wan_interface)
                if [ -n "$_wan_if" ] && command -v ethtool >/dev/null 2>&1; then
                    if [ "$AWG_UDP_GRO" = "on" ]; then
                        ethtool -K "$_wan_if" rx-udp-gro-forwarding on rx-gro-list off >/dev/null 2>&1 || true
                    else
                        ethtool -K "$_wan_if" rx-udp-gro-forwarding off >/dev/null 2>&1 || true
                    fi
                fi
                if declare -F _api_awg_apply_server_conf >/dev/null 2>&1; then
                    _api_awg_apply_server_conf >/dev/null 2>&1 || true
                fi
                echo -e " ${GREEN}UDP GRO Forwarding переключён: ${YELLOW}${AWG_UDP_GRO}${NC}"
                sleep 1
                ;;
            8)
                uninstall_awg_server
                [ ! -f "$WG_CONF" ] && return
                ;;
            0) return ;;
            *) echo -e " ${RED}Неверный выбор!${NC}"; sleep 1 ;;
        esac
    done
}
