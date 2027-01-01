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

@test "v4.9.2 regressions: Xray online status in API, NAIVE_DOMAIN collision guard, updates-run all includes Naive+OpenFlux, and atomic Caddyfile without CDN ACME spam" {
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

    # 1. Install Xray + CDN and verify atomic Caddyfile has @xray_cdn_host (NO separate cdn.example.org:443 ACME site block)
    run angum_api_dispatch xray-install "api.example.org" "1"
    [ "$status" -eq 0 ]
    run angum_api_dispatch xray-cdn "cdn.example.org"
    [ "$status" -eq 0 ]
    grep -q "@xray_cdn_host" "$NAIVE_CADDYFILE"
    grep -q "host cdn.example.org" "$NAIVE_CADDYFILE"
    grep -q "@xray_cdn_via_origin" "$NAIVE_CADDYFILE"
    ! grep -q "^cdn\.example\.org:443" "$NAIVE_CADDYFILE"

    # 2. NAIVE_DOMAIN must reject collision with XRAY_DOMAIN and XRAY_CDN_DOMAIN
    run angum_api_dispatch naive-domain "api.example.org"
    [ "$status" -ne 0 ]
    run angum_api_dispatch naive-domain "cdn.example.org"
    [ "$status" -ne 0 ]

    # 3. Client active ONLY via Xray (xray_last_seen within 180s) must report online=true
    python3 - "$WORKDIR/client_traffic.json" << 'PY_XR_ON'
import json, sys, time
now = int(time.time())
db = dict(
    schema=4, ym="2026-12", naive_boot_id="",
    clients=dict(
        bob=dict(
            awg_month_dl=0, awg_month_ul=0, awg_last_seen=0,
            naive_month_dl=0, naive_month_ul=0, naive_active=0, naive_last_seen=0,
            of_month_dl=0, of_month_ul=0, of_active=0, of_last_seen=0,
            xray_month_dl=4096, xray_month_ul=2048, xray_last_seen=now - 10,
        )
    )
)
json.dump(db, open(sys.argv[1], "w", encoding="utf-8"))
PY_XR_ON
    run angum_api_dispatch client-info "bob"
    [ "$status" -eq 0 ]
    python3 -c 'import sys,json; d=json.loads(sys.argv[1]); c=d["client"]; assert d["ok"] and c["online"] is True and c["traffic"]["xray_bytes"]==6144' "$output"

    # 4. updates-run all must invoke NaiveProxy, Xray, and OpenFlux updaters too
    touch "$OPENFLUX_CONF"
    sed -i 's/^OPENFLUX_ENABLED=.*/OPENFLUX_ENABLED="on"/' "$SETTINGS_CONF" 2>/dev/null || true
    echo 'OPENFLUX_ENABLED="on"' >> "$SETTINGS_CONF"
    apt_safe() { return 0; }
    ensure_kernel_dkms_sync() { return 0; }
    update_system() { return 0; }
    ensure_caddy_naive_bin() { touch "$BATS_TEST_TMPDIR/upd_naive"; return 0; }
    ensure_xray_bin() { touch "$BATS_TEST_TMPDIR/upd_xray"; return 0; }
    ensure_openflux_bin() { touch "$BATS_TEST_TMPDIR/upd_of"; return 0; }
    _api_cmd_openflux_restart() { return 0; }
    self_update_angum() { return 0; }
    run angum_api_dispatch updates-run all
    [ "$status" -eq 0 ]
    [ -f "$BATS_TEST_TMPDIR/upd_naive" ]
    [ -f "$BATS_TEST_TMPDIR/upd_xray" ]
    [ -f "$BATS_TEST_TMPDIR/upd_of" ]
}

@test "v4.9.2 regressions: clients.sh Xray display is in display_unified_client_card (not show_client_qr), QR supports Xray, updates.sh has case 12, no literal newlines" {
    python3 - "$ANGUM_ROOT" << 'PY_V492_STRUCT'
import os, re, sys
root = sys.argv[1]

cl = open(os.path.join(root, "lib/clients.sh"), encoding="utf-8").read()
qr_blk = cl[cl.index("show_client_qr() {"):cl.index("_provision_awg_for_client() {")]
duc_blk = cl[cl.index("display_unified_client_card() {"):cl.index("create_client() {")]

# Xray protocol print block must live ONLY in display_unified_client_card, never in show_client_qr
assert "Протокол Xray (VLESS + XHTTP)" not in qr_blk, "Misplaced Xray display block still inside show_client_qr!"
assert "Протокол Xray (VLESS + XHTTP)" in duc_blk, "Xray display block missing from display_unified_client_card!"
# show_client_qr must support xray and xray_cdn options
assert 'qr_actions+=("xray")' in qr_blk and 'qr_actions+=("xray_cdn")' in qr_blk
assert 'show_client_qr "${CLIENT_CONF}" "${AWG_LINK}" "${NAIVE_LINK}" "${OF_LINK}" "${SUB_LINK}" "${XRAY_DIRECT_LINK}" "${XRAY_CDN_LINK}"' in duc_blk
# No global leak of has_x
for fn in ("list_clients()", "toggle_pause_client()", "sync_existing_clients_across_protocols()"):
    s = cl.index(fn)
    hdr = cl[s:s+900]
    assert "has_o has_x" in hdr, f"has_x not declared local in {fn}"

# updates.sh must have case 12) and prompt (0-12...)
upd = open(os.path.join(root, "lib/updates.sh"), encoding="utf-8").read()
assert "(0-12" in upd
assert re.search(r"^\s+12\)\s*$", upd, re.M), "Missing case 12) in lib/updates.sh"

# No literal multiline echo -e " or $' in naive.sh, clients.sh, diag.sh
for rel in ("lib/clients.sh", "lib/naive.sh", "lib/diag.sh"):
    for idx, ln in enumerate(open(os.path.join(root, rel), encoding="utf-8").read().splitlines(), 1):
        assert not ln.rstrip().endswith('echo -e "'), f"Literal newline in echo -e at {rel}:{idx}"
        assert not ln.rstrip().endswith("$'"), f"Literal newline in $'...' at {rel}:{idx}"
PY_V492_STRUCT
}

@test "v4.9.3 regressions: status clients_unique_online deduplication, traffic_flush xray_month_dl marker, and hot-sync rmu-before-adu" {
    # 1. Verify setup_traffic_accounting uses xray_month_dl marker (not stale angum-limit-actions)
    grep -q 'grep -q "sharing_guard_v5" "\$WORKDIR/traffic_flush.sh"' "$ANGUM_ROOT/lib/clients.sh"
    ! grep -q 'grep -q "angum-limit-actions" "\$WORKDIR/traffic_flush.sh"' "$ANGUM_ROOT/lib/clients.sh"

    # 2. Verify status returns deduplicated clients_unique_online across AWG + Xray
    touch "$XRAY_CONF"
    python3 - "$WORKDIR/client_traffic.json" "$XRAY_CONF" << 'PY_ST_ON'
import json, sys, time
now = int(time.time())
tr_p, xr_p = sys.argv[1:3]
# bob is online on BOTH AWG and Xray (must count once); dave is Xray-only online -> total online = 2
json.dump(dict(
    schema=4, ym="2026-12", naive_boot_id="",
    clients=dict(
        bob=dict(awg_last_seen=now - 5, xray_last_seen=now - 5),
        dave=dict(xray_last_seen=now - 10),
    ),
), open(tr_p, "w", encoding="utf-8"))
json.dump(dict(
    inbounds=[dict(tag="vless-xhttp-direct", settings=dict(clients=[dict(id="u1", email="bob"), dict(id="u2", email="dave")]))]
), open(xr_p, "w", encoding="utf-8"))
PY_ST_ON
    run angum_api_dispatch status
    [ "$status" -eq 0 ]
    python3 -c 'import sys,json; d=json.loads(sys.argv[1]); assert d["ok"] and d["clients_unique_total"]==2 and d["clients_unique_online"]==2' "$output"

    # 3. Verify _xray_hot_sync_client "add" calls rmu before adu without restarting service
    cat << 'MOCK_XR' > "$XRAY_BIN"
#!/bin/sh
echo "$*" >> "$BATS_TEST_TMPDIR/xray_api_calls.log"
exit 0
MOCK_XR
    chmod 755 "$XRAY_BIN"
    cat << 'SET' > "$SETTINGS_CONF"
SERVER_IP="1.2.3.4"
NAIVE_DOMAIN="bot.example.org"
XRAY_DOMAIN="api.example.org"
XRAY_PATH="/api/v2/sync-111111"
SET
    systemctl() {
        if [ "$1" = "is-active" ]; then return 0; fi
        echo "UNEXPECTED_SYSTEMCTL $*" >> "$BATS_TEST_TMPDIR/xray_api_calls.log"
        return 0
    }
    _xray_hot_sync_client "add" "bob" "11111111-2222-4333-8444-555555555555"
    grep -q "api rmu .* bob" "$BATS_TEST_TMPDIR/xray_api_calls.log"
    grep -q "api adu " "$BATS_TEST_TMPDIR/xray_api_calls.log"
    ! grep -q "UNEXPECTED_SYSTEMCTL" "$BATS_TEST_TMPDIR/xray_api_calls.log"
}

