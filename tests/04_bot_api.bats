load test_helper

setup() {
    setup_angum_env
    export ANGUM_EVENTS_LOG="$BATS_TEST_TMPDIR/events.jsonl"
    export ANGUM_BOT_HOOK="$BATS_TEST_TMPDIR/bot_hook.sh"
    cat << 'SET' > "$SETTINGS_CONF"
SERVER_IP="1.2.3.4"
SERVER_PORT="51820"
HEADER_KEY="AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="
NAIVE_DOMAIN="bot.example.org"
NAIVE_PORT="443"
SB_MAIN_POOL="opera,psiphon"
SB_SITES_POOL="wg1"
SET
    touch "$NGINX_DECOY_CONF"
    printf "bob:SecretPass123\n" > "$NAIVE_USERS"
    cat << 'WG' > "$WG_CONF"
[Interface]
PrivateKey = BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=
Address = 10.90.0.1/16
ListenPort = 51820
HeaderProtectionKey = AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=

# Client: bob
[Peer]
PublicKey = CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC=
AllowedIPs = 10.90.0.2/32
WG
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
    python3 -c 'import sys,json; d=json.loads(sys.argv[1]); c=d["client"]; assert d["ok"] and c["protocols"]["awg"] and c["protocols"]["naive"] and c["awg_vpn_uri"].startswith("vpn://") and c["naive_uri"].startswith("naive+https://bob:") and "?padding=true" in c["naive_uri"] and c["sub_url"].startswith("https://bot.example.org/s/")' "$output"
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

@test "_api_awg_apply_server_conf preserves ListenPort, HeaderProtectionKey and paused peers" {
    sync_wg_config() { return 0; }
    systemctl() { return 0; }
    load_settings
    printf "\n#PAUSED# [Peer]\n#PAUSED# PublicKey = DDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDD=\n" >> "$WG_CONF"

    run _api_awg_apply_server_conf
    [ "$status" -eq 0 ]
    grep -q "^ListenPort = 51820$" "$WG_CONF"
    grep -q "^HeaderProtectionKey = AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=$" "$WG_CONF"
    grep -q "^# Client: bob$" "$WG_CONF"
    grep -q "^#PAUSED# \[Peer\]$" "$WG_CONF"
}

@test "awg-sync-clients delete_all clears only AWG peers and preserves NaiveProxy users" {
    sync_wg_config() { return 0; }
    systemctl() { return 0; }
    rebuild_client_subscriptions() { return 0; }

    run angum_api_dispatch awg-sync-clients delete_all
    [ "$status" -eq 0 ]
    ! grep -q "^# Client: bob" "$WG_CONF"
    [ ! -f "$CLIENTS_DIR/bob.conf" ]
    grep -q "^bob:SecretPass123$" "$NAIVE_USERS"
}

@test "sites-domain-add, sites-domain-del-idx (long domain), sb-eng-info and backups-list return valid JSON" {
    reload_active_singbox() { return 0; }
    local long_dom="very-long-subdomain-for-telegram-callback-limit-test-example.org"
    : > "$SB_DOM_SITES"

    run angum_api_dispatch sites-domain-add "$long_dom"
    [ "$status" -eq 0 ]
    python3 -c 'import sys,json; d=json.loads(sys.argv[1]); assert d["ok"] and sys.argv[2] in d["custom_domains"]' "$output" "$long_dom"

    run angum_api_dispatch sites-domain-del-idx "0"
    [ "$status" -eq 0 ]
    python3 -c 'import sys,json; d=json.loads(sys.argv[1]); assert d["ok"] and sys.argv[2] not in d["custom_domains"]' "$output" "$long_dom"

    run angum_api_dispatch sb-eng-info
    [ "$status" -eq 0 ]
    python3 -c 'import sys,json; d=json.loads(sys.argv[1]); assert d["ok"] and "tun_stack" in d and "torrent_block" in d' "$output"

    run angum_api_dispatch backups-list
    [ "$status" -eq 0 ]
    python3 -c 'import sys,json; d=json.loads(sys.argv[1]); assert d["ok"] and isinstance(d["backups"], list)' "$output"
}

@test "angum api node-info, awg-info cps_profile, and idempotent client-sync work for Master->Node foundation" {
    touch "$NAIVE_CADDYFILE"
    load_settings
    _awg_apply_cps_preset 4
    save_settings

    run angum_api_dispatch node-info
    [ "$status" -eq 0 ]
    python3 -c 'import sys,json; d=json.loads(sys.argv[1]); assert d["ok"] and d["api_version"]==1 and d["node_role"]=="standalone" and d["local_quota_enforce"] is True' "$output"

    run angum_api_dispatch awg-info
    [ "$status" -eq 0 ]
    python3 -c 'import sys,json; d=json.loads(sys.argv[1]); assert d["ok"] and d["cps_profile"]=="Mobile RU (iCloud DNS)"' "$output"

    # Mock system commands for idempotent client-sync
    sync_wg_config() { return 0; }
    rebuild_naive_caddyfile() { return 0; }
    reload_or_restart_naive() { return 0; }
    rebuild_client_subscriptions() { return 0; }
    _provision_awg_for_client() {
        local c="$1"
        if ! grep -q "^# Client: ${c}" "$WG_CONF"; then
            printf "\n# Client: %s\n[Peer]\nPublicKey = EEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEE=\nAllowedIPs = 10.90.0.9/32\n" "$c" >> "$WG_CONF"
            cp "$CLIENTS_DIR/bob.conf" "$CLIENTS_DIR/${c}.conf"
        fi
        return 0
    }

    run angum_api_dispatch client-sync "carol" --naive-pass "SyncPass9988" --limit-gb 50 --no-rebuild-subs
    [ "$status" -eq 0 ]
    python3 -c 'import sys,json; d=json.loads(sys.argv[1]); c=d["client"]; assert d["ok"] and c["name"]=="carol" and c["limit_gb"]==50 and "SyncPass9988" in c["naive_uri"] and not c["paused"]' "$output"

    # Re-run client-sync on existing client with --paused 1 -> idempotent update!
    run angum_api_dispatch client-sync "carol" --paused 1 --naive-pass "NewPass7766" --no-rebuild-subs
    [ "$status" -eq 0 ]
    python3 -c 'import sys,json; d=json.loads(sys.argv[1]); c=d["client"]; assert d["ok"] and c["paused"] is True and "NewPass7766" in c["naive_uri"]' "$output"
}

@test "py/angum/transport.py SSHTransport builds safe ControlMaster command and NodeRegistry persists nodes" {
    python3 - "${ANGUM_ROOT}/py" "$NODES_CONF" "$BATS_TEST_TMPDIR" << 'PY_TEST_TR'
import json, os, sys
sys.path.insert(0, sys.argv[1])
from angum.transport import SSHTransport, NodeRegistry, NodeSpec

nodes_p, tmpd = sys.argv[2], sys.argv[3]
fake_ssh = os.path.join(tmpd, "fake_ssh")
with open(fake_ssh, "w", encoding="utf-8") as f:
    f.write('#!/bin/sh\necho \'{"ok":true,"api_version":1,"node_id":"de1"}\'\n')
os.chmod(fake_ssh, 0o755)

tr = SSHTransport(host="203.0.113.5", port=2222, user="root", key_path="/root/.ssh/id_ed25519", node_id="de1", ssh_bin=fake_ssh)
cmd_str = tr.build_remote_command(["client-sync", "alice", "--note", "hello world"])
assert "'hello world'" in cmd_str and "/usr/local/bin/angum api client-sync alice" in cmd_str
argv = tr.build_ssh_argv(cmd_str)
assert "ControlMaster=auto" in argv and "BatchMode=yes" in argv and "2222" in argv and "root@203.0.113.5" in argv

res = tr.ping()
assert res["ok"] and res["node_id"] == "de1"

reg = NodeRegistry(path=nodes_p)
reg.upsert(NodeSpec(id="de1", label="DE-Frankfurt", host="203.0.113.5", port=2222))
reg2 = NodeRegistry(path=nodes_p)
assert "local" in reg2.nodes and "de1" in reg2.nodes and reg2.nodes["de1"].label == "DE-Frankfurt"
assert reg2.remove("local") is False
assert reg2.remove("de1") is True
PY_TEST_TR
}

@test "Xray (VLESS + XHTTP) full API lifecycle: install, Caddyfile h2c, CDN + X-Origin-Key, client-sync --xray-uuid, and uninstall" {
    touch "$NAIVE_CADDYFILE"
    printf '#!/bin/sh\nexit 0\n' > "$XRAY_BIN"
    chmod 755 "$XRAY_BIN"
    systemctl() { return 0; }
    reload_or_restart_naive() { return 0; }
    deploy_nginx_decoy() {
        : > "$NGINX_DECOY_CONF"
        _append_xray_nginx_servers "${1:-}"
        return 0
    }
    setup_traffic_accounting() { return 0; }
    rebuild_client_subscriptions() { return 0; }

    # Reject same domain as NAIVE_DOMAIN
    run angum_api_dispatch xray-install "bot.example.org" "1"
    [ "$status" -ne 0 ]

    # Install Xray on subdomain (skip live DNS check via force_dns=1)
    run angum_api_dispatch xray-install "api.example.org" "1"
    [ "$status" -eq 0 ]
    python3 -c 'import sys,json; d=json.loads(sys.argv[1]); assert d["ok"] and d["installed"] and d["domain"]=="api.example.org" and d["mode"]=="packet-up" and d["xmux"] is True' "$output"

    # Verify Xray config (outbound -> Sing-box 127.0.0.1:10881, Direct inbound 10443, Stats/Handler API)
    python3 - "$XRAY_CONF" << 'PY_XCFG'
import json, sys
cfg = json.load(open(sys.argv[1], encoding="utf-8"))
assert "StatsService" in cfg["api"]["services"] and "HandlerService" in cfg["api"]["services"]
sb_out = next(o for o in cfg["outbounds"] if o["tag"] == "singbox-out")
assert sb_out["protocol"] == "socks" and "servers" not in sb_out["settings"] and sb_out["settings"]["address"] == "127.0.0.1" and sb_out["settings"]["port"] == 10881
d_in = next(i for i in cfg["inbounds"] if i["tag"] == "vless-xhttp-direct")
assert d_in["port"] == 10443 and d_in["streamSettings"]["network"] == "xhttp"
assert any(c["email"] == "bob" for c in d_in["settings"]["clients"])
PY_XCFG

    # Verify Caddyfile has h2c & flush_interval -1 and Nginx decoy has separate server_name
    grep -q "api.example.org:443" "$NAIVE_CADDYFILE"
    grep -q "h2c://127.0.0.1:10443" "$NAIVE_CADDYFILE"
    grep -q "flush_interval -1" "$NAIVE_CADDYFILE"
    grep -q "server_name api.example.org;" "$NGINX_DECOY_CONF"
    [ -f "$NGINX_DECOY_XRAY_DIR/index.html" ]

    # Add CDN subdomain & X-Origin-Key
    run angum_api_dispatch xray-cdn "cdn.example.org"
    [ "$status" -eq 0 ]
    python3 -c 'import sys,json; d=json.loads(sys.argv[1]); assert d["ok"] and d["cdn_domain"]=="cdn.example.org" and d["cdn_path"].startswith("/api/v2/edge-")' "$output"

    run angum_api_dispatch xray-origin-key "SecretKey123456"
    [ "$status" -eq 0 ]
    grep -q "header X-Origin-Key SecretKey123456" "$NAIVE_CADDYFILE"
    grep -q "h2c://127.0.0.1:10444" "$NAIVE_CADDYFILE"
    grep -q "server_name cdn.example.org;" "$NGINX_DECOY_CONF"

    # Multi-node client-sync --xray-uuid + node-info protocols.xray
    sync_wg_config() { return 0; }
    rebuild_naive_caddyfile() { return 0; }
    _provision_awg_for_client() { return 0; }
    local fixed_uuid="11111111-2222-4333-8444-555555555555"
    run angum_api_dispatch client-sync "bob" --xray-uuid "$fixed_uuid" --no-rebuild-subs
    [ "$status" -eq 0 ]
    python3 -c 'import sys,json; d=json.loads(sys.argv[1]); c=d["client"]; assert d["ok"] and c["xray_uuid"]==sys.argv[2] and c["xray_direct_uri"].startswith("vless://"+sys.argv[2]+"@api.example.org:443?") and c["xray_cdn_uri"].startswith("vless://"+sys.argv[2]+"@cdn.example.org:443?")' "$output" "$fixed_uuid"

    run angum_api_dispatch node-info
    [ "$status" -eq 0 ]
    python3 -c 'import sys,json; d=json.loads(sys.argv[1]); x=d["protocols"]["xray"]; assert d["ok"] and x["installed"] and x["domain"]=="api.example.org" and x["cdn_domain"]=="cdn.example.org" and x["mode"]=="packet-up"' "$output"

    # Uninstall Xray cleanly (NaiveProxy remains)
    run angum_api_dispatch xray-uninstall
    [ "$status" -eq 0 ]
    python3 -c 'import sys,json; d=json.loads(sys.argv[1]); assert d["ok"] and d["installed"] is False' "$output"
    [ ! -f "$XRAY_CONF" ]
    [ -f "$NAIVE_CADDYFILE" ]
}

@test "v4.9.1 regressions: updates-run xray, logs xray, restart xray target, and diag Xray alignment + issue counter" {
    touch "$NAIVE_CADDYFILE"
    printf '#!/bin/sh\nexit 0\n' > "$XRAY_BIN"
    chmod 755 "$XRAY_BIN"
    systemctl() { return 0; }
    ensure_xray_bin() { touch "$BATS_TEST_TMPDIR/xray_updated"; return 0; }
    _xray_restart_and_verify() { return 0; }
    rebuild_xray_config() { return 0; }
    touch "$XRAY_CONF"

    # restart xray must NOT invoke ensure_xray_bin
    run angum_api_dispatch restart xray
    [ "$status" -eq 0 ]
    [ ! -f "$BATS_TEST_TMPDIR/xray_updated" ]

    # updates-run xray must succeed and invoke ensure_xray_bin
    run angum_api_dispatch updates-run xray
    [ "$status" -eq 0 ]
    [ -f "$BATS_TEST_TMPDIR/xray_updated" ]
    python3 -c 'import sys,json; d=json.loads(sys.argv[1]); assert d["ok"] and d["target"]=="xray"' "$output"

    # logs xray must be accepted
    journalctl() { echo "mock xray log line"; }
    run angum_api_dispatch logs xray
    [ "$status" -eq 0 ]
    python3 -c 'import sys,json; d=json.loads(sys.argv[1]); assert d["ok"] and d["source"]=="xray" and "mock xray log line" in d["logs"]' "$output"

    # Verify diag.sh uses lowercase ((issues++)) and exact 9-col alignment matching [OK] and [FAIL]
    python3 - "$ANGUM_ROOT/lib/diag.sh" << 'PY_DIAG_CHK'
import re, sys
txt = open(sys.argv[1], encoding="utf-8").read()
assert "ISSUES=" not in txt, "Uppercase ISSUES bug still present in lib/diag.sh!"
m_ok = re.search(r'echo -e "(\s+)\$\{GREEN\}\[OK\]\$\{NC\}(\s+)Xray \(XHTTP\)', txt)
m_fl = re.search(r'echo -e "(\s+)\$\{RED\}\[FAIL\](\s+)Xray \(XHTTP\)', txt)
assert m_ok and m_fl, "Xray diag lines not found or wrong format"
col_ok = len(m_ok.group(1)) + len("[OK]") + len(m_ok.group(2))
col_fl = len(m_fl.group(1)) + len("[FAIL]") + len(m_fl.group(2))
assert col_ok == 9 and col_fl == 9, f"Misaligned Xray status lines: ok={col_ok}, fail={col_fl}"
PY_DIAG_CHK
}

@test "v4.9.1 regressions: clients.sh get_client_proto_and_state includes Xray and _restart_bot_after_update helper exists" {
    ensure_client_meta_record "bob" "0" >/dev/null
    touch "$XRAY_CONF"
    run get_client_proto_and_state "bob"
    [ "$status" -eq 0 ]
    [[ "$output" == *"Xray"* ]]
    [[ "$output" == *"|1" ]]

    declare -F _restart_bot_after_update >/dev/null
    grep -q 'systemd-run' "$ANGUM_ROOT/lib/core.sh"
    grep -q 'clear_xray' "$ANGUM_ROOT/lib/clients.sh"
    grep -q 'Xray:' "$ANGUM_ROOT/lib/clients.sh"
}
