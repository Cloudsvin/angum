load test_helper

setup() {
    setup_angum_env
    export ANGUM_EVENTS_LOG="$BATS_TEST_TMPDIR/events.jsonl"
    export ANGUM_BOT_HOOK="$BATS_TEST_TMPDIR/bot_hook.sh"
    cat << 'SET' > "$SETTINGS_CONF"
SERVER_IP="1.2.3.4"
SERVER_PORT="51820"
NAIVE_DOMAIN="bot.example.org"
NAIVE_PORT="443"
SB_MAIN_POOL="opera,psiphon"
SB_SITES_POOL="wg1"
SET
    touch "$NGINX_DECOY_CONF"
    printf "bob:SecretPass123\n" > "$NAIVE_USERS"
    printf "# Client: bob\n[Peer]\n" > "$WG_CONF"
    cat << 'AWG' > "$CLIENTS_DIR/bob.conf"
[Interface]
Address = 10.90.0.2/32
PrivateKey = AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=
MTU = 1280
DNS = 1.1.1.1, 1.0.0.1

[Peer]
PublicKey = BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=
Endpoint = 1.2.3.4:51820
AllowedIPs = 0.0.0.0/0
AWG
}

@test "angum api clients and client-info return valid JSON with links and protocols" {
    ensure_client_meta_record "bob" "0" >/dev/null
    run angum_api_dispatch clients
    [ "$status" -eq 0 ]
    python3 -c 'import sys,json; d=json.loads(sys.argv[1]); assert d["ok"] and d["count"]==1 and d["clients"][0]["name"]=="bob"' "$output"

    run angum_api_dispatch client-info "bob"
    [ "$status" -eq 0 ]
    python3 -c 'import sys,json; d=json.loads(sys.argv[1]); c=d["client"]; assert d["ok"] and c["protocols"]["awg"] and c["protocols"]["naive"] and c["awg_vpn_uri"].startswith("vpn://") and c["naive_uri"].startswith("naive+https://bob:") and c["sub_url"].startswith("https://bot.example.org/s/")' "$output"
}

@test "angum api client-quota, client-expire, client-set-meta and client-rotate-sub update JSON state" {
    run angum_api_dispatch client-quota "bob" "75"
    [ "$status" -eq 0 ]
    python3 -c 'import sys,json; d=json.loads(sys.argv[1]); assert d["ok"] and d["client"]["limit_gb"]==75' "$output"

    run angum_api_dispatch client-expire "bob" "2027-12-31"
    [ "$status" -eq 0 ]
    python3 -c 'import sys,json; d=json.loads(sys.argv[1]); assert d["ok"] and d["client"]["expire_date"]=="2027-12-31"' "$output"

    run angum_api_dispatch client-set-meta "bob" "tg_id" "987654321"
    [ "$status" -eq 0 ]
    python3 -c 'import sys,json; d=json.loads(sys.argv[1]); assert d["ok"] and d["client"]["tg_id"]=="987654321"' "$output"

    local old_tok
    old_tok=$(python3 -c 'import sys,json; print(json.loads(sys.argv[1])["client"]["sub_token"])' "$output")
    run angum_api_dispatch client-rotate-sub "bob"
    [ "$status" -eq 0 ]
    python3 -c 'import sys,json; d=json.loads(sys.argv[1]); assert d["ok"] and d["client"]["sub_token"] != sys.argv[2]' "$output" "$old_tok"
}

@test "angum api rejects invalid client names and unknown subcommands with JSON error" {
    run angum_api_dispatch client-create "bad name;rm -rf /"
    [ "$status" -ne 0 ]
    python3 -c 'import sys,json; d=json.loads(sys.argv[1]); assert d["ok"] is False and "invalid client name" in d["error"]' "$output"

    run angum_api_dispatch nonexistent-cmd
    [ "$status" -ne 0 ]
    python3 -c 'import sys,json; d=json.loads(sys.argv[1]); assert d["ok"] is False and "unknown api command" in d["error"]' "$output"
}

@test "angum api routing-status returns pools and tunnel states in JSON" {
    _get_active_tunnels() { echo "1|1|0|1|0"; }
    run angum_api_dispatch routing-status
    [ "$status" -eq 0 ]
    python3 -c 'import sys,json; d=json.loads(sys.argv[1]); assert d["ok"] and d["main_pool"]==["opera","psiphon"] and d["sites_pool"]==["wg1"] and d["tunnels"]["opera"]["active"] and d["tunnels"]["wg1"]["active"]' "$output"
}

@test "_angum_emit_event writes JSONL and invokes executable bot_hook.sh" {
    cat << 'HK' > "$ANGUM_BOT_HOOK"
#!/bin/bash
printf '%s\n' "$1" > "$BATS_TEST_TMPDIR/hook_received.json"
HK
    chmod 755 "$ANGUM_BOT_HOOK"

    run _angum_emit_event "client_auto_paused" "bob" "quota"
    [ "$status" -eq 0 ]
    [ -f "$ANGUM_EVENTS_LOG" ]
    [ -f "$BATS_TEST_TMPDIR/hook_received.json" ]
    python3 -c 'import sys,json; d=json.load(open(sys.argv[1])); assert d["event"]=="client_auto_paused" and d["target"]=="bob" and d["detail"]=="quota"' "$BATS_TEST_TMPDIR/hook_received.json"
}
