load test_helper

setup() {
    setup_angum_env
}

_set_valid_awg_params() {
    S1=17; S2=17; S3=17; S4=17
    H1=1; H2=2; H3=3; H4=4
    JC=6; JMIN=15; JMAX=60
    CONTENT_PADDING="4-16"
    PERSISTENT_KEEPALIVE="20-29"
    REKEY_AFTER_TIME="95-110"
    REKEY_TIMEOUT="3-6"
    REJECT_AFTER_TIME="150-170"
    KEEPALIVE_TIMEOUT="5-12"
    MAX_HANDSHAKE_ATTEMPTS="15-20"
    RANDOM_TRAILERS="on"
    DISABLE_COOKIES="on"
    I1="<b 0x000100082112a442><r 12>"
    I2=""; I3=""; I4=""; I5=""
}

@test "validate_obfuscation_params accepts valid AWG 3.1 profile" {
    _set_valid_awg_params
    run validate_obfuscation_params "1"
    [ "$status" -eq 0 ]
}

@test "validate_obfuscation_params rejects Jc > 122 (amneziawg-go#111)" {
    _set_valid_awg_params
    JC=123
    I1=""
    run validate_obfuscation_params "0"
    [ "$status" -ne 0 ]
    [[ "$output" == *"amneziawg-go#111"* ]]
}

@test "validate_obfuscation_params accepts boundary Jc=122 with 5 CPS signatures (122+5+1=128)" {
    _set_valid_awg_params
    JC=122
    I1="<b 0x0102>"
    I2="<b 0x0304>"
    I3="<b 0x0506>"
    I4="<b 0x0708>"
    I5="<b 0x090a>"
    run validate_obfuscation_params "1"
    [ "$status" -eq 0 ]
}

@test "validate_obfuscation_params rejects S1 + 56 == S2 and S2 + 28 == S3 collisions" {
    _set_valid_awg_params
    S1=20; S2=76; S3=20; S4=17
    run validate_obfuscation_params "0"
    [ "$status" -ne 0 ]

    _set_valid_awg_params
    S1=17; S2=20; S3=48; S4=17
    run validate_obfuscation_params "0"
    [ "$status" -ne 0 ]
}

@test "check_h_overlap and validate_cps_safety enforce protocol constraints" {
    run check_h_overlap "10-50" "45-100" "200" "300"
    [ "$status" -ne 0 ]
    run check_h_overlap "1" "2" "3" "4"
    [ "$status" -eq 0 ]

    I1="<b 0x16feff><c><r 12>"; I2=""; I3=""; I4=""; I5=""
    run validate_cps_safety
    [ "$status" -ne 0 ]
}

@test "_vps_validate_single_port and _vps_validate_ufw_port_spec enforce bounds" {
    run _vps_validate_single_port "22";                [ "$status" -eq 0 ]
    run _vps_validate_single_port "70000";             [ "$status" -ne 0 ]
    run _vps_validate_ufw_port_spec "443/tcp";         [ "$status" -eq 0 ]
    run _vps_validate_ufw_port_spec "10000:20000/udp"; [ "$status" -eq 0 ]
    run _vps_validate_ufw_port_spec "20000:10000/tcp"; [ "$status" -ne 0 ]
}

@test "_awg_apply_cps_preset applies unified RakNet preset 5 and clear cleanly" {
    _set_valid_awg_params
    _awg_apply_cps_preset 5
    [[ "$I1" == "<b 0x01><t><r 4><b 0x00ffff00fefefefefdfdfdfd12345678><r 8>" ]]
    [[ "$I3" == "<b 0x0700ffff00fefefefefdfdfdfd12345678><r 14>" ]]
    run validate_cps_safety
    [ "$status" -eq 0 ]

    _awg_apply_cps_preset clear
    [ -z "$I1" ] && [ -z "$I2" ] && [ -z "$I3" ]

    run _awg_apply_cps_preset "99"
    [ "$status" -ne 0 ]
}

@test "_awg_detect_cps_preset_name identifies all 5 presets, custom and empty profiles" {
    _awg_apply_cps_preset 1
    [ "$(_awg_detect_cps_preset_name)" = "STUN / WebRTC (VoIP)" ]

    _awg_apply_cps_preset 2
    [ "$(_awg_detect_cps_preset_name)" = "DTLS 1.2 (Client Hello)" ]

    _awg_apply_cps_preset 3
    [ "$(_awg_detect_cps_preset_name)" = "NTPv4 + Gaming UDP" ]

    _awg_apply_cps_preset 4
    [ "$(_awg_detect_cps_preset_name)" = "Mobile RU (iCloud DNS)" ]

    _awg_apply_cps_preset 5
    [ "$(_awg_detect_cps_preset_name)" = "Minecraft Bedrock (RakNet)" ]

    I1="<b 0xdeadbeef><r 8>"; I2=""; I3=""; I4=""; I5=""
    [ "$(_awg_detect_cps_preset_name)" = "Пользовательский" ]

    _awg_apply_cps_preset clear
    [ "$(_awg_detect_cps_preset_name)" = "Не используются" ]
}

@test "v4.9.3: generate_random_params guarantees safe RejectAfterTime (165-180s), RekeyAfterTime (<=112s), and AWG_UDP_GRO defaults off" {
    verify_obfuscation_full() { validate_obfuscation_params "$1"; }
    load_settings 2>/dev/null || true
    [ "$AWG_UDP_GRO" = "off" ]

    local iter rat_max rejat_min rejat_max mha_min mha_max
    for iter in 1 2 3 4 5 6 7 8 9 10; do
        generate_random_params
        rat_max="${REKEY_AFTER_TIME#*-}"
        rejat_min="${REJECT_AFTER_TIME%-*}"
        rejat_max="${REJECT_AFTER_TIME#*-}"
        mha_min="${MAX_HANDSHAKE_ATTEMPTS%-*}"
        mha_max="${MAX_HANDSHAKE_ATTEMPTS#*-}"
        (( rat_max <= 112 ))
        (( rejat_min >= 165 && rejat_max <= 180 ))
        (( rejat_min - rat_max >= 53 ))
        (( mha_min >= 15 && mha_max <= 22 ))
    done

    local out_off="$BATS_TEST_TMPDIR/wg_gro_off.conf" out_on="$BATS_TEST_TMPDIR/wg_gro_on.conf"
    AWG_UDP_GRO="off"
    write_server_interface_section "$out_off" "PRIV" "51820" "HPK"
    grep -q "rx-udp-gro-forwarding off" "$out_off"
    ! grep -q "rx-udp-gro-forwarding on" "$out_off"

    AWG_UDP_GRO="on"
    write_server_interface_section "$out_on" "PRIV" "51820" "HPK"
    grep -q "rx-udp-gro-forwarding on rx-gro-list off" "$out_on"
}