@test "v4.9.4: awg-udp-gro API, sharing-info/sharing-set API, Xray access log, and Anti-Sharing >=3 IPs guard" {
    # 1. awg-udp-gro toggle via API
    sync_wg_config() { return 0; }
    systemctl() { return 0; }
    run angum_api_dispatch awg-info
    [ "$status" -eq 0 ]
    python3 -c 'import sys,json; d=json.loads(sys.argv[1]); assert d["ok"] and d["udp_gro"] is False' "$output"

    run angum_api_dispatch awg-udp-gro on
    [ "$status" -eq 0 ]
    python3 -c 'import sys,json; d=json.loads(sys.argv[1]); assert d["ok"] and d["udp_gro"] is True' "$output"
    grep -q "rx-udp-gro-forwarding on rx-gro-list off" "$WG_CONF"

    run angum_api_dispatch awg-udp-gro toggle
    [ "$status" -eq 0 ]
    python3 -c 'import sys,json; d=json.loads(sys.argv[1]); assert d["ok"] and d["udp_gro"] is False' "$output"
    grep -q "rx-udp-gro-forwarding off" "$WG_CONF"

    # 2. sharing-info & sharing-set API
    run angum_api_dispatch sharing-info
    [ "$status" -eq 0 ]
    python3 -c 'import sys,json; d=json.loads(sys.argv[1]); assert d["ok"] and d["enabled"] is True and d["max_ips"]==3 and d["pause_min"]==15' "$output"

    run angum_api_dispatch sharing-set --max-ips 4 --pause-min 30 --enabled off
    [ "$status" -eq 0 ]
    python3 -c 'import sys,json; d=json.loads(sys.argv[1]); assert d["ok"] and d["enabled"] is False and d["max_ips"]==4 and d["pause_min"]==30' "$output"

    run angum_api_dispatch sharing-set --enabled on --max-ips 3 --pause-min 15
    [ "$status" -eq 0 ]

    # 3. Verify naive_stats Go source tracks client IPs and Xray config enables /run/angum-xray-access.log
    grep -q 'json:"ips,omitempty"' "$ANGUM_ROOT/lib/naive.sh"
    grep -q 'header_up X-Real-IP {remote_host}' "$ANGUM_ROOT/lib/naive.sh"
    grep -q '/run/angum-xray-access.log' "$ANGUM_ROOT/lib/xray.sh"
    grep -q 'sharing_guard_v5' "$ANGUM_ROOT/lib/clients.sh"
}

@test "v4.9.6 regressions: paused clients never count online, clear_ips resets recent_ips, sb-stack removed, --post-update & Xray log optional port" {
    # 1. sb-stack must be rejected as unknown command
    run angum_api_dispatch sb-stack system
    [ "$status" -ne 0 ]

    # 2. Pause bob while bob has fresh traffic timestamps -> online must be False in client-info AND clients_unique_online == 0 in status
    python3 - "$WORKDIR/client_traffic.json" << 'PY_P_TR'
import json, sys, time
now = int(time.time())
json.dump(dict(
    schema=4, ym="2026-12", naive_boot_id="",
    clients=dict(bob=dict(
        awg_last_seen=now - 5, naive_last_seen=now - 5, naive_active=2, xray_last_seen=now - 5,
        recent_ips={"1.1.1.1": now - 5, "2.2.2.2": now - 5, "3.3.3.3": now - 5},
    ))
), open(sys.argv[1], "w", encoding="utf-8"))
PY_P_TR
    sed -i 's|^# Client: bob$|# Client: bob [PAUSED]|' "$WG_CONF"
    sed -i 's|^bob:|#PAUSED#bob:|' "$NAIVE_USERS"

    run angum_api_dispatch client-info "bob"
    [ "$status" -eq 0 ]
    python3 -c 'import sys,json; d=json.loads(sys.argv[1]); c=d["client"]; assert d["ok"] and c["paused"] is True and c["online"] is False' "$output"

    run angum_api_dispatch status
    [ "$status" -eq 0 ]
    python3 -c 'import sys,json; d=json.loads(sys.argv[1]); assert d["ok"] and d["clients_unique_online"] == 0' "$output"

    # 3. _modify_client_traffic_db clear_ips empties recent_ips for bob
    _modify_client_traffic_db "clear_ips" "bob"
    python3 - "$WORKDIR/client_traffic.json" << 'PY_CLR_CHK'
import json, sys
db = json.load(open(sys.argv[1], encoding="utf-8"))
assert db["clients"]["bob"]["recent_ips"] == {}
PY_CLR_CHK

    # 4. Verify traffic_flush.sh writes client_traffic.json AFTER clearing recent_ips on sharing_expired & supports optional port in Xray log
    python3 - "$ANGUM_ROOT/lib/clients.sh" "$ANGUM_ROOT/lib/cli.sh" << 'PY_ORD_CHK'
import re, sys
cl = open(sys.argv[1], encoding="utf-8").read()
cli = open(sys.argv[2], encoding="utf-8").read()
i1 = cl.index('write_atomic "$WORKDIR/traffic_flush.sh"')
i2 = cl.index("cat << 'EOF' > /etc/systemd/system/angum-traffic.service", i1)
tf = cl[i1:i2]
assert tf.index('c_tr["recent_ips"] = {}') < tf.index("os.replace(tmp_db, db_path)"), "db saved before recent_ips clear!"
m1 = re.search(r"^(\d{4}/\d{2}/\d{2} \d{2}:\d{2}:\d{2}).*?from (?:tcp:|udp:)?(\[?[0-9a-fA-F.:]+\]?)(?::\d+)?\b.*?email:\s*(\S+)", "2026/12/28 12:00:00 from 8.8.8.8 accepted tcp:example.com:443 email: bob")
assert m1 and m1.group(2) == "8.8.8.8" and m1.group(3) == "bob"
assert "--post-update)" in cli
PY_ORD_CHK
}

@test "v4.9.8 regressions: Caddy grace_period 5s & root TLS block, Xray trustedXForwardedFor, Watchdog entrypoints, client-reissue-keys & TUI header" {
    # 1. TUI header has clean Angum title without protocol list
    grep -q 'HEADER_TITLE="Angum"' "$ANGUM_ROOT/angum.sh"
    ! grep -q 'TITLE_PARTS=' "$ANGUM_ROOT/angum.sh"

    # 2. Caddyfile has grace_period 5s and separate root domain block (no `:443, <domain>:443`)
    cat << 'SET' > "$SETTINGS_CONF"
NAIVE_DOMAIN="vpn.example.org"
NAIVE_PORT="443"
XRAY_ENABLED="on"
XRAY_DOMAIN="api.example.org"
XRAY_PATH="/api/v2/sync-112233"
SET
    printf "bob:OldPass1234567890\n" > "$NAIVE_USERS"
    touch "$XRAY_CONF"
    rebuild_naive_caddyfile
    grep -q 'grace_period 5s' "$NAIVE_CADDYFILE"
    grep -q '^vpn\.example\.org:443 {' "$NAIVE_CADDYFILE"
    ! grep -q '^:443, vpn\.example\.org:443' "$NAIVE_CADDYFILE"

    # 3. Xray config has sockopt.trustedXForwardedFor = ["127.0.0.1", "::1"]
    rebuild_xray_config
    python3 - "$XRAY_CONF" << 'PY_XR_TFF'
import json, sys
cfg = json.load(open(sys.argv[1], encoding="utf-8"))
vless_inbs = [i for i in cfg["inbounds"] if i.get("protocol") == "vless"]
assert vless_inbs, "No vless inbounds"
for i in vless_inbs:
    tff = i["streamSettings"]["sockopt"]["trustedXForwardedFor"]
    assert tff == ["X-Real-IP"], f"Bad trustedXForwardedFor: {tff}"
PY_XR_TFF

    # 4. Watchdog monitors entrypoints (angum-naive :443, nginx, angum-xray) & emits service_restarted
    grep -q 'watchdog_v2_entrypoints' "$ANGUM_ROOT/lib/watchdog.sh"
    grep -q 'notify_service_restart "angum-naive"' "$ANGUM_ROOT/lib/watchdog.sh"
    grep -q 'notify_service_restart "angum-xray"' "$ANGUM_ROOT/lib/watchdog.sh"
    grep -q 'notify_service_restart "nginx"' "$ANGUM_ROOT/lib/watchdog.sh"
    grep -q 'TimeoutStopSec=10' "$ANGUM_ROOT/lib/naive.sh"
    grep -q 'StartLimitIntervalSec=0' "$ANGUM_ROOT/lib/naive.sh"
    grep -q 'StartLimitIntervalSec=0' "$ANGUM_ROOT/lib/xray.sh"

    # 5. client-reissue-keys rotates sub_token, NaiveProxy password & Xray UUID
    old_tok=$(ensure_client_meta_record "bob" "0")
    old_uuid=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["clients"]["bob"].get("xray_uuid",""))' "$CLIENT_META")
    old_npass=$(grep '^bob:' "$NAIVE_USERS" | cut -d':' -f2)

    run angum_api_dispatch client-reissue-keys "bob"
    [ "$status" -eq 0 ]
    python3 - "$output" "$old_tok" "$old_uuid" "$old_npass" "$NAIVE_USERS" << 'PY_REISSUE_CHK'
import json, sys
d = json.loads(sys.argv[1])
old_tok, old_uuid, old_npass, nv_p = sys.argv[2:6]
assert d["ok"], d
c = d["client"]
assert c["sub_token"] and c["sub_token"] != old_tok
assert c["xray_uuid"] and c["xray_uuid"] != old_uuid
new_npass = [l.split(":",1)[1].strip() for l in open(nv_p) if l.startswith("bob:")][0]
assert new_npass and new_npass != old_npass
assert "active_ips_count" in c and "auto_resume_at" in c
assert d.get("openflux_installed") is False
PY_REISSUE_CHK
}

@test "v4.9.9: healthcheck engine (quick & deep), JSON/text formats, API healthcheck & health-daily-set, quiet daily autocheck" {
    # 1. Prepare realistic isolated Angum files with a deliberate Caddy catch-all & duplicate tg_id to verify detection
    cat << 'SET' > "$SETTINGS_CONF"
NAIVE_DOMAIN="main.example.org"
NAIVE_PORT="443"
XRAY_ENABLED="on"
XRAY_DOMAIN="api.example.org"
XRAY_PATH="/api/v2/sync-123"
SET
    printf "alice:Pass123456\n" > "$NAIVE_USERS"
    chmod 600 "$NAIVE_USERS"
    printf ":443, main.example.org:443 {\n}\n" > "$NAIVE_CADDYFILE"
    printf '{"schema":1,"clients":{"alice":{"tg_id":"555","sub_token":"tok1"},"bob":{"tg_id":"555","sub_token":"tok2"}}}\n' > "$CLIENT_META"
    chmod 600 "$CLIENT_META"
    touch "$XRAY_CONF"
    rebuild_xray_config

    # 2. Run API `healthcheck quick` and validate JSON schema & detections
    run angum_api_dispatch healthcheck quick
    [ "$status" -eq 0 ]
    python3 - "$output" << 'PY_HC_API'
import json, sys
d = json.loads(sys.argv[1])
assert d["ok"] is True and d["mode"] == "quick"
assert 0 <= d["score"] <= 100
assert len(d["layers"]) == 6
layer_map = {l["id"]: l for l in d["layers"]}
assert set(layer_map.keys()) == {"system", "configs", "protocols", "tunnels", "subs", "control"}
# Must detect bad catch-all Caddy contract & missing grace_period 5s
cfg_chks = {c["id"]: c for c in layer_map["configs"]["checks"]}
assert cfg_chks["caddy_contract"]["status"] in ("warn", "fail")
assert cfg_chks["xray_tff"]["status"] == "ok"
# Multi-profile Telegram bindings are allowed and reported cleanly
sub_chks = {c["id"]: c for c in layer_map["subs"]["checks"]}
assert sub_chks["tg_1to1"]["status"] == "ok" and "профилей:" in sub_chks["tg_1to1"]["detail"]
PY_HC_API

    # 3. Verify text report output format
    run run_health_check_py quick text
    [[ "$output" == *"Диагностика сервера Angum"* ]]
    [[ "$output" == *"Конфиги и TLS"* ]]

    # 4. Verify health-daily-set API creates & removes systemd timer cleanly
    systemctl() { return 0; }
    run angum_api_dispatch health-daily-set on
    [ "$status" -eq 0 ]
    python3 -c 'import json,sys; d=json.loads(sys.argv[1]); assert d["ok"] and d["daily_enabled"] is True' "$output"
    [ -f "$HEALTH_SVC" ] && [ -f "$HEALTH_TMR" ]
    grep -q -- '--health-daily' "$HEALTH_SVC"
    grep -q 'OnCalendar=daily' "$HEALTH_TMR"

    run angum_api_dispatch health-daily-set off
    [ "$status" -eq 0 ]
    python3 -c 'import json,sys; d=json.loads(sys.argv[1]); assert d["ok"] and d["daily_enabled"] is False' "$output"
    [ ! -f "$HEALTH_TMR" ]

    # 5. Quiet daily autocheck: silent when 0 fail/0 warn, emits health_alert when issues exist
    local ev_log="$BATS_TEST_TMPDIR/health_events.log"
    _angum_emit_event() { printf '%s|%s|%s\n' "$1" "$2" "$3" >> "$ev_log"; }

    run_health_check_py() { printf '{"ok":true,"score":100,"counts":{"ok":10,"warn":0,"fail":0,"info":0},"layers":[]}\n'; }
    run_health_daily_check
    [ ! -s "$ev_log" ]

    run_health_check_py() { printf '{"ok":true,"score":80,"counts":{"ok":8,"warn":1,"fail":1,"info":0},"layers":[{"id":"configs","checks":[{"name":"TLS main","status":"fail","detail":"3 дн."},{"name":"NTP","status":"warn","detail":"off"}]}]}\n'; }
    run_health_daily_check
    [ -s "$ev_log" ]
    grep -q '^health_alert|80:1:1|' "$ev_log"
}

@test "v4.10.0 API: offsite-backup-info/set/key, audit-log & country-labeled URIs in client-info" {
    systemctl() { return 0; }
    cat << 'SET' > "$SETTINGS_CONF"
NAIVE_DOMAIN="main.example.org"
NAIVE_PORT="443"
SERVER_COUNTRY="Finland"
SERVER_COUNTRY_CODE="FI"
SET
    printf "alice:Pass123456\n" > "$NAIVE_USERS"

    run angum_api_dispatch client-info "alice"
    [ "$status" -eq 0 ]
    python3 -c 'import json,sys,urllib.parse; d=json.loads(sys.argv[1]); u=d["client"]["naive_uri"]; assert urllib.parse.unquote(u.split("#",1)[1]) == "Naive - Finland - main.example.org", u' "$output"

    run angum_api_dispatch offsite-backup-key show
    [ "$status" -eq 0 ]
    local k1
    k1=$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); assert d["ok"] and len(d["key"])>=20; print(d["key"])' "$output")
    run angum_api_dispatch offsite-backup-key rotate
    [ "$status" -eq 0 ]
    python3 -c 'import json,sys; d=json.loads(sys.argv[1]); assert d["ok"] and d["rotated"] and d["key"] != sys.argv[2]' "$output" "$k1"

    run angum_api_dispatch offsite-backup-set on
    [ "$status" -eq 0 ]
    [ -f "$OFFSITE_BKP_TMR" ] && grep -q 'OnCalendar=weekly' "$OFFSITE_BKP_TMR"
    run angum_api_dispatch offsite-backup-info
    [ "$status" -eq 0 ]
    python3 -c 'import json,sys; d=json.loads(sys.argv[1]); assert d["ok"] and d["enabled"] is True and d["has_key"] is True' "$output"
    run angum_api_dispatch offsite-backup-set off
    [ "$status" -eq 0 ]
    [ ! -f "$OFFSITE_BKP_TMR" ]

    python3 "$ANGUM_ROOT/py/angum/audit.py" --log "$AUDIT_LOG" --append --actor-id 222 --actor-role admin --actor-name "Admin" --action "client_delete" --target "bob" >/dev/null
    run angum_api_dispatch audit-log 10
    [ "$status" -eq 0 ]
    python3 -c 'import json,sys; d=json.loads(sys.argv[1]); assert d["ok"] and len(d["entries"])==1 and d["entries"][0]["action"]=="client_delete" and d["entries"][0]["target"]=="bob"' "$output"
}

@test "v4.10.1: unified deep healthcheck (no warnings, http.client E2E subs, hanging indent), targeted autofix API, lock-held post-update & watchdog v3 WARP reprobe" {
    # 1. Verify lock deadlock fix in angum.sh & transactional update markers in core.sh
    grep -q 'ANGUM_LOCK_HELD:-0' "$ANGUM_ROOT/angum.sh"
    grep -q 'ANGUM_LOCK_HELD=1' "$ANGUM_ROOT/lib/core.sh"
    grep -q 'angum_update_rollback' "$ANGUM_ROOT/lib/core.sh"
    grep -q 'watchdog_v3_warp_reprobe' "$ANGUM_ROOT/lib/watchdog.sh"
    grep -q 'check_warp_rtt_ms' "$ANGUM_ROOT/lib/watchdog.sh"
    grep -q 'reprobe-warp-auto' "$ANGUM_ROOT/lib/watchdog.sh"

    # 2. Verify live E2E subscription HTTP test succeeds against local mock HTTP server with ZERO warnings (-W error)!
    python3 - "$ANGUM_ROOT/py/angum/healthcheck.py" "$BATS_TEST_TMPDIR" << 'PY_HC_V4101'
import base64, http.server, importlib.util, json, os, subprocess, sys, threading

hc_py, tmpd = sys.argv[1:3]
spec = importlib.util.spec_from_file_location("hc", hc_py)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

tok = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
sub_b64 = base64.b64encode(b"naive+https://a:p@main.example.org:443#Naive%20-%20Finland\n").decode()

class MockNginx(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        ua = self.headers.get("User-Agent", "")
        if self.path == f"/s/{tok}/status.json":
            body = json.dumps({"status": "active", "paused": False}).encode()
            self.send_response(200); self.send_header("Content-Type", "application/json"); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
        elif self.path.startswith(f"/s/{tok}/open/") or ("Mozilla" in ua and self.path == f"/s/{tok}"):
            body = b"<html>OK</html>"
            self.send_response(200); self.send_header("Content-Type", "text/html"); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
        elif self.path == f"/s/{tok}":
            body = sub_b64.encode()
            self.send_response(200); self.send_header("routing", "happ://routing/onadd/abc"); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)
        else:
            self.send_response(404); self.end_headers()

srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), MockNginx)
port = srv.server_address[1]
threading.Thread(target=srv.serve_forever, daemon=True).start()
try:
    sdir = os.path.join(tmpd, "subs_hc")
    os.makedirs(os.path.join(sdir, tok), exist_ok=True)
    with open(os.path.join(sdir, tok, "sub.txt"), "w") as f: f.write(sub_b64)
    inc_p = os.path.join(tmpd, "subs.inc")
    with open(inc_p, "w") as f: f.write("limit_req zone=angum_subs burst=20 nodelay;\n")
    meta_p = os.path.join(tmpd, "meta.json")
    with open(meta_p, "w") as f:
        json.dump({"clients": {"alice": {"sub_token": tok}, "paused_cli": {"sub_token": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}}}, f)
    set_p = os.path.join(tmpd, "set.conf")
    with open(set_p, "w") as f: f.write('NAIVE_DOMAIN="main.example.org"\nNAIVE_PORT="443"\n')
    nv_u = os.path.join(tmpd, "nv_u.conf")
    with open(nv_u, "w") as f: f.write("alice:Pass123\n#PAUSED#paused_cli:Pass456\n")

    env = dict(os.environ)
    env.update({
        "ANGUM_WORKDIR": tmpd,
        "ANGUM_SETTINGS": set_p,
        "ANGUM_CLIENT_META": meta_p,
        "ANGUM_NAIVE_USERS": nv_u,
        "ANGUM_SUBS_DIR": sdir,
        "ANGUM_NGINX_SUBS_INC": inc_p,
        "ANGUM_SUBS_HTTP_PORT": str(port),
    })
    p = subprocess.run(["python3", "-W", "error", hc_py, "--mode", "deep", "--format", "json"], env=env, capture_output=True, text=True)
    assert p.returncode == 0, f"stderr={p.stderr}"
    assert "DeprecationWarning" not in p.stderr
    d = json.loads(p.stdout)
    subs_l = next(l for l in d["layers"] if l["id"] == "subs")
    e2e_c = next(c for c in subs_l["checks"] if c["id"] == "e2e_subs")
    assert e2e_c["status"] == "ok", f"E2E subs failed: {e2e_c}"
    assert isinstance(d.get("fix_plan"), list)

    # Verify hanging-indent text alignment: continuation line starts at exact column 10!
    txt = mod.format_text_report(d, color=False, width=58)
    for ln in txt.splitlines():
        if ln.startswith("  [OK]    ") or ln.startswith("  [WARN]  ") or ln.startswith("  [FAIL]  ") or ln.startswith("  [INFO]  "):
            assert len(ln[:10]) == 10 and ln[10] != " ", f"Bad tag width: {ln!r}"
        elif ln.startswith("          "):
            assert ln[10] != " ", f"Bad hanging indent: {ln!r}"
finally:
    srv.shutdown()
PY_HC_V4101

    # 3. Verify `angum api autofix seamless` returns clean JSON and applies seamless fixes
    systemctl() { return 0; }
    cat << 'SET' > "$SETTINGS_CONF"
NAIVE_DOMAIN="main.example.org"
NAIVE_PORT="443"
SET
    printf "alice:Pass123456\n" > "$NAIVE_USERS"
    chmod 644 "$NAIVE_USERS"
    printf ":443, main.example.org:443 {\n}\n" > "$NAIVE_CADDYFILE"
    printf "[Unit]\nDescription=Naive\n[Service]\nRestart=always\n" > "$NAIVE_SVC"
    reload_or_restart_naive() { return 0; }
    setup_ext_watchdog() { return 0; }
    setup_traffic_accounting() { return 0; }
    rebuild_client_subscriptions() { return 0; }

    run angum_api_dispatch autofix seamless
    [ "$status" -eq 0 ]
    python3 - "$output" "$NAIVE_CADDYFILE" "$NAIVE_SVC" "$NAIVE_USERS" << 'PY_AF_CHK'
import json, os, stat, sys
d = json.loads(sys.argv[1])
caddy_txt = open(sys.argv[2]).read()
svc_txt = open(sys.argv[3]).read()
nu_mode = stat.S_IMODE(os.stat(sys.argv[4]).st_mode)
assert d["ok"] is True and d["mode"] == "seamless"
assert isinstance(d.get("steps"), list) and isinstance(d.get("before"), dict) and isinstance(d.get("after"), dict)
step_ids = [s["id"] for s in d["steps"]]
assert "caddy_contract" in step_ids and "unit_naive" in step_ids and "perms" in step_ids
assert "grace_period 5s" in caddy_txt and "TimeoutStopSec=10" in svc_txt and "StartLimitIntervalSec=0" in svc_txt
assert nu_mode == 0o600, oct(nu_mode)
PY_AF_CHK
}

@test "v4.10.2 hotfix: Caddyfile has (angum_naive_route) + root TLS block + :443 catch-all for CONNECT, and healthcheck runs REAL E2E TLS CONNECT tunnel check" {
    # 1. Rebuild Caddyfile (both without CDN and with CDN) and verify snippet, root TLS block, :443 catch-all & .probe_auth
    cat << 'SET' > "$SETTINGS_CONF"
NAIVE_DOMAIN="vpn.example.org"
NAIVE_PORT="443"
XRAY_ENABLED="on"
XRAY_DOMAIN="api.example.org"
XRAY_PATH="/api/v2/sync-112233"
SET
    printf "alice:Pass123456\n" > "$NAIVE_USERS"
    touch "$XRAY_CONF"
    rebuild_naive_caddyfile

    [ -f "$NAIVE_DIR/.probe_auth" ]
    grep -q '^__angum_probe__:' "$NAIVE_DIR/.probe_auth"
    grep -q '^(angum_naive_route) {' "$NAIVE_CADDYFILE"
    grep -q 'basic_auth __angum_probe__ ' "$NAIVE_CADDYFILE"
    grep -q '^vpn\.example\.org:443 {' "$NAIVE_CADDYFILE"
    grep -q '^:443 {' "$NAIVE_CADDYFILE"
    ! grep -q '^:443, vpn\.example\.org:443' "$NAIVE_CADDYFILE"

    # 2. Test REAL E2E NaiveProxy TLS CONNECT check in healthcheck.py against a local TLS mock proxy:
    #    (a) Working NaiveProxy CONNECT -> HTTP 200 -> inner GET /generate_204 -> HTTP 204 => [OK]
    #    (b) Broken v4.10.1 behavior (CONNECT closes socket immediately) => [FAIL] + fix_id="caddy_contract"
    #    (c) Leaking 407 on unauth CONNECT => probe_resistance [FAIL]
    python3 - "$ANGUM_ROOT/py/angum/healthcheck.py" "$BATS_TEST_TMPDIR" "$NAIVE_CADDYFILE" "$NAIVE_USERS" "$NAIVE_DIR/.probe_auth" << 'PY_NV_E2E'
import base64, importlib.util, json, os, socket, ssl, subprocess, sys, threading

hc_py, tmpd, caddy_f, nv_u, probe_f = sys.argv[1:6]
spec = importlib.util.spec_from_file_location("hc", hc_py)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

# Generate self-signed cert for local TLS server test
cert_p = os.path.join(tmpd, "srv.crt")
key_p = os.path.join(tmpd, "srv.key")
subprocess.run([
    "openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
    "-keyout", key_p, "-out", cert_p, "-days", "2", "-subj", "/CN=vpn.example.org"
], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

p_user, p_pass = open(probe_f).read().strip().split(":", 1)
expected_auth = "Basic " + base64.b64encode(f"{p_user}:{p_pass}".encode()).decode()

mode_box = ["ok"]  # "ok" | "broken_close" | "leak_407"

srv_ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
srv_ctx.load_cert_chain(cert_p, key_p)

lsock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
lsock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
lsock.bind(("127.0.0.1", 0))
lsock.listen(16)
port = lsock.getsockname()[1]
stop_ev = threading.Event()

def serve():
    lsock.settimeout(0.2)
    while not stop_ev.is_set():
        try:
            c, _ = lsock.accept()
        except socket.timeout:
            continue
        except OSError:
            break
        try:
            with srv_ctx.wrap_socket(c, server_side=True) as tls_c:
                tls_c.settimeout(2.0)
                data = tls_c.recv(4096).decode("iso-8859-1", errors="ignore")
                has_auth = expected_auth in data
                m = mode_box[0]
                if not has_auth:
                    if m == "leak_407":
                        tls_c.sendall(b"HTTP/1.1 407 Proxy Authentication Required\r\nProxy-Authenticate: Basic\r\nContent-Length: 0\r\n\r\n")
                    else:
                        tls_c.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\ndecoy")
                else:
                    if m == "broken_close":
                        # Simulates v4.10.1 missing :443 catch-all: empty 200 + immediate close!
                        tls_c.sendall(b"HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
                    else:
                        tls_c.sendall(b"HTTP/1.1 200 Connection Established\r\n\r\n")
                        inner = tls_c.recv(4096)
                        if b"GET /generate_204" in inner:
                            tls_c.sendall(b"HTTP/1.1 204 No Content\r\n\r\n")
        except Exception:
            pass

th = threading.Thread(target=serve, daemon=True)
th.start()
try:
    # (a) Working CONNECT tunnel -> OK
    ok1, ms1, det1 = mod._probe_naive_connect_e2e("vpn.example.org", port, p_user, p_pass)
    assert ok1 is True and ms1 >= 0 and "HTTP 204" in det1, (ok1, ms1, det1)
    pr1, _ = mod._probe_naive_unauth_resistance("vpn.example.org", port)
    assert pr1 is True

    # (b) Broken v4.10.1 (CONNECT closes immediately) -> FAIL!
    mode_box[0] = "broken_close"
    ok2, _, det2 = mod._probe_naive_connect_e2e("vpn.example.org", port, p_user, p_pass)
    assert ok2 is False and "forward_proxy" in det2, (ok2, det2)

    # (c) Leaking 407 on unauth CONNECT -> probe_resistance FAIL!
    mode_box[0] = "leak_407"
    pr3, det3 = mod._probe_naive_unauth_resistance("vpn.example.org", port)
    assert pr3 is False and "407" in det3, (pr3, det3)

    # (d) Full run_healthcheck() integration with ANGUM_NAIVE_E2E_PORT
    mode_box[0] = "ok"
    set_p = os.path.join(tmpd, "s_e2e.conf")
    with open(set_p, "w") as f: f.write('NAIVE_DOMAIN="vpn.example.org"\nNAIVE_PORT="443"\n')
    env = dict(os.environ)
    env.update({
        "ANGUM_WORKDIR": tmpd,
        "ANGUM_SETTINGS": set_p,
        "ANGUM_NAIVE_CADDYFILE": caddy_f,
        "ANGUM_NAIVE_USERS": nv_u,
        "ANGUM_NAIVE_E2E_PORT": str(port),
    })
    p = subprocess.run(["python3", "-W", "error", hc_py, "--mode", "deep", "--format", "json"], env=env, capture_output=True, text=True)
    assert p.returncode == 0, p.stderr
    d = json.loads(p.stdout)
    proto_l = next(l for l in d["layers"] if l["id"] == "protocols")
    c_nv = next(c for c in proto_l["checks"] if c["id"] == "e2e_naive_connect")
    assert c_nv["status"] == "ok", c_nv

    # And when broken_close -> full healthcheck catches FAIL + puts caddy_contract in fix_plan!
    mode_box[0] = "broken_close"
    p2 = subprocess.run(["python3", "-W", "error", hc_py, "--mode", "deep", "--format", "json"], env=env, capture_output=True, text=True)
    d2 = json.loads(p2.stdout)
    proto_l2 = next(l for l in d2["layers"] if l["id"] == "protocols")
    c_nv2 = next(c for c in proto_l2["checks"] if c["id"] == "e2e_naive_connect")
    assert c_nv2["status"] == "fail" and c_nv2["fix_id"] == "caddy_contract", c_nv2
    assert any(x["id"] == "caddy_contract" for x in d2["fix_plan"])
finally:
    stop_ev.set()
    lsock.close()
    th.join(timeout=2)
PY_NV_E2E
}

@test "v4.10.3: Xray trustedXForwardedFor=['X-Real-IP'] (no blackhole), traffic_flush IP:0 parser fix & Caddy runtime TLS auto-renewal check via Admin Unix socket" {
    # 1. Xray config has trustedXForwardedFor=["X-Real-IP"] and NO deprecated blackhole outbound
    cat << 'SET' > "$SETTINGS_CONF"
NAIVE_DOMAIN="main.example.org"
NAIVE_PORT="443"
XRAY_ENABLED="on"
XRAY_DOMAIN="api.example.org"
XRAY_PATH="/api/v2/sync-112233"
SET
    printf "Pixel:Pass123456\n" > "$NAIVE_USERS"
    touch "$XRAY_CONF"
    rebuild_xray_config
    python3 - "$XRAY_CONF" << 'PY_XR_4103'
import json, sys
cfg = json.load(open(sys.argv[1], encoding="utf-8"))
for inb in cfg["inbounds"]:
    if inb.get("protocol") == "vless":
        assert inb["streamSettings"]["sockopt"]["trustedXForwardedFor"] == ["X-Real-IP"]
assert not any(ob.get("protocol") == "blackhole" for ob in cfg["outbounds"]), "Deprecated blackhole still present!"
PY_XR_4103

    # 2. Verify Xray access-log parser in lib/clients.sh extracts clean public IP from `from 81.201.17.180:0` and `[2606:4700:4700::1111]:0`
    python3 - "$ANGUM_ROOT/lib/clients.sh" << 'PY_RE_4103'
import ipaddress, re, sys
src = open(sys.argv[1], encoding="utf-8").read()
m_pat = re.search(r'm_ac = re\.search\(r"([^"]+)"', src)
assert m_pat, "Regex not found in lib/clients.sh"
pat = m_pat.group(1)
samples = [
    ("2026/12/31 14:43:19.303664 from 81.201.17.180:0 accepted tcp:142.251.154.119:443 [vless-xhttp-direct -> singbox-out] email: Pixel", "81.201.17.180", "Pixel"),
    ("2026/12/31 14:43:19.303664 from tcp:91.198.174.192:54321 accepted tcp:1.1.1.1:443 [vless-xhttp-direct -> singbox-out] email: Bob", "91.198.174.192", "Bob"),
    ("2026/12/31 14:43:19.303664 from [2606:4700:4700::1111]:0 accepted tcp:1.1.1.1:443 [vless-xhttp-direct -> singbox-out] email: Alice", "2606:4700:4700::1111", "Alice"),
]
for ln, want_ip, want_u in samples:
    m = re.search(pat, ln)
    assert m, f"No match for: {ln}"
    raw_ip, u = m.group(2), m.group(3)
    ip_s = raw_ip.strip()
    if ip_s.startswith("["):
        ip_s = ip_s.split("]", 1)[0].lstrip("[")
    elif ip_s.count(":") == 1 and "." in ip_s:
        ip_s = ip_s.split(":", 1)[0]
    assert str(ipaddress.ip_address(ip_s)) == want_ip and u == want_u, (raw_ip, ip_s, u)
PY_RE_4103

    # 3. Verify Caddy runtime TLS auto-renewal check via local Unix domain socket mock (/config/apps/http)
    python3 - "$ANGUM_ROOT/py/angum/healthcheck.py" "$BATS_TEST_TMPDIR" "$SETTINGS_CONF" "$XRAY_CONF" << 'PY_TLS_RT'
import json, os, socket, subprocess, sys, threading

hc_py, tmpd, set_p, xr_p = sys.argv[1:5]
caddy_f = os.path.join(tmpd, "Caddyfile_rt")
with open(caddy_f, "w") as f:
    f.write("{\n    grace_period 5s\n}\n(angum_naive_route) {\n    route {\n        forward_proxy {\n        }\n    }\n}\nmain.example.org:443 {\n    import angum_naive_route\n}\n:443 {\n    import angum_naive_route\n}\napi.example.org:443 {\n}\n")

sock_p = os.path.join(tmpd, "caddy_admin.sock")
resp_cfg = [
    {"servers": {"srv0": {"listen": [":443"], "routes": [{"match": [{"host": ["main.example.org"]}]}, {"match": [{"host": ["api.example.org"]}]}]}}}
]

srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
srv.bind(sock_p)
srv.listen(8)
stop_ev = threading.Event()

def serve():
    srv.settimeout(0.2)
    while not stop_ev.is_set():
        try:
            c, _ = srv.accept()
        except socket.timeout:
            continue
        except OSError:
            break
        try:
            c.recv(4096)
            body = json.dumps(resp_cfg[0]).encode("utf-8")
            c.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: " + str(len(body)).encode() + b"\r\n\r\n" + body)
        finally:
            c.close()

th = threading.Thread(target=serve, daemon=True)
th.start()
try:
    env = dict(os.environ)
    env.update({
        "ANGUM_WORKDIR": tmpd,
        "ANGUM_SETTINGS": set_p,
        "ANGUM_NAIVE_CADDYFILE": caddy_f,
        "ANGUM_NAIVE_ADMIN_SOCK": sock_p,
        "ANGUM_XRAY_CONF": xr_p,
    })
    # (a) Both domains present -> caddy_tls_runtime = ok & xray_tff = ok
    p1 = subprocess.run(["python3", "-W", "error", hc_py, "--mode", "quick", "--format", "json"], env=env, capture_output=True, text=True)
    assert p1.returncode == 0, p1.stderr
    d1 = json.loads(p1.stdout)
    chks1 = {c["id"]: c for c in next(l for l in d1["layers"] if l["id"] == "configs")["checks"]}
    assert chks1["caddy_tls_runtime"]["status"] == "ok", chks1["caddy_tls_runtime"]
    assert chks1["xray_tff"]["status"] == "ok", chks1["xray_tff"]

    # (b) Root domain missing from live Caddy config -> caddy_tls_runtime = fail + fix_id="caddy_contract"
    resp_cfg[0] = {"servers": {"srv0": {"listen": [":443"], "routes": [{"match": [{"host": ["api.example.org"]}]}]}}}
    p2 = subprocess.run(["python3", "-W", "error", hc_py, "--mode", "quick", "--format", "json"], env=env, capture_output=True, text=True)
    assert p2.returncode == 0, p2.stderr
    d2 = json.loads(p2.stdout)
    chks2 = {c["id"]: c for c in next(l for l in d2["layers"] if l["id"] == "configs")["checks"]}
    assert chks2["caddy_tls_runtime"]["status"] == "fail" and chks2["caddy_tls_runtime"]["fix_id"] == "caddy_contract"
    assert "main.example.org" in chks2["caddy_tls_runtime"]["detail"]

    # (c) Old trustedXForwardedFor=["127.0.0.1", "::1"] -> xray_tff = warn!
    xc = json.load(open(xr_p))
    for i in xc["inbounds"]:
        if i.get("protocol") == "vless":
            i["streamSettings"]["sockopt"]["trustedXForwardedFor"] = ["127.0.0.1", "::1"]
    json.dump(xc, open(xr_p, "w"))
    p3 = subprocess.run(["python3", "-W", "error", hc_py, "--mode", "quick", "--format", "json"], env=env, capture_output=True, text=True)
    d3 = json.loads(p3.stdout)
    chks3 = {c["id"]: c for c in next(l for l in d3["layers"] if l["id"] == "configs")["checks"]}
    assert chks3["xray_tff"]["status"] == "warn" and "X-Real-IP" in chks3["xray_tff"]["detail"]
finally:
    stop_ev.set()
    srv.close()
    th.join(timeout=2)
PY_TLS_RT
}

@test "v4.10.4: NaiveProxy GOPROXY fallback & IP-tracking check, health cache in api status, WARP message logging & TUI/Xray cleanups" {
    # 1. Verify lib/naive.sh has GOPROXY pipe fallback, touchIP in statsConn, probe exclusion & _naive_bin_has_ip_tracking
    grep -q 'https://proxy.golang.org|https://goproxy.io|direct' "$ANGUM_ROOT/lib/naive.sh"
    grep -q 'user == "__angum_probe__"' "$ANGUM_ROOT/lib/naive.sh"
    grep -q 'sc.us.touchIP(sc.remoteIP, now)' "$ANGUM_ROOT/lib/naive.sh"
    grep -q '_naive_bin_has_ip_tracking' "$ANGUM_ROOT/lib/updates.sh"

    # 2. Verify healthcheck detects old angum-naive binary without touchIP (warn + naive_rebuild) vs new binary (ok)
    #    AND writes health cache consumed by `angum api status`
    cat << 'SET' > "$SETTINGS_CONF"
NAIVE_DOMAIN="nv.example.org"
NAIVE_PORT="443"
XRAY_ENABLED="on"
XRAY_DOMAIN="xr.example.org"
XRAY_PATH="/api/v2/sync-112233"
SET
    touch "$NAIVE_CADDYFILE"
    local old_bin="$BATS_TEST_TMPDIR/angum-naive-old"
    local new_bin="$BATS_TEST_TMPDIR/angum-naive-new"
    local hc_cache="$BATS_TEST_TMPDIR/health.cache.json"
    printf '#!/bin/sh\necho old_caddy\n' > "$old_bin" && chmod +x "$old_bin"
    printf '#!/bin/sh\n# touchIP recentIPs\necho new_caddy\n' > "$new_bin" && chmod +x "$new_bin"

    python3 - "$ANGUM_ROOT/py/angum/healthcheck.py" "$BATS_TEST_TMPDIR" "$SETTINGS_CONF" "$NAIVE_CADDYFILE" "$old_bin" "$new_bin" "$hc_cache" << 'PY_4104_HC'
import json, os, subprocess, sys
hc_py, tmpd, set_p, cad_p, old_b, new_b, hc_c = sys.argv[1:8]
env = dict(os.environ)
env.update({"ANGUM_WORKDIR": tmpd, "ANGUM_SETTINGS": set_p, "ANGUM_NAIVE_CADDYFILE": cad_p, "ANGUM_NAIVE_BIN": old_b, "ANGUM_HEALTH_CACHE": hc_c})
p1 = subprocess.run(["python3", "-W", "error", hc_py, "--mode", "quick", "--format", "json"], env=env, capture_output=True, text=True)
assert p1.returncode == 0, p1.stderr
d1 = json.loads(p1.stdout)
proto1 = {c["id"]: c for c in next(l for l in d1["layers"] if l["id"] == "protocols")["checks"]}
assert proto1["naive_ip_tracking"]["status"] == "warn" and proto1["naive_ip_tracking"]["fix_id"] == "naive_rebuild", proto1["naive_ip_tracking"]
assert os.path.isfile(hc_c)
cache1 = json.load(open(hc_c))
assert cache1["protocols"]["naive"]["status"] in ("warn", "fail"), cache1

env["ANGUM_NAIVE_BIN"] = new_b
p2 = subprocess.run(["python3", "-W", "error", hc_py, "--mode", "quick", "--format", "json"], env=env, capture_output=True, text=True)
assert p2.returncode == 0, p2.stderr
d2 = json.loads(p2.stdout)
proto2 = {c["id"]: c for c in next(l for l in d2["layers"] if l["id"] == "protocols")["checks"]}
assert proto2["naive_ip_tracking"]["status"] == "ok", proto2["naive_ip_tracking"]
PY_4104_HC

    # 3. Verify `angum api status` surfaces cached protocol health (fail/warn) when service is active
    export ANGUM_HEALTH_CACHE="$hc_cache"
    python3 -c 'import json,sys,time; json.dump({"ts":int(time.time()),"score":85,"protocols":{"naive":{"status":"fail","note":"E2E NaiveProxy (CONNECT)"},"awg":{"status":"ok","note":""},"xray":{"status":"ok","note":""},"openflux":{"status":"ok","note":""}}}, open(sys.argv[1],"w"))' "$hc_cache"
    systemctl() { return 0; }
    get_real_exit_ip() { echo "1.2.3.4"; }
    get_secondary_exit_ip() { echo ""; }
    get_naive_cert_status() { echo "ok|60d"; }
    run angum_api_dispatch status
    [ "$status" -eq 0 ]
    python3 - "$output" << 'PY_4104_ST'
import json, sys
d = json.loads(sys.argv[1])
nv = d["protocols"]["naive"]
assert nv["active"] is True and nv["health"] == "fail" and "CONNECT" in nv["health_note"], nv
PY_4104_ST

    # 4. Verify `lib/xray.sh` removed CDN guide and added confirmation prompt for path rotation
    ! grep -q "Памятка настройки Yandex" "$ANGUM_ROOT/lib/xray.sh"
    grep -q "Продолжить ротацию путей" "$ANGUM_ROOT/lib/xray.sh"
    # Verify `lib/awg.sh` removed DNS line from AWG server menu
    ! grep -q 'Клиентские DNS:' "$ANGUM_ROOT/lib/awg.sh"
}

@test "v4.10.5: traffic_flush m_clients fix, sing-box UDP on psiphon+warp, watchdog v4 separate lock & interval API, Xray fp & cert expiry" {
    # 1. traffic_flush.sh must NOT reference undefined meta_clients and must carry v6 marker
    ! grep -q 'meta_clients' "$ANGUM_ROOT/lib/clients.sh"
    grep -q 'traffic_flush_v6_portal_fix' "$ANGUM_ROOT/lib/clients.sh"

    # 2. sing-box UDP route for main=[psiphon,warp] must route UDP via warp-out (not psiphon-out!)
    cat << 'SET' > "$SETTINGS_CONF"
SB_MAIN_POOL="psiphon,warp"
SB_SITES_POOL=""
WARP_ENABLED="on"
CLIENT_DNS="1.1.1.1, 1.0.0.1"
XRAY_ENABLED="on"
XRAY_DOMAIN="xr.example.org"
XRAY_PATH="/api/v2/sync-aabbcc"
XRAY_MODE="packet-up"
XRAY_XMUX="on"
XRAY_FP="firefox"
WATCHDOG_INTERVAL_MIN="5"
SET
    cat << 'WJSON' > "$WARP_CONF"
{"private_key":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=","peer_public_key":"BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=","address_v4":"172.16.0.2/32","endpoint_ip":"162.159.192.1","endpoint_port":2408,"reserved":[1,2,3]}
WJSON
    _get_active_tunnels() { echo "0|1|1|0|0"; }
    generate_singbox_config
    python3 - "$SINGBOX_CONF" << 'PY_UDP_4105'
import json, sys
cfg = json.load(open(sys.argv[1], encoding="utf-8"))
rules = cfg["route"]["rules"]
udp_rules = [r for r in rules if r.get("network") == ["udp"]]
assert any(r.get("outbound") == "warp-out" for r in udp_rules), udp_rules
PY_UDP_4105

    # 3. Watchdog v4 uses separate lock, sliding warp window, and configurable interval
    grep -q 'watchdog_v4_sliding_warp' "$ANGUM_ROOT/lib/watchdog.sh"
    grep -q 'WD_LOCK_FILE="/run/angum-watchdog.lock"' "$ANGUM_ROOT/lib/watchdog.sh"
    grep -q 'warp_window' "$ANGUM_ROOT/lib/watchdog.sh"
    grep -q 'watchdog_menu()' "$ANGUM_ROOT/lib/watchdog.sh"
    ! grep -q 'Watchdog туннелей' "$ANGUM_ROOT/lib/singbox.sh"

    systemctl() { return 0; }
    journalctl() { echo "Jan 01 12:00:00 vps angum-watchdog[1]: test event"; }
    run angum_api_dispatch watchdog-info
    [ "$status" -eq 0 ]
    python3 - "$output" << 'PY_WD_API'
import json, sys
d = json.loads(sys.argv[1])
assert d["ok"] is True and d["interval_min"] == 5 and d["notifications_always_on"] is True, d
PY_WD_API

    # 4. Xray fp API & URI generation + subs.py --xray-fp
    touch "$XRAY_CONF" "$NAIVE_CADDYFILE"
    rebuild_client_subscriptions() { return 0; }
    get_naive_cert_status() { echo "ok|75 дн."; }
    run angum_api_dispatch xray-fp "safari"
    [ "$status" -eq 0 ]
    python3 - "$output" << 'PY_XR_FP'
import json, sys
d = json.loads(sys.argv[1])
assert d["ok"] is True and d["fp"] == "safari" and "75" in d["cert_direct_msg"], d
PY_XR_FP
    uri=$(_xray_build_client_uri "alice" "11111111-2222-4333-8444-555555555555" "xr.example.org" "443" "/api/v2/sync-1" "packet-up" "on" "direct" "LV" "safari")
    [[ "$uri" == *"fp=safari"* ]]
    python3 - "$ANGUM_ROOT/py/angum/subs.py" << 'PY_SUB_FP'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("subs", sys.argv[1])
m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
u = m.make_xray_vless_uri("alice", "11111111-2222-4333-8444-555555555555", "xr.example.org", 443, "/p", fp="firefox")
assert "fp=firefox" in u, u
PY_SUB_FP
}

@test "v4.10.6: traffic_flush v7 defines paused_clients, watchdog v5 probes external gstatic, singbox rejects 198.18.0.0/15, and --post-update syncs singbox" {
    grep -q 'traffic_flush_v7_paused_fix' "$ANGUM_ROOT/lib/clients.sh"
    grep -q 'paused_clients = awg_paused_set' "$ANGUM_ROOT/lib/clients.sh"
    grep -q 'watchdog_v5_ext_warp' "$ANGUM_ROOT/lib/watchdog.sh"
    grep -q 'https://www.gstatic.com/generate_204' "$ANGUM_ROOT/lib/watchdog.sh"
    grep -q '"198.18.0.0/15"' "$ANGUM_ROOT/lib/singbox.sh"
    grep -q 'watchdog_v6_full_guard' "$ANGUM_ROOT/lib/cli.sh"
    grep -q 'singbox.json обновлён (diff + check)' "$ANGUM_ROOT/lib/cli.sh"

    local sb_tmp="$BATS_TEST_TMPDIR/sb-4106.json"
    generate_singbox_config "$sb_tmp"
    python3 - "$sb_tmp" << 'PY_SB_4106'
import json, sys
cfg = json.load(open(sys.argv[1]))
rules = cfg["route"]["rules"]
assert any(r.get("action") == "reject" and "198.18.0.0/15" in (r.get("ip_cidr") or []) for r in rules), rules[:6]
PY_SB_4106
}

@test "v4.10.7: simulation fixes — no max_size on @xray_direct, CDN CF-Connecting-IP, TCP-only UDP reject, IPv6/CGNAT reject, dns-warp, OpenFlux dns-direct, XRAY_FP in client-info, IPv4-mapped regex, Watchdog v6 AWG/Bot & mangle MSS" {
    # 1. Caddyfile: no request_body max_size on @xray_direct, @naive_connect present, max_size kept on CDN
    cat << 'SET' > "$SETTINGS_CONF"
NAIVE_DOMAIN="angum.top"
NAIVE_PORT="443"
XRAY_DOMAIN="a.angum.top"
XRAY_PATH="/api/v2/x1"
XRAY_CDN_DOMAIN="cdn.angum.top"
XRAY_CDN_PATH="/api/v2/c1"
XRAY_ORIGIN_KEY="Key123"
XRAY_FP="firefox"
SERVER_COUNTRY="Latvia"
WARP_ENABLED="on"
SB_MAIN_POOL="psiphon,opera"
SB_SITES_POOL="opera"
SB_SITES_PRESETS="youtube"
OPENFLUX_ENABLED="on"
OPENFLUX_ROUTE_MODE="skuid"
OPENFLUX_TRANSPORT="yandex"
SET
    printf '{"schema":1,"clients":{"alice":{"sub_token":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","xray_uuid":"11111111-1111-1111-1111-111111111111"}}}\n' > "$CLIENT_META"
    printf "alice:Pass123456\n" > "$NAIVE_USERS"
    rebuild_xray_config
    rebuild_naive_caddyfile

    python3 - "$NAIVE_CADDYFILE" "$XRAY_CONF" << 'PY_4107_CX'
import json, re, sys
cf = open(sys.argv[1], encoding="utf-8").read()
xc = json.load(open(sys.argv[2], encoding="utf-8"))

assert not re.search(r"handle\s+@xray_direct\s*\{\s*request_body", cf, re.S), "max_size still on @xray_direct!"
assert cf.count("max_size 2MB") == 2, cf.count("max_size 2MB")
assert "@naive_connect" in cf and "method CONNECT" in cf

inbs = {i["tag"]: i for i in xc["inbounds"]}
assert inbs["vless-xhttp-direct"]["streamSettings"]["sockopt"]["trustedXForwardedFor"] == ["X-Real-IP"]
assert inbs["vless-xhttp-cdn"]["streamSettings"]["sockopt"]["trustedXForwardedFor"] == ["CF-Connecting-IP", "X-Real-IP"]
PY_4107_CX

    # 2. client-info API propagates XRAY_FP=firefox
    run angum_api_dispatch client-info "alice"
    [ "$status" -eq 0 ]
    python3 - "$output" << 'PY_4107_FP'
import json, sys
d = json.loads(sys.argv[1])
assert "fp=firefox" in d["client"]["xray_direct_uri"], d["client"]["xray_direct_uri"]
assert "fp=firefox" in d["client"]["xray_cdn_uri"], d["client"]["xray_cdn_uri"]
PY_4107_FP

    # 3. Watchdog v6, traffic_flush v8 & render_wg mangle_postrouting markers
    grep -q 'watchdog_v6_full_guard' "$ANGUM_ROOT/lib/watchdog.sh"
    grep -q 'awg-quick@wg0' "$ANGUM_ROOT/lib/watchdog.sh"
    grep -q 'angum-bot.service' "$ANGUM_ROOT/lib/watchdog.sh"
    grep -q 'traffic_flush_v8_ipv4mapped' "$ANGUM_ROOT/lib/clients.sh"
    grep -q 'ipv4_mapped' "$ANGUM_ROOT/lib/clients.sh"
    grep -q 'mangle_postrouting' "$ANGUM_ROOT/lib/tunnels.sh"
}

@test "v4.10.8: GOMEMLIMIT adaptive sizing, Xray policy timeouts/bufferSize, lock-free naive_stats, strict sites-domain-add & client-info" {
    [ "$(ANGUM_MOCK_RAM_MB=1024 _angum_go_memlimit singbox)" = "256MiB" ]
    [ "$(ANGUM_MOCK_RAM_MB=1024 _angum_go_memlimit naive)" = "128MiB" ]
    [ "$(ANGUM_MOCK_RAM_MB=2048 _angum_go_memlimit singbox)" = "384MiB" ]
    [ "$(ANGUM_MOCK_RAM_MB=4096 _angum_go_memlimit singbox)" = "512MiB" ]

    cat << 'SET' > "$SETTINGS_CONF"
NAIVE_DOMAIN="angum.top"
XRAY_DOMAIN="a.angum.top"
XRAY_PATH="/api/v2/x1"
SET
    printf '{"schema":1,"clients":{"alice":{"sub_token":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","xray_uuid":"11111111-1111-1111-1111-111111111111"}}}\n' > "$CLIENT_META"
    rebuild_xray_config
    python3 - "$XRAY_CONF" << 'PY_4108_XR'
import json, sys
p0 = json.load(open(sys.argv[1]))["policy"]["levels"]["0"]
assert p0["connIdle"] == 180 and p0["bufferSize"] == 4 and p0["handshake"] == 4, p0
PY_4108_XR

    run angum_api_dispatch sites-domain-add "bad domain.com"
    [ "$status" -ne 0 ]
    run angum_api_dispatch client-info ""
    [ "$status" -ne 0 ]

    grep -q 'var cachedNow atomic.Int64' "$ANGUM_ROOT/lib/naive.sh"
    grep -q 'len(us.ips) >= 64' "$ANGUM_ROOT/lib/naive.sh"
}
