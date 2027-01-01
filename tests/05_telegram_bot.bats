load test_helper

setup() {
    setup_angum_env
    export BOT_CONF="$BATS_TEST_TMPDIR/bot.json"
    export ANGUM_CLIENT_META="$CLIENT_META"
}

@test "tg_bot.py --pair requires valid 6-char code, rejects plain /start & bad codes, and Bash _bot_run_interactive_pairing returns 0" {
    python3 - "${ANGUM_ROOT}/angum.sh" "$BOT_CONF" "$BATS_TEST_TMPDIR" << 'PY_TEST_PAIR'
import http.server, json, os, re, subprocess, sys, threading

angum_sh, bot_conf, tmpdir = sys.argv[1:4]
sent_msgs = []
state = dict(pair_code="", sent_updates=False)

class MockTG(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass
    def do_POST(self):
        length = int(self.headers.get("Content-Length", 0))
        body = json.loads(self.rfile.read(length).decode("utf-8") or "{}")
        method = self.path.rsplit("/", 1)[-1]
        if method == "getMe":
            resp = {"ok": True, "result": {"id": 999, "is_bot": True, "username": "angum_test_bot"}}
        elif method == "deleteWebhook":
            resp = {"ok": True, "result": True}
        elif method == "sendMessage":
            sent_msgs.append(body)
            resp = {"ok": True, "result": {"message_id": len(sent_msgs)}}
        elif method == "getUpdates":
            if body.get("timeout", 0) == 0:
                resp = {"ok": True, "result": []}
            elif not state["sent_updates"] and state["pair_code"]:
                state["sent_updates"] = True
                resp = {
                    "ok": True,
                    "result": [
                        {
                            "update_id": 100,
                            "message": {
                                "chat": {"id": 777777, "type": "private"},
                                "from": {"id": 777777, "first_name": "WrongCode"},
                                "text": "/start BADCODE"
                            }
                        },
                        {
                            "update_id": 101,
                            "message": {
                                "chat": {"id": 888888, "type": "private"},
                                "from": {"id": 888888, "first_name": "BareStart"},
                                "text": "/start"
                            }
                        },
                        {
                            "update_id": 102,
                            "message": {
                                "chat": {"id": 219347995, "type": "private"},
                                "from": {"id": 219347995, "first_name": "Owner", "username": "owner_u"},
                                "text": f"/start {state['pair_code']}"
                            }
                        }
                    ]
                }
            else:
                resp = {"ok": True, "result": []}
        else:
            resp = {"ok": True, "result": {}}
        raw = json.dumps(resp).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), MockTG)
port = srv.server_address[1]
t = threading.Thread(target=srv.serve_forever, daemon=True)
t.start()

env = dict(os.environ, ANGUM_TESTING="1", ANGUM_TG_API_BASE=f"http://127.0.0.1:{port}", BOT_CONF=bot_conf)
bash_cmd = (
    f'source "{angum_sh}"; '
    f'BOT_CONF="{bot_conf}"; '
    f'systemctl() {{ return 1; }}; '
    f'_bot_run_interactive_pairing "12345:TEST_TOKEN_ABCDEF0123456789" "owner"'
)
proc = subprocess.Popen(
    ["bash", "-c", bash_cmd],
    stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env
)
out_lines = []
for ln in proc.stdout:
    out_lines.append(ln)
    clean_ln = re.sub(r"\x1b\[[0-9;]*m", "", ln)
    m = re.search(r"Одноразовый код:\s*([A-Z0-9]{6})", clean_ln)
    if m:
        state["pair_code"] = m.group(1)
proc.wait(timeout=20)
stderr_txt = proc.stderr.read()
srv.shutdown()

stdout_txt = "".join(out_lines)
assert proc.returncode == 0, f"Bash _bot_run_interactive_pairing failed! rc={proc.returncode}\nOUT={stdout_txt}\nERR={stderr_txt}"
assert "Пользователь подтверждён" in stdout_txt
assert "219347995" in stdout_txt
cfg = json.load(open(bot_conf, "r", encoding="utf-8"))
assert cfg["owner_id"] == 219347995
assert cfg["admins"] == [219347995]
assert 777777 not in cfg["admins"]
assert 888888 not in cfg["admins"]
assert any(m["chat_id"] == 219347995 and "Владельцем" in m["text"] for m in sent_msgs)
assert any(m["chat_id"] == 777777 and "ожидает подтверждения" in m["text"] for m in sent_msgs)
assert any(m["chat_id"] == 888888 and "ожидает подтверждения" in m["text"] for m in sent_msgs)
PY_TEST_PAIR
}

@test "multi-admin management: add/remove admins, protect owner, redeem invite link, enforce roles and client cabinet" {
    python3 - "${ANGUM_ROOT}/py/tg_bot.py" "$BOT_CONF" << 'PY_TEST_MULTI'
import importlib.util, json, os, subprocess, sys, time

bot_py, bot_conf = sys.argv[1], sys.argv[2]

assert subprocess.run([sys.executable, bot_py, "--add-admin", "111", "--name", "OwnerOne", "--config", bot_conf]).returncode == 0
assert subprocess.run([sys.executable, bot_py, "--add-admin", "222", "--name", "AdminTwo", "--config", bot_conf]).returncode == 0
assert subprocess.run([sys.executable, bot_py, "--remove-admin", "111", "--config", bot_conf], capture_output=True).returncode != 0
assert subprocess.run([sys.executable, bot_py, "--remove-admin", "222", "--config", bot_conf]).returncode == 0

spec = importlib.util.spec_from_file_location("tg_bot", bot_py)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

cfg = mod.load_bot_config(bot_conf)
cfg["token"] = "12345:DUMMY_TOKEN_0123456789012345"
cfg["bot_username"] = "angum_test_bot"
mod.save_bot_config(bot_conf, cfg)

bot = mod.AngumBot(bot_conf)
sent = []
bot.tg.send_message = lambda cid, txt, **kw: (sent.append((cid, txt, kw)), {"ok": True})[1]
bot.tg.edit_message = lambda cid, mid, txt, **kw: (sent.append((cid, txt, kw)), {"ok": True})[1]
bot.tg.answer_callback = lambda *a, **kw: {"ok": True}

ivan_rec = dict(
    name="ivan", paused=False, auto_paused_reason="", online=True, last_seen=int(time.time()),
    protocols=dict(awg=True, naive=True, openflux=False),
    limit_gb=100, expire_date="2027-01-01", tg_id="555", note="",
    sub_token="abc123", sub_url="https://test.org/s/abc123", portal_url="https://test.org/s/abc123/portal",
    awg_conf_path="", awg_vpn_uri="vpn://dummy", naive_uri="naive+https://ivan:pw@test.org:443?padding=true", openflux_uri="",
    traffic=dict(dl_bytes=1024, ul_bytes=512, total_bytes=1536),
)
mock_clients = dict(ivan=ivan_rec)

def fake_api(*args, **kw):
    if args[0] == "clients":
        return {"ok": True, "count": 1, "clients": list(mock_clients.values())}
    if args[0] == "client-info" and args[1] in mock_clients:
        return {"ok": True, "client": mock_clients[args[1]]}
    if args[0] == "client-set-meta":
        mock_clients[args[1]][args[2]] = args[3]
        return {"ok": True, "client": mock_clients[args[1]]}
    return {"ok": True}
bot.angum.api = fake_api

# 1. Owner generates admin invite link
bot.handle_callback({"id": "cb1", "from": {"id": 111}, "message": {"chat": {"id": 111}, "message_id": 1}, "data": "adm:inv"})
assert len(bot.cfg["invites"]) == 1
adm_tok = next(iter(bot.cfg["invites"].keys()))
assert adm_tok.startswith("adm_")

# 2. User 333 redeems invite link -> becomes admin and owner gets notified
bot.handle_message({"chat": {"id": 333, "type": "private"}, "from": {"id": 333, "first_name": "Anna", "username": "anna_adm"}, "text": f"/start {adm_tok}"})
assert 333 in bot.cfg["admins"]
assert not bot.is_owner(333)
assert bot.is_admin(333)
assert any(cid == 111 and "Новый администратор" in txt for cid, txt, _ in sent)

# 3. Secondary admin 333 cannot generate invites (Owner-only)
sent.clear()
bot.handle_callback({"id": "cb2", "from": {"id": 333}, "message": {"chat": {"id": 333}, "message_id": 2}, "data": "adm:inv"})
assert len(bot.cfg["invites"]) == 0

# 4. Bound client 555 gets personal cabinet
sent.clear()
bot.handle_message({"chat": {"id": 555, "type": "private"}, "from": {"id": 555, "first_name": "Ivan"}, "text": "/start"})
assert any(cid == 555 and "ivan" in txt for cid, txt, _ in sent)

# 5. Unbound stranger 999 gets access denied
sent.clear()
bot.handle_message({"chat": {"id": 999, "type": "private"}, "from": {"id": 999, "first_name": "Hacker"}, "text": "/start"})
assert any(cid == 999 and "Доступ запрещён" in txt for cid, txt, _ in sent)
PY_TEST_MULTI
}

@test "tg_bot.py --notify delivers quota alert only to owner (with Delete button) and to affected bound client" {
    python3 - "${ANGUM_ROOT}/py/tg_bot.py" "$BOT_CONF" "$CLIENT_META" << 'PY_TEST_NOTIFY'
import http.server, json, os, subprocess, sys, threading

bot_py, bot_conf, meta_path = sys.argv[1:4]
with open(bot_conf, "w", encoding="utf-8") as f:
    json.dump(dict(
        schema=1, token="12345:NOTIFY_TOKEN_01234567890123",
        bot_username="angum_test_bot", owner_id=111, admins=[111, 222],
        admin_meta={}, notifications=True, invites={},
    ), f)
with open(meta_path, "w", encoding="utf-8") as f:
    json.dump({"schema": 1, "clients": {"ivan": {"tg_id": "555"}}}, f)

delivered = []
class MockTG(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))).decode("utf-8"))
        delivered.append(body)
        raw = json.dumps({"ok": True, "result": {"message_id": 1}}).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), MockTG)
t = threading.Thread(target=srv.serve_forever, daemon=True)
t.start()

env = dict(os.environ, ANGUM_TG_API_BASE=f"http://127.0.0.1:{srv.server_address[1]}", ANGUM_CLIENT_META=meta_path)
ev = json.dumps({"event": "client_auto_paused", "target": "ivan", "detail": "quota"})
r = subprocess.run([sys.executable, bot_py, "--notify", ev, "--config", bot_conf], env=env, capture_output=True, text=True)
srv.shutdown()

assert r.returncode == 0, r.stderr
ids = sorted(m["chat_id"] for m in delivered)
assert ids == [111, 555], f"Expected owner 111 + client 555 only (not regular admin 222), got {ids}"
assert any(b.get("callback_data") == "ep:del" for r in delivered[0]["reply_markup"]["inline_keyboard"] for b in r)
PY_TEST_NOTIFY
}

@test "v4.9.8+ bot: role ACLs, header without decoy status, OpenFlux status, ephemeral QR cleanup, ANSI strip, and routing constructor with engineering" {
    python3 - "${ANGUM_ROOT}/py/tg_bot.py" "$BOT_CONF" << 'PY_TEST_V485'
import importlib.util, json, sys, time

bot_py, bot_conf = sys.argv[1], sys.argv[2]
spec = importlib.util.spec_from_file_location("tg_bot", bot_py)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

# Test ANSI stripping
assert mod.strip_ansi("\x1b[0;31mОшибка: Angum занят\x1b[0m") == "Ошибка: Angum занят"
assert mod.strip_ansi(r"\033[0;32mВалиден до 05.03.2027\033[0m") == "Валиден до 05.03.2027"
assert mod.strip_ansi("[0;31mОшибка[0m") == "Ошибка"

cfg = dict(
    schema=1, token="12345:TEST_TOKEN_V485_0123456789",
    bot_username="angum_test_bot", owner_id=111, admins=[111, 222],
    admin_meta={"111": {"name": "Owner", "role": "owner"}, "222": {"name": "Admin", "role": "admin"}},
    notifications=True, invites={},
)
mod.save_bot_config(bot_conf, cfg)

bot = mod.AngumBot(bot_conf)
sent = []
edited = []
deleted = []
alerts = []
msg_counter = [10]

def fake_send(cid, txt, **kw):
    msg_counter[0] += 1
    mid = msg_counter[0]
    sent.append((cid, mid, txt, kw))
    return {"ok": True, "result": {"message_id": mid}}

def fake_edit(cid, mid, txt, **kw):
    edited.append((cid, mid, txt, kw))
    return {"ok": True, "result": {"message_id": mid}}

def fake_del(cid, mid):
    deleted.append((cid, mid))
    return {"ok": True, "result": True}

def fake_ans(cb_id, text="", show_alert=False):
    alerts.append((cb_id, text, show_alert))
    return {"ok": True}

def fake_photo(cid, png, **kw):
    msg_counter[0] += 1
    mid = msg_counter[0]
    sent.append((cid, mid, "PHOTO:" + kw.get("caption", ""), kw))
    return {"ok": True, "result": {"message_id": mid}}

bot.tg.send_message = fake_send
bot.tg.edit_message = fake_edit
bot.tg.delete_message = fake_del
bot.tg.answer_callback = fake_ans
bot.tg.send_photo_bytes = fake_photo
bot.angum.make_qr_png = lambda payload: b"\x89PNG\r\n\x1a\nMOCK"

applied_pools = []
def fake_api(*args, **kw):
    cmd = args[0]
    if cmd == "status":
        return dict(
            ok=True, version="v4.9.8", hostname="vps", uptime_sec=100, reboot_required=False, disk_free_mb=10000,
            exit_ip="185.107.56.152 (NL | WG1: proton)", sites_exit_ip="45.134.12.88 (DE | Opera)",
            clients_unique_total=5,
            traffic_month=dict(dl_bytes=1048576, ul_bytes=524288, total_bytes=1572864),
            protocols=dict(
                awg=dict(installed=True, active=True, clients_total=5),
                naive=dict(installed=True, active=True, decoy_active=True, clients_total=5),
                openflux=dict(installed=True, enabled=True, running_channels=2, clients_total=5),
                singbox=dict(active=True, main_pool=["wg1"], sites_pool=["opera"]),
            ),
        )
    if cmd == "client-info":
        return dict(ok=True, client=dict(
            name="ivan", paused=False, auto_paused_reason="", online=True, last_seen=int(time.time()),
            protocols=dict(awg=True, naive=True, openflux=False), limit_gb=0, expire_date="", tg_id="", note="",
            sub_token="tok1", sub_url="https://angum.top/s/tok1", portal_url="https://angum.top/s/tok1/portal",
            awg_conf_path="", awg_vpn_uri="vpn://abc", naive_uri="naive+https://ivan:pw@angum.top:443?padding=true", openflux_uri="",
            traffic=dict(dl_bytes=0, ul_bytes=0, total_bytes=0),
        ))
    if cmd == "routing-status":
        return dict(
            ok=True, main_pool=["wg1"], sites_pool=["opera"], winner_main="wg1", winner_sites="opera",
            exit_ip="185.107.56.152 (NL)", sites_exit_ip="45.134.12.88 (DE)",
            sites_presets_count=7, sites_custom_count=2, wg_saved_configs=["proton"],
            tunnels=dict(
                opera=dict(active=True, country="EU", ping_ms=48, traffic="10 MiB"),
                psiphon=dict(active=False, country="CZ", ping_ms=0, traffic="0 B"),
                warp=dict(active=False, ping_ms=0, traffic="0 B"),
                wg1=dict(active=True, profile="proton", ping_ms=31, traffic="50 MiB"),
                wg2=dict(active=False, profile="", ping_ms=0, traffic="0 B"),
            ),
        )
    if cmd == "routing-set":
        applied_pools.append((args[1], args[2]))
        d = fake_api("routing-status")
        d["main_pool"] = [x for x in args[1].split(",") if x]
        d["sites_pool"] = [x for x in args[2].split(",") if x]
        return d
    if cmd == "sb-eng-info":
        return dict(
            ok=True, singbox_version="v1.11.4", urltest_interval="60s", urltest_tolerance=100,
            tun_stack="system", client_dns="1.1.1.1, 1.0.0.1", torrent_block=True,
            watchdog_active=True, geo_autoupdate_active=True, srs_count=14, geoblock_domains=420,
        )
    if cmd == "restart":
        return dict(ok=True, restarted=args[1])
    return dict(ok=True)
bot.angum.api = fake_api

# 1. Owner /start -> concise status WITHOUT decoy status, WITH OpenFlux, + full TUI-parity Owner buttons
bot.handle_message({"chat": {"id": 111, "type": "private"}, "from": {"id": 111}, "text": "/start"})
_, _, o_txt, o_kw = sent[-1]
assert "Angum Control Panel" in o_txt and "v4.9.8" in o_txt
assert "AWG:" in o_txt and "Naive:" in o_txt and "OpenFlux:" in o_txt
assert "Заглушка" not in o_txt and "заглуш" not in o_txt.lower(), f"Decoy status must not appear in header: {o_txt}"
assert "IP 1:" in o_txt and "IP 2:" in o_txt and "Клиенты:" in o_txt
o_cbs = [b["callback_data"] for row in o_kw["reply_markup"]["inline_keyboard"] for b in row]
assert "new:start" not in o_cbs
for must in ("cl:0", "awg:menu", "nv:menu", "xr:menu", "of:menu", "rt:show", "mnt:menu", "gd:menu:home", "adm:menu", "m:home"):
    assert "m:stats" not in o_cbs
    assert must in o_cbs, f"Missing Owner button {must}"

# 2. Admin /start -> Clients, Stats, Speedtest, Restart, Refresh
sent.clear()
bot.handle_message({"chat": {"id": 222, "type": "private"}, "from": {"id": 222}, "text": "/start"})
_, _, a_txt, a_kw = sent[-1]
a_cbs = [b["callback_data"] for row in a_kw["reply_markup"]["inline_keyboard"] for b in row]
assert a_cbs == ["cl:0", "gd:menu:home", "rst:menu", "m:home"], f"Unexpected Admin buttons: {a_cbs}"

# 3. Admin blocked from Owner-only sections, allowed to Restart
for forbidden in ("awg:menu", "nv:menu", "xr:menu", "of:menu", "rt:show", "sbe:menu", "tun:menu", "st:menu", "bkp:menu", "m:diag", "mnt:menu", "upd:menu", "log:menu", "vps:menu", "adm:menu", "cl:delallq", "spd:menu"):
    alerts.clear()
    bot.handle_callback({"id": "cb_f", "from": {"id": 222}, "message": {"chat": {"id": 222}, "message_id": 1}, "data": forbidden})
    assert alerts and alerts[-1][2] is True and "Владельцу" in alerts[-1][1], f"Admin not blocked on {forbidden}"

edited.clear()
bot.handle_callback({"id": "cb_r", "from": {"id": 222}, "message": {"chat": {"id": 222}, "message_id": 1}, "data": "rst:go:all"})
assert any("выполнен" in txt for _, _, txt, _ in edited)

# 4. Ephemeral QR & links messages are tracked and deleted on menu refresh/navigation
sent.clear(); deleted.clear()
bot.handle_callback({"id": "cb_q", "from": {"id": 111}, "message": {"chat": {"id": 111}, "message_id": 10}, "data": "c:qr:ivan:sub"})
qr_mid = sent[-1][1]
assert qr_mid in bot.ephemeral_msgs.get(111, [])
bot.handle_callback({"id": "cb_h", "from": {"id": 111}, "message": {"chat": {"id": 111}, "message_id": 10}, "data": "m:home"})
assert (111, qr_mid) in deleted, f"QR message {qr_mid} was not deleted on refresh!"

# 5. Routing constructor: 3-column colored grid + Engineering settings button (sbe:menu) + Home row
edited.clear()
bot.handle_callback({"id": "cb_rt", "from": {"id": 111}, "message": {"chat": {"id": 111}, "message_id": 10}, "data": "rt:show"})
rt_txt, rt_kb = edited[-1][2], edited[-1][3]["reply_markup"]["inline_keyboard"]
assert "Конструктор маршрутизации Sing-box" in rt_txt
assert len(rt_kb) == 9 and all(len(row) == 3 for row in rt_kb), f"Expected 9x3 grid without inline Home button, got {[len(r) for r in rt_kb]}"

# Row 0: blue noop headers
assert [b["text"] for b in rt_kb[0]] == ["Канал", "Основной IP", "IP Сайтов"]
assert all(b.get("style") == "primary" and b["callback_data"] == "noop" for b in rt_kb[0])

# Rows 1..6: blue channel buttons + grey toggle buttons
assert [rt_kb[i][0]["text"] for i in range(1, 7)] == ["Opera", "Psiphon", "WARP CF", "WG 1", "WG 2", "Direct"]
assert all(rt_kb[i][0].get("style") == "primary" for i in range(1, 7))
assert rt_kb[1][2]["text"] == "⭐" and rt_kb[4][1]["text"] == "⭐"

# Rows 7..9: action rows with green Применить, Engineering settings, and Home
assert [b["text"] for b in rt_kb[7]] == ["🔄 Обновить", "🔧 Туннели", "Применить"]
assert rt_kb[7][2].get("style") == "success"
assert [b["text"] for b in rt_kb[8]] == ["↩️ Сброс", "🎯 Сайты", "🛠 Настройки"]
assert rt_kb[8][2]["callback_data"] == "sbe:menu"

# Test noop does not edit message
edited_before = len(edited)
alerts.clear()
bot.handle_callback({"id": "cb_noop", "from": {"id": 111}, "message": {"chat": {"id": 111}, "message_id": 10}, "data": "noop"})
assert len(edited) == edited_before and alerts[-1] == ("cb_noop", "", False)

# Test channel status popup (rt:info:opera)
alerts.clear()
bot.handle_callback({"id": "cb_info", "from": {"id": 111}, "message": {"chat": {"id": 111}, "message_id": 10}, "data": "rt:info:opera"})
assert len(edited) == edited_before
assert alerts[-1][2] is True and "Opera Proxy (EU)" in alerts[-1][1] and "48 мс" in alerts[-1][1]

# Test toggle + apply
bot.handle_callback({"id": "cb_tm", "from": {"id": 111}, "message": {"chat": {"id": 111}, "message_id": 10}, "data": "rt:tm:opera"})
bot.handle_callback({"id": "cb_ap", "from": {"id": 111}, "message": {"chat": {"id": 111}, "message_id": 10}, "data": "rt:apply"})
assert applied_pools == [("opera,wg1", "opera")], f"Unexpected applied pools: {applied_pools}"

# Test Sing-box engineering menu opens for Owner
edited.clear()
bot.handle_callback({"id": "cb_sbe", "from": {"id": 111}, "message": {"chat": {"id": 111}, "message_id": 10}, "data": "sbe:menu"})
assert any("Инженерные настройки Sing-box" in txt for _, _, txt, _ in edited)
PY_TEST_V485
}

@test "v4.9.8 bot fixes: auto-delete Angum updated notification, CPS profile name in AWG header, and blank lines in stats" {
    python3 - "${ANGUM_ROOT}/py/tg_bot.py" "$BOT_CONF" "$ANGUM_BOT_EPHEMERAL" << 'PY_TEST_V488'
import http.server, importlib.util, json, os, subprocess, sys, threading, time

bot_py, bot_conf, eph_path = sys.argv[1:4]
spec = importlib.util.spec_from_file_location("tg_bot", bot_py)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

cfg = dict(
    schema=1, token="12345:TEST_TOKEN_V488_0123456789",
    bot_username="angum_test_bot", owner_id=111, admins=[111],
    admin_meta={"111": {"name": "Owner", "role": "owner"}},
    notifications=True, invites={},
)
mod.save_bot_config(bot_conf, cfg)

# 1. Test run_notify persists message_id and includes Close button; then AngumBot deletes it on next command!
delivered = []
class MockTG(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))).decode("utf-8"))
        delivered.append(body)
        raw = json.dumps({"ok": True, "result": {"message_id": 777}}).encode("utf-8")
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), MockTG)
t = threading.Thread(target=srv.serve_forever, daemon=True)
t.start()
env = dict(os.environ, ANGUM_TG_API_BASE=f"http://127.0.0.1:{srv.server_address[1]}", ANGUM_BOT_EPHEMERAL=eph_path)
ev = json.dumps({"event": "angum_updated", "target": "v4.9.8", "detail": "from:v4.8.7"})
r = subprocess.run([sys.executable, bot_py, "--notify", ev, "--config", bot_conf], env=env, capture_output=True, text=True)
srv.shutdown()

assert r.returncode == 0, r.stderr
assert delivered and delivered[0]["reply_markup"]["inline_keyboard"][0][0]["callback_data"] == "ep:del"
assert os.path.isfile(eph_path)

os.environ["ANGUM_BOT_EPHEMERAL"] = eph_path
bot = mod.AngumBot(bot_conf)
deleted = []
bot.tg.delete_message = lambda cid, mid: (deleted.append((cid, mid)), {"ok": True})[1]
bot.tg.edit_message = lambda cid, mid, txt, **kw: {"ok": True}
bot.tg.answer_callback = lambda *a, **kw: {"ok": True}
bot.angum.api = lambda *a, **kw: (
    dict(
        ok=True, installed=True, active=True, endpoint="1.2.3.4", port=51820,
        subnet="10.90.0.0/16", dns="1.1.1.1", s1="18", s2="18", s3="18", s4="18",
        h1="1", h2="2", h3="3", h4="4", jc="6", jmin="20", jmax="80",
        content_padding="4-16", cps_set=True, cps_profile="Mobile RU (iCloud DNS)",
    ) if a[0] == "awg-info" else (
        dict(ok=True, count=2, clients=[
            dict(name="alice", paused=False, online=True, last_seen=int(time.time()), limit_gb=0, expire_date="",
                 traffic=dict(dl_bytes=100, ul_bytes=50, total_bytes=150, awg_bytes=150, naive_bytes=0, openflux_bytes=0)),
            dict(name="bob", paused=False, online=False, last_seen=0, limit_gb=0, expire_date="",
                 traffic=dict(dl_bytes=200, ul_bytes=100, total_bytes=300, awg_bytes=0, naive_bytes=300, openflux_bytes=0)),
        ]) if a[0] == "clients" else dict(ok=True, version="v4.9.8", exit_ip="1.1.1.1", sites_exit_ip="", clients_unique_total=2,
            traffic_month=dict(dl_bytes=0, ul_bytes=0, total_bytes=0),
            protocols=dict(awg=dict(installed=True, active=True), naive=dict(installed=True, active=True), openflux=dict(installed=False)))
    )
)

# Navigating in bot automatically deletes persisted notification #777!
bot.handle_callback({"id": "cb1", "from": {"id": 111}, "message": {"chat": {"id": 111}, "message_id": 10}, "data": "m:home"})
assert (111, 777) in deleted, f"Persisted notify msg 777 was not auto-deleted! deleted={deleted}"

# 2. AWG menu & obfuscation menu show exact CPS preset name instead of generic "Заданы (I1–I5)"
awg_txt, _ = bot.render_awg_menu()
obf_txt, _ = bot.render_awg_obf_menu()
assert "Mobile RU (iCloud DNS)" in awg_txt and "Заданы (I1" not in awg_txt
assert "Mobile RU (iCloud DNS)" in obf_txt and "Заданы (I1" not in obf_txt

# 3. Clients page lists clients with Online filter toggle (stats button removed in v4.9.8)
cl_txt, cl_kb = bot.render_clients_page(111, 0)
assert "Клиенты" in cl_txt
assert any(b.get("callback_data") == "cl:0:onl" for r in cl_kb["inline_keyboard"] for b in r)
PY_TEST_V488
}

@test "v4.9.8 bot: Xray (XHTTP) 3rd menu item order, install/manage menu, CDN guide and client VLESS links" {
    python3 - "${ANGUM_ROOT}/py/tg_bot.py" "$BOT_CONF" << 'PY_TEST_V490'
import importlib.util, json, sys

bot_py, bot_conf = sys.argv[1], sys.argv[2]
spec = importlib.util.spec_from_file_location("tg_bot", bot_py)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

cfg = dict(
    schema=1, token="12345:TEST_TOKEN_V490_0123456789",
    bot_username="angum_test_bot", owner_id=111, admins=[111],
    admin_meta={"111": {"name": "Owner", "role": "owner"}},
    notifications=True, invites={},
)
mod.save_bot_config(bot_conf, cfg)
bot = mod.AngumBot(bot_conf)
edited = []
bot.tg.edit_message = lambda cid, mid, txt, **kw: (edited.append((cid, mid, txt, kw)), {"ok": True})[1]
bot.tg.answer_callback = lambda *a, **kw: {"ok": True}

state = {"installed": False}
def fake_api(*args, **kw):
    cmd = args[0]
    if cmd == "status":
        return dict(
            ok=True, version="v4.9.8", exit_ip="1.1.1.1", sites_exit_ip="", clients_unique_total=1,
            traffic_month=dict(dl_bytes=0, ul_bytes=0, total_bytes=0),
            protocols=dict(
                awg=dict(installed=True, active=True),
                naive=dict(installed=True, active=True),
                xray=dict(installed=state["installed"], active=state["installed"], cdn_domain="cdn.ex.org" if state["installed"] else ""),
                openflux=dict(installed=True, enabled=True, running_channels=1, clients_total=1),
            ),
        )
    if cmd == "xray-info":
        if not state["installed"]:
            return dict(ok=True, installed=False, caddy_ready=True, naive_domain="main.ex.org")
        return dict(
            ok=True, installed=True, active=True, caddy_ready=True, version="v25.1.1",
            naive_domain="main.ex.org", domain="api.ex.org", cdn_domain="cdn.ex.org",
            path="/api/v2/sync-111111", cdn_path="/api/v2/edge-222222", origin_key="KeySecret999",
            mode="packet-up", xmux=True, clients_total=1, clients_online=1, clients_paused=0,
        )
    if cmd == "client-info":
        return dict(ok=True, client=dict(
            name="ivan", sub_url="https://main.ex.org/s/tok", portal_url="https://main.ex.org/s/tok/portal",
            naive_uri="naive+https://ivan:pw@main.ex.org:443?padding=true",
            xray_direct_uri="vless://uuid@api.ex.org:443?type=xhttp&mode=packet-up#XHTTP-ivan",
            xray_cdn_uri="vless://uuid@cdn.ex.org:443?type=xhttp&mode=packet-up#XHTTP-CDN-ivan",
            awg_vpn_uri="vpn://abc", openflux_uri="",
        ))
    return dict(ok=True)
bot.angum.api = fake_api

# 1. Verify exact protocol button order: AWG (1) -> Naive (2) -> Xray (3) -> OpenFlux (4)
txt0, kb0 = bot.render_main_panel(111)
cbs0 = [b["callback_data"] for row in kb0["inline_keyboard"] for b in row]
assert cbs0.index("awg:menu") < cbs0.index("nv:menu") < cbs0.index("xr:menu") < cbs0.index("of:menu"), f"Bad order: {cbs0}"

# 2. Uninstalled Xray shows install prompt button
txt_u, kb_u = bot.render_xray_menu()
assert "Не установлен" in txt_u and any(b["callback_data"] == "xr:inst" for r in kb_u["inline_keyboard"] for b in r)

# 3. Installed Xray shows status header (+CDN), menu, CDN guide & client VLESS links
state["installed"] = True
txt1, _ = bot.render_main_panel(111)
assert "Xray XHTTP:" in txt1 and "(+CDN)" in txt1

bot.handle_callback({"id": "c1", "from": {"id": 111}, "message": {"chat": {"id": 111}, "message_id": 1}, "data": "xr:rot"})
assert any("Ротация секретных путей" in t and "не смогут подключиться" in t for _, _, t, _ in edited)
assert any(b.get("callback_data") == "xr:rot_do" for r in edited[-1][3]["reply_markup"]["inline_keyboard"] for b in r)

links_txt, links_kb = bot.render_client_links_panel("ivan")
links_cbs = [b.get("callback_data", "") for r in links_kb["inline_keyboard"] for b in r]
assert "c:qr:ivan:xray" in links_cbs and "c:qr:ivan:xray_cdn" in links_cbs
assert "vless://" not in links_txt and "naive+https://" not in links_txt

# 4. Log menu contains Xray (XHTTP) button
edited.clear()
bot.handle_callback({"id": "c_log", "from": {"id": 111}, "message": {"chat": {"id": 111}, "message_id": 1}, "data": "log:menu"})
log_cbs = [b["callback_data"] for r in edited[-1][3]["reply_markup"]["inline_keyboard"] for b in r]
assert "log:xray" in log_cbs, f"Missing log:xray in log menu: {log_cbs}"

# 5. Header displays online clients count and client card separates account state from online state
def fake_api_v493(*args, **kw):
    if args[0] == "status":
        d = fake_api(*args, **kw)
        d["clients_unique_total"] = 12
        d["clients_unique_online"] = 4
        return d
    if args[0] == "client-info":
        return dict(ok=True, client=dict(
            name="ivan", paused=False, auto_paused_reason="", online=False, last_seen=0,
            protocols=dict(awg=True, naive=True, xray=True, openflux=False),
            limit_gb=0, expire_date="", tg_id="", note="",
            traffic=dict(dl_bytes=0, ul_bytes=0, total_bytes=0),
            awg_conf_path="",
        ))
    return fake_api(*args, **kw)
bot.angum.api = fake_api_v493
hdr_txt, _ = bot.render_main_panel(111)
assert "<b>Клиенты:</b> <b>12</b> (🟢 онлайн: <b>4</b>)" in hdr_txt, f"Unexpected header: {hdr_txt}"
card_txt, _ = bot.render_client_card("ivan")
assert "✅ Включён" in card_txt and "🟢 Активен" not in card_txt and "⚪ Не подключался" in card_txt, f"Unexpected card: {card_txt}"
PY_TEST_V490
}

@test "v4.9.8 bot: UDP GRO toggle in AWG menu, Anti-Sharing menu & Owner ACL, and sharing alert notifications" {
    python3 - "${ANGUM_ROOT}/py/tg_bot.py" "$BOT_CONF" << 'PY_TEST_V494'
import importlib.util, json, sys

bot_py, bot_conf = sys.argv[1], sys.argv[2]
spec = importlib.util.spec_from_file_location("tg_bot", bot_py)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

cfg = dict(
    schema=1, token="12345:TEST_TOKEN_V494_0123456789",
    bot_username="angum_test_bot", owner_id=111, admins=[111, 222],
    admin_meta={"111": {"name": "Owner", "role": "owner"}, "222": {"name": "Admin", "role": "admin"}},
    notifications=True, invites={},
)
mod.save_bot_config(bot_conf, cfg)
bot = mod.AngumBot(bot_conf)

edited = []
alerts = []
bot.tg.edit_message = lambda cid, mid, txt, **kw: (edited.append((cid, mid, txt, kw)), {"ok": True})[1]
bot.tg.answer_callback = lambda cid, txt="", show_alert=False: (alerts.append((txt, show_alert)), {"ok": True})[1]

state = {"udp_gro": False, "shr_on": True, "max_ips": 3, "pause_min": 15}
def fake_api(*args, **kw):
    cmd = args[0]
    if cmd == "awg-info":
        return dict(ok=True, installed=True, active=True, endpoint="1.2.3.4", port=51820, subnet="10.90.0.0/16", dns="1.1.1.1", s1="18", s2="18", s3="18", s4="18", jc="6", jmin="15", jmax="60", cps_set=False, cps_profile="Не используются", udp_gro=state["udp_gro"])
    if cmd == "awg-udp-gro":
        state["udp_gro"] = not state["udp_gro"]
        return fake_api("awg-info")
    if cmd == "sharing-info":
        return dict(ok=True, enabled=state["shr_on"], max_ips=state["max_ips"], pause_min=state["pause_min"], paused_clients=[])
    if cmd == "sharing-set":
        if "--enabled" in args:
            state["shr_on"] = not state["shr_on"]
        if "--max-ips" in args:
            state["max_ips"] = int(args[args.index("--max-ips") + 1])
        return fake_api("sharing-info")
    return dict(ok=True)
bot.angum.api = fake_api

# 1. AWG menu shows UDP GRO & toggles it
txt_a, kb_a = bot.render_awg_menu()
assert "UDP GRO Forwarding" in txt_a and "ВЫКЛ" in txt_a
assert any(b["callback_data"] == "awg:gro" for r in kb_a["inline_keyboard"] for b in r)
bot.handle_callback({"id": "c1", "from": {"id": 111}, "message": {"chat": {"id": 111}, "message_id": 1}, "data": "awg:gro"})
assert state["udp_gro"] is True and "ВКЛ" in edited[-1][2]

# 2. Maintenance menu has shr:menu, Owner can open it, regular Admin is blocked
_, kb_m = bot.render_maintenance_menu()
assert any(b["callback_data"] == "shr:menu" for r in kb_m["inline_keyboard"] for b in r)
bot.handle_callback({"id": "c2", "from": {"id": 222}, "message": {"chat": {"id": 222}, "message_id": 1}, "data": "shr:menu"})
assert alerts and alerts[-1][1] is True

bot.handle_callback({"id": "c3", "from": {"id": 111}, "message": {"chat": {"id": 111}, "message_id": 1}, "data": "shr:ips:4"})
assert state["max_ips"] == 4 and "≥ 4 IP" in edited[-1][2]

# 3. Sharing notification formatting in run_notify
sent = []
orig_send = mod.TelegramAPI.send_message
mod.TelegramAPI.send_message = lambda self_tg, cid, txt, **kw: (sent.append((cid, txt)), {"ok": True, "result": {"message_id": 10}})[1]
try:
    rc = mod.run_notify(bot_conf, json.dumps({"event": "client_auto_paused", "target": "bob", "detail": "sharing:3:15:1.1.1.1,2.2.2.2,3.3.3.3"}))
    assert rc == 0 and any("Анти-шеринг" in t and "1.1.1.1,2.2.2.2,3.3.3.3" in t and "15 мин." in t for _, t in sent)
    sent.clear()
    rc2 = mod.run_notify(bot_conf, json.dumps({"event": "client_auto_resumed", "target": "bob", "detail": "sharing_expired"}))
    assert rc2 == 0 and any("временной паузы анти-шеринга" in t for _, t in sent)
finally:
    mod.TelegramAPI.send_message = orig_send
PY_TEST_V494
}

@test "v4.9.8 bot: no notes/TUN-stack UI, Speedtest in Maintenance (Owner-only), compact Links panel with protocol QR/link buttons + 1-tap links (no separate QR menu / .conf), Owner-only Delete button on bind alerts, and GitHub Guides" {
    python3 - "${ANGUM_ROOT}/py/tg_bot.py" "$BOT_CONF" "${ANGUM_ROOT}" << 'PY_TEST_V495'
import http.server, importlib.util, json, os, sys, threading

bot_py, bot_conf, angum_root = sys.argv[1:4]
spec = importlib.util.spec_from_file_location("tg_bot", bot_py)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

cfg = dict(
    schema=1, token="12345:TEST_TOKEN_V495_0123456789",
    bot_username="angum_test_bot", owner_id=111, admins=[111, 222],
    admin_meta={"111": {"name": "Owner", "role": "owner"}, "222": {"name": "Admin", "role": "admin"}},
    notifications=True,
    invites={"BINDTOK1": {"role": "client", "client_name": "pixel", "expires_at": 9999999999}},
)
mod.save_bot_config(bot_conf, cfg)
bot = mod.AngumBot(bot_conf)

sent = []
edited = []
bot.tg.send_message = lambda cid, txt, **kw: (sent.append((cid, txt, kw)), {"ok": True, "result": {"message_id": 50 + len(sent)}})[1]
bot.tg.edit_message = lambda cid, mid, txt, **kw: (edited.append((cid, mid, txt, kw)), {"ok": True})[1]
bot.tg.answer_callback = lambda *a, **kw: {"ok": True}

client_obj = dict(
    name="pixel", paused=False, auto_paused_reason="", online=True, last_seen=0,
    protocols=dict(awg=True, naive=True, xray=True, openflux=False),
    limit_gb=0, expire_date="", tg_id="555", note="legacy note must be hidden",
    traffic=dict(dl_bytes=1024, ul_bytes=512, total_bytes=1536),
    sub_url="https://main.ex.org/s/tok",
    portal_url="https://main.ex.org/s/tok/portal",
    open_throne_url="https://main.ex.org/s/tok/open/throne",
    open_karing_url="https://main.ex.org/s/tok/open/karing",
    open_incy_url="https://main.ex.org/s/tok/open/incy",
    naive_uri="naive+https://pixel:pw@main.ex.org:443?padding=true#Naive%20-%20main.ex.org",
    xray_direct_uri="vless://u@api.ex.org:443?type=xhttp#XHTTP%20-%20api.ex.org",
    xray_cdn_uri="vless://u@cdn.ex.org:443?type=xhttp#XHTTP%20CDN%20-%20cdn.ex.org",
    awg_vpn_uri="vpn://abc", awg_conf_path="/tmp/pixel.conf", openflux_uri="",
)
def fake_api(*args, **kw):
    cmd = args[0]
    if cmd == "clients":
        return dict(ok=True, clients=[client_obj])
    if cmd == "client-info":
        return dict(ok=True, client=client_obj)
    if cmd == "sb-eng-info":
        return dict(ok=True, singbox_version="1.12", urltest_interval="60s", urltest_tolerance=100, tun_stack="system", client_dns="1.1.1.1", srs_count=5, geoblock_domains=10, torrent_block=True, watchdog_active=True, geo_autoupdate_active=True)
    return dict(ok=True)
bot.angum.api = fake_api

# 1. No notes in client card, no TUN stack in Sing-box engineering menu, Speedtest in Maintenance
card_o, kb_o = bot.render_client_card("pixel", viewer_is_owner=True)
assert "Заметка" not in card_o and "legacy note" not in card_o
assert not any("note" in b.get("callback_data", "") for r in kb_o["inline_keyboard"] for b in r)

sbe_txt, sbe_kb = bot.render_sb_eng_menu()
assert "Стек TUN" not in sbe_txt
assert not any("stkm" in b.get("callback_data", "") for r in sbe_kb["inline_keyboard"] for b in r)

_, mnt_kb = bot.render_maintenance_menu()
assert any(b.get("callback_data") == "spd:menu" for r in mnt_kb["inline_keyboard"] for b in r)

# 2. Client bind alert goes ONLY to owner_id (111) and has Delete button (ep:del)
sent.clear()
ok_inv = bot.handle_invite_token(555, {"first_name": "Анна"}, "BINDTOK1")
assert ok_inv is True
owner_alerts = [(cid, t, kw) for cid, t, kw in sent if cid == 111]
admin_alerts = [(cid, t, kw) for cid, t, kw in sent if cid == 222]
assert len(owner_alerts) == 1 and "привязал Telegram" in owner_alerts[0][1]
assert any(b.get("callback_data") == "ep:del" for r in owner_alerts[0][2]["reply_markup"]["inline_keyboard"] for b in r)
assert len(admin_alerts) == 0

# 3. Client & Admin cards have NO separate QR menu and NO .conf button; compact Links panel has 1-tap URLs + protocol QR/link buttons
assert not any("qrm" in b.get("callback_data", "") or ":conf:" in b.get("callback_data", "") for r in kb_o["inline_keyboard"] for b in r)
card_me, kb_me = bot.render_client_card("pixel", for_client_self=True)
me_cbs = [b["callback_data"] for r in kb_me["inline_keyboard"] for b in r]
assert "me:links:pixel" in me_cbs and "gd:menu:me" in me_cbs
assert not any("qrm" in c or ":conf:" in c for c in me_cbs), f"Unexpected qrm/conf in client menu: {me_cbs}"

client_obj["openflux_uri"] = "openflux://test-secret-uri"
sent.clear()
bot.handle_callback({"id": "c_lnk", "from": {"id": 555}, "message": {"chat": {"id": 555}, "message_id": 5}, "data": "me:links:pixel"})
lnk_txt, lnk_kb = sent[-1][1], sent[-1][2]["reply_markup"]["inline_keyboard"]
urls = [b["url"] for r in lnk_kb for b in r if "url" in b]
cbs_lnk = [b["callback_data"] for r in lnk_kb for b in r if "callback_data" in b]
assert "https://main.ex.org/s/tok/open/throne" in urls
assert "https://main.ex.org/s/tok/open/karing" in urls
assert "https://main.ex.org/s/tok/open/incy" in urls
assert "https://main.ex.org/s/tok/portal" in urls
for must_p in ("me:qr:pixel:sub", "me:qr:pixel:naive", "me:qr:pixel:xray", "me:qr:pixel:xray_cdn", "me:qr:pixel:awg_vpn", "me:qr:pixel:openflux"):
    assert must_p in cbs_lnk, f"Missing {must_p} in Links panel: {cbs_lnk}"
for forbidden_raw in ("https://", "naive+https://", "vless://", "vpn://", "openflux://", "Веб-карточка"):
    assert forbidden_raw not in lnk_txt, f"Raw link/duplicate leaked into compact Links panel: {forbidden_raw}"

# 3b. Universal QR + link delivery: short link -> 1 photo with link in caption; long (>1000 chars) XHTTP & AmneziaVPN -> QR photo + separate link message
photos = []
bot.tg.send_photo_bytes = lambda cid, png, caption="", filename="qr.png", reply_markup=None: (photos.append((cid, caption, reply_markup)), {"ok": True, "result": {"message_id": 200 + len(photos)}})[1]
bot.angum.make_qr_png = lambda payload: b"PNGDATA"

# Short NaiveProxy -> single photo message containing both QR and copyable <code> link
sent.clear(); photos.clear()
bot.handle_callback({"id": "c_p_nv", "from": {"id": 555}, "message": {"chat": {"id": 555}, "message_id": 5}, "data": "me:qr:pixel:naive"})
assert len(photos) == 1 and len(sent) == 0
assert "<code>naive+https://pixel:pw@main.ex.org:443?padding=true#Naive%20-%20main.ex.org</code>" in photos[0][1]

# Long XHTTP (>1000 chars) -> 1 QR photo with short title + 1 text message with full <code> link, both tracked ephemeral
long_xhttp = "vless://u@api.ex.org:443?type=xhttp&extra=" + ("A" * 1100) + "#XHTTP%20-%20api.ex.org"
client_obj["xray_direct_uri"] = long_xhttp
sent.clear(); photos.clear()
bot.handle_callback({"id": "c_p_xr", "from": {"id": 555}, "message": {"chat": {"id": 555}, "message_id": 5}, "data": "me:qr:pixel:xray"})
assert len(photos) == 1 and len(sent) == 1
assert len(photos[0][1]) <= 1000 and "Xray VLESS XHTTP" in photos[0][1]
import html as _h
assert _h.escape(long_xhttp) in sent[0][1]
assert 201 in bot.ephemeral_msgs.get(555, [])

# Long AmneziaVPN (>1000 chars) -> same split mechanism
long_vpn = "vpn://" + ("B" * 1200)
client_obj["awg_vpn_uri"] = long_vpn
sent.clear(); photos.clear()
bot.handle_callback({"id": "c_p_awg", "from": {"id": 555}, "message": {"chat": {"id": 555}, "message_id": 5}, "data": "me:qr:pixel:awg_vpn"})
assert len(photos) == 1 and len(sent) == 1
assert len(photos[0][1]) <= 1000 and "AmneziaVPN" in photos[0][1]
assert long_vpn in sent[0][1]

# 4. Guides menu & 5 platforms + GitHub sync
edited.clear()
bot.handle_callback({"id": "c_gd", "from": {"id": 555}, "message": {"chat": {"id": 555}, "message_id": 6}, "data": "gd:menu:me"})
gd_cbs = [b["callback_data"] for r in edited[-1][3]["reply_markup"]["inline_keyboard"] for b in r]
for plat in ("android", "ios", "windows", "macos", "linux"):
    assert f"gd:show:{plat}:me" in gd_cbs, f"Missing guide platform {plat}"
assert not any(c.startswith("gd:sync") for c in gd_cbs)

# Render each platform guide from bundled guides/
from angum.guides import sync_guides_from_github, load_guide_markdown, markdown_to_telegram_html
for plat in ("android", "ios", "windows", "macos", "linux"):
    md, src = load_guide_markdown(plat, cache_dir="", bundled_dir=os.path.join(angum_root, "guides"), allow_remote=False)
    h = markdown_to_telegram_html(md)
    assert src == "bundled" and "<b>" in h and len(h) > 500

# Verify mock GitHub sync updates local cache
class MockGH(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_GET(self):
        raw = f"# Updated Guide for {self.path}\n\n**Step 1:** Open app and connect.\n".encode("utf-8")
        self.send_response(200); self.send_header("Content-Length", str(len(raw))); self.end_headers(); self.wfile.write(raw)

srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), MockGH)
threading.Thread(target=srv.serve_forever, daemon=True).start()
cache_d = os.path.join(os.path.dirname(bot_conf), "guides_test_cache")
s_res = sync_guides_from_github(cache_d, base_url=f"http://127.0.0.1:{srv.server_address[1]}")
srv.shutdown()
assert s_res["ok"] and len(s_res["updated"]) == 5
assert "Updated Guide" in open(os.path.join(cache_d, "android.md"), encoding="utf-8").read()

# 5. Regression v4.9.8: verify me:links & c:links work against REAL TelegramAPI.send_message signature (no invalid kwargs!)
real_calls = []
bot.tg.send_message = mod.TelegramAPI.send_message.__get__(bot.tg, mod.TelegramAPI)
bot.tg.call = lambda method, params=None, timeout=15: (real_calls.append((method, params)), {"ok": True, "result": {"message_id": 99}})[1]
bot.handle_callback({"id": "c_ml", "from": {"id": 555}, "message": {"chat": {"id": 555}, "message_id": 5}, "data": "me:links:pixel"})
bot.handle_callback({"id": "c_al", "from": {"id": 111}, "message": {"chat": {"id": 111}, "message_id": 5}, "data": "c:links:pixel"})
send_calls = [(m, p) for m, p in real_calls if m == "sendMessage"]
assert len(send_calls) == 2 and all(p.get("disable_web_page_preview") is True for _, p in send_calls), f"Unexpected send_calls: {send_calls}"
PY_TEST_V495
}

@test "v4.9.8 bot: 1-to-1 TG bind & unbind, Admin personal VPN + notifications, per-proto traffic card, reissue keys confirm, OpenFlux hiding, protocol icons, client sort/filter, sharing action buttons & watchdog alerts" {
    python3 - "${ANGUM_ROOT}/py/tg_bot.py" "$BOT_CONF" "$CLIENT_META" << 'PY_TEST_V498'
import importlib.util, json, os, sys, time

bot_py, bot_conf, meta_path = sys.argv[1:4]
spec = importlib.util.spec_from_file_location("tg_bot", bot_py)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

cfg = dict(
    schema=1, token="12345:TEST_TOKEN_V498_0123456789",
    bot_username="angum_test_bot", owner_id=111, admins=[111, 222],
    admin_meta={"111": {"name": "Owner", "role": "owner"}, "222": {"name": "Admin", "role": "admin"}},
    notifications=True,
    invites=dict(
        INV_A=dict(role="client", client_name="alice", expires_at=9999999999),
        INV_B=dict(role="client", client_name="bob", expires_at=9999999999),
        INV_ADM=dict(role="client", client_name="admin_vpn", expires_at=9999999999),
    ),
)
mod.save_bot_config(bot_conf, cfg)
bot = mod.AngumBot(bot_conf)

sent, edited, alerts = [], [], []
bot.tg.send_message = lambda cid, txt, **kw: (sent.append((cid, txt, kw)), {"ok": True, "result": {"message_id": 100 + len(sent)}})[1]
bot.tg.edit_message = lambda cid, mid, txt, **kw: (edited.append((cid, mid, txt, kw)), {"ok": True})[1]
bot.tg.answer_callback = lambda cb_id, text="", show_alert=False: (alerts.append((cb_id, text, show_alert)), {"ok": True})[1]

now_ts = int(time.time())
clients_state = dict(
    alice=dict(
        name="alice", paused=False, auto_paused_reason="", auto_resume_at=0, active_ips_count=1,
        online=False, last_seen=now_ts - 600,
        protocols=dict(awg=True, naive=True, xray=True, openflux=False),
        limit_gb=0, expire_date="", tg_id="",
        traffic=dict(
            dl_bytes=5169480, ul_bytes=6459228, total_bytes=11628708,
            awg_dl=1048576, awg_ul=2097152, awg_bytes=3145728,
            naive_dl=2097152, naive_ul=1048576, naive_bytes=3145728,
            xray_dl=2023752, xray_ul=3313500, xray_bytes=5337252,
            openflux_dl=0, openflux_ul=0, openflux_bytes=0,
        ),
        sub_url="https://ex.org/s/a", portal_url="https://ex.org/s/a/portal",
        open_throne_url="https://ex.org/s/a/open/throne",
        open_karing_url="https://ex.org/s/a/open/karing",
        open_incy_url="https://ex.org/s/a/open/incy",
        naive_uri="naive+https://a:p@ex.org:443", xray_direct_uri="vless://u@a.ex.org:443?type=xhttp",
        xray_cdn_uri="vless://u@c.ex.org:443?type=xhttp", awg_vpn_uri="vpn://xyz", openflux_uri="",
    ),
    bob=dict(
        name="bob", paused=True, auto_paused_reason="sharing", auto_resume_at=now_ts + 720, active_ips_count=3,
        online=False, last_seen=now_ts - 10,
        protocols=dict(awg=True, naive=True, xray=False, openflux=False),
        limit_gb=50, expire_date="2027-01-15", tg_id="",
        traffic=dict(dl_bytes=0, ul_bytes=0, total_bytes=0, awg_dl=0, awg_ul=0, awg_bytes=0, naive_dl=0, naive_ul=0, naive_bytes=0),
        sub_url="https://ex.org/s/b", portal_url="", naive_uri="", xray_direct_uri="", xray_cdn_uri="", awg_vpn_uri="", openflux_uri="",
    ),
    zoe_online=dict(
        name="zoe_online", paused=False, auto_paused_reason="", auto_resume_at=0, active_ips_count=1,
        online=True, last_seen=now_ts - 5,
        protocols=dict(awg=True, naive=False, xray=False, openflux=False),
        limit_gb=0, expire_date="", tg_id="",
        traffic=dict(dl_bytes=100, ul_bytes=100, total_bytes=200, awg_dl=100, awg_ul=100, awg_bytes=200),
        sub_url="", portal_url="", naive_uri="", xray_direct_uri="", xray_cdn_uri="", awg_vpn_uri="", openflux_uri="",
    ),
    admin_vpn=dict(
        name="admin_vpn", paused=False, auto_paused_reason="", auto_resume_at=0, active_ips_count=1,
        online=True, last_seen=now_ts - 2,
        protocols=dict(awg=True, naive=True, xray=True, openflux=False),
        limit_gb=0, expire_date="", tg_id="",
        traffic=dict(dl_bytes=100, ul_bytes=100, total_bytes=200, awg_dl=100, awg_ul=100, awg_bytes=200, naive_dl=0, naive_ul=0, naive_bytes=0, xray_dl=0, xray_ul=0, xray_bytes=0),
        sub_url="https://ex.org/s/adm", portal_url="", naive_uri="", xray_direct_uri="", xray_cdn_uri="", awg_vpn_uri="", openflux_uri="",
    ),
)
reissued_log = []
paused_log = []
of_installed_flag = [False]

def fake_api(*args, **kw):
    cmd = args[0]
    if cmd == "status":
        return dict(
            ok=True, version="v4.9.8", exit_ip="1.2.3.4", sites_exit_ip="",
            clients_unique_total=len(clients_state), clients_unique_online=2,
            protocols=dict(
                awg=dict(installed=True, active=True),
                naive=dict(installed=True, active=True),
                xray=dict(installed=True, active=True),
                openflux=dict(installed=of_installed_flag[0], enabled=False, active=False, running_channels=0, clients_total=0),
            ),
            traffic_month=dict(dl_bytes=0, ul_bytes=0, total_bytes=0),
        )
    if cmd == "clients":
        return dict(ok=True, clients=list(clients_state.values()), openflux_installed=of_installed_flag[0])
    if cmd == "client-info":
        c = clients_state.get(args[1])
        return dict(ok=True, client=c, openflux_installed=of_installed_flag[0]) if c else dict(ok=False, error="not found")
    if cmd == "client-set-meta":
        cn, fld, val = args[1], args[2], args[3]
        if cn in clients_state:
            clients_state[cn][fld] = val
        return dict(ok=True)
    if cmd == "client-pause":
        clients_state[args[1]]["paused"] = True
        paused_log.append(args[1])
        return dict(ok=True)
    if cmd == "client-reissue-keys":
        reissued_log.append(args[1])
        return dict(ok=True, client=clients_state[args[1]])
    if cmd == "updates-check":
        return dict(ok=True, apt_upgradable=0, kernel="6.8", components=dict(
            angum=dict(local="v4.9.8", remote="v4.9.8", outdated=False),
            awg_tools=dict(local="1.0", remote="1.0", outdated=False),
            naive=dict(local="1.0", remote="1.0", outdated=False),
            xray=dict(local="26.12", remote="26.12", outdated=False),
            openflux=dict(local="—", remote="1.0", outdated=False),
            singbox=dict(local="1.12", remote="1.12", outdated=False),
            opera=dict(local="—", remote="1.0", outdated=False),
            psiphon=dict(local="—", remote="1.0", outdated=False),
            warpscout=dict(local="—", remote="1.0", outdated=False),
        ))
    return dict(ok=True)
bot.angum.api = fake_api

# 1. Client card: NO "Протоколы:" line, per-protocol traffic lines, Active IPs, human pause reason, NO OpenFlux button when uninstalled, Reissue keys button instead of c:rot
card_a, kb_a = bot.render_client_card("alice", viewer_is_owner=True)
assert "Протоколы:" not in card_a
assert "AWG 3.1: ↓" in card_a and "NaiveProxy: ↓" in card_a and "Xray XHTTP: ↓" in card_a and "OpenFlux:" not in card_a
assert "Активные IP (2 мин): <b>1</b>" in card_a
a_cbs = [b.get("callback_data", "") for r in kb_a["inline_keyboard"] for b in r]
assert "c:reissueq:alice" in a_cbs and "c:rot:alice" not in a_cbs
assert not any("cof:" in x for x in a_cbs)

card_b, _ = bot.render_client_card("bob", viewer_is_owner=True)
assert "лимит устройств — авто-снятие через ~" in card_b and "(sharing)" not in card_b

# 2. Protocol icons in Links panel
_, lnk_kb = bot.render_client_links_panel("alice", prefix="me")
lbls = [b["text"] for r in lnk_kb["inline_keyboard"] for b in r]
for want_lbl in ("🔗 Единая подписка", "🌐 NaiveProxy", "🛰 Xray VLESS XHTTP", "☁️ Xray CDN", "🟣 AmneziaVPN"):
    assert want_lbl in lbls, f"Missing icon label {want_lbl} in {lbls}"

# 3. OpenFlux hidden everywhere when not installed (Maintenance, Updates, Restart, Confirmations)
_, mnt_kb = bot.render_maintenance_menu()
assert not any(b.get("callback_data") == "of:menu" for r in mnt_kb["inline_keyboard"] for b in r)
upd_txt, upd_kb = bot.render_updates_menu()
assert "OpenFlux" not in upd_txt and not any(b.get("callback_data") == "upd:run:openflux" for r in upd_kb["inline_keyboard"] for b in r)
edited.clear()
bot.handle_callback({"id": "cb_rst", "from": {"id": 111}, "message": {"chat": {"id": 111}, "message_id": 1}, "data": "rst:menu"})
assert not any(b.get("callback_data") == "rst:go:openflux" for r in edited[-1][3]["reply_markup"]["inline_keyboard"] for b in r)
edited.clear()
bot.handle_callback({"id": "cb_da", "from": {"id": 111}, "message": {"chat": {"id": 111}, "message_id": 1}, "data": "cl:delallq"})
assert "OpenFlux" not in edited[-1][2]

# 4. Clients list: online sorted first + filter cl:0:onl
_, cl_kb_all = bot.render_clients_page(111, 0, "all")
cl_btn_names = [b["callback_data"].split(":")[2] for r in cl_kb_all["inline_keyboard"] for b in r if b.get("callback_data", "").startswith("c:v:")]
assert cl_btn_names[:2] == ["admin_vpn", "zoe_online"] and cl_btn_names[-1] == "bob", f"Bad sort order: {cl_btn_names}"
_, cl_kb_onl = bot.render_clients_page(111, 0, "onl")
onl_names = [b["callback_data"].split(":")[2] for r in cl_kb_onl["inline_keyboard"] for b in r if b.get("callback_data", "").startswith("c:v:")]
assert onl_names == ["admin_vpn", "zoe_online"], f"Bad online filter: {onl_names}"

# 5. Multi-profile Telegram binding + persistent bottom menu + Unbind with optional pause
sent.clear()
assert bot.handle_invite_token(555, {"first_name": "Alice"}, "INV_A") is True
assert clients_state["alice"]["tg_id"] == "555"
assert any("Ссылки и подписки" in t and "Инструкции" in t for cid, t, _ in sent if cid == 555)
sent.clear()
assert bot.handle_invite_token(555, {"first_name": "Alice"}, "INV_B") is True
assert clients_state["bob"]["tg_id"] == "555"
_, kb_a2 = bot.render_client_card("alice", viewer_is_owner=True)
assert any(b.get("callback_data") == "c:unbindq:alice" for r in kb_a2["inline_keyboard"] for b in r)
bot.handle_callback({"id": "cb_ub", "from": {"id": 111}, "message": {"chat": {"id": 111}, "message_id": 2}, "data": "c:unbind:alice:1"})
assert clients_state["alice"]["tg_id"] == "" and "alice" in paused_log

# 6. Admin (222) binds personal profile -> gets 👤 Мой профиль in main menu & persistent bottom bar
assert bot.handle_invite_token(222, {"first_name": "Admin"}, "INV_ADM") is True
assert clients_state["admin_vpn"]["tg_id"] == "222"
_, adm_kb = bot.render_main_panel(222)
adm_cbs = [b["callback_data"] for r in adm_kb["inline_keyboard"] for b in r]
assert "me:home" in adm_cbs and "m:stats" not in adm_cbs
edited.clear()
bot.handle_callback({"id": "cb_me", "from": {"id": 222}, "message": {"chat": {"id": 222}, "message_id": 3}, "data": "me:home"})
me_adm_cbs = [b.get("callback_data", "") for r in edited[-1][3]["reply_markup"]["inline_keyboard"] for b in r]
assert "me:links:admin_vpn" in me_adm_cbs and "me:help:admin_vpn" in me_adm_cbs

# 7. Full key reissue flow (confirmation -> execute)
bot.handle_callback({"id": "cb_rq", "from": {"id": 111}, "message": {"chat": {"id": 111}, "message_id": 4}, "data": "c:reissueq:alice"})
assert any("c:reissue:alice" in str(kw) for _, _, _, kw in edited[-1:])
bot.handle_callback({"id": "cb_r", "from": {"id": 111}, "message": {"chat": {"id": 111}, "message_id": 4}, "data": "c:reissue:alice"})
assert reissued_log == ["alice"]

# 8. run_notify(): sharing action buttons to Owner, Admin (222) receives bound-user alerts, Watchdog service_restarted to Owner
with open(meta_path, "w", encoding="utf-8") as mf:
    json.dump({"schema": 1, "clients": {"admin_vpn": {"tg_id": "222"}}}, mf)
os.environ["ANGUM_CLIENT_META"] = meta_path

notifs = []
orig_sm = mod.TelegramAPI.send_message
mod.TelegramAPI.send_message = lambda self, cid, txt, reply_markup=None, parse_mode="HTML": (notifs.append((cid, txt, reply_markup)), {"ok": True, "result": {"message_id": 300 + len(notifs)}})[1]
try:
    mod.run_notify(bot_conf, json.dumps({"event": "client_auto_paused", "target": "admin_vpn", "detail": "sharing:3:15:1.1.1.1,2.2.2.2,3.3.3.3"}))
    own_sh = [n for n in notifs if n[0] == 111]
    adm_sh = [n for n in notifs if n[0] == 222]
    assert len(own_sh) == 1 and len(adm_sh) == 1
    own_sh_cbs = [b["callback_data"] for r in own_sh[0][2]["inline_keyboard"] for b in r]
    for must_act in ("c:v:admin_vpn", "c:unpause:admin_vpn", "c:reissueq:admin_vpn", "ep:del"):
        assert must_act in own_sh_cbs, f"Missing {must_act} in sharing alert: {own_sh_cbs}"

    notifs.clear()
    mod.run_notify(bot_conf, json.dumps({"event": "client_quota_warn", "target": "admin_vpn", "detail": "85:100"}))
    mod.run_notify(bot_conf, json.dumps({"event": "client_expire_warn", "target": "admin_vpn", "detail": "2:2027-01-01"}))
    mod.run_notify(bot_conf, json.dumps({"event": "client_keys_reissued", "target": "admin_vpn", "detail": "all_protocols"}))
    assert [n[0] for n in notifs] == [222, 222, 222], f"Client soft warnings should go only to bound user/admin 222: {notifs}"
    assert "85%" in notifs[0][1] and "2 дн." in notifs[1][1] and "Ключи доступа обновлены" in notifs[2][1]

    notifs.clear()
    mod.run_notify(bot_conf, json.dumps({"event": "service_restarted", "target": "angum-naive", "detail": "restarted_ok"}))
    assert len(notifs) == 1 and notifs[0][0] == 111 and "angum-naive" in notifs[0][1] and "Восстановлена" in notifs[0][1]
finally:
    mod.TelegramAPI.send_message = orig_sm
PY_TEST_V498
}

@test "v4.9.9 bot: interactive multi-layer healthcheck summary, layer drill-down, deep mode, daily autocheck toggle, Owner ACL & health_alert notify" {
    python3 - "${ANGUM_ROOT}/py/tg_bot.py" "$BOT_CONF" << 'PY_TEST_V499'
import importlib.util, json, sys

bot_py, bot_conf = sys.argv[1:3]
spec = importlib.util.spec_from_file_location("tg_bot", bot_py)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

cfg = dict(
    schema=1, token="12345:TEST_TOKEN_V499_0123456789",
    bot_username="angum_test_bot", owner_id=111, admins=[111, 222],
    admin_meta={"111": {"name": "Owner", "role": "owner"}, "222": {"name": "Admin", "role": "admin"}},
    notifications=True, invites={},
)
mod.save_bot_config(bot_conf, cfg)
bot = mod.AngumBot(bot_conf)

edited, alerts = [], []
bot.tg.edit_message = lambda cid, mid, txt, **kw: (edited.append((cid, mid, txt, kw)), {"ok": True})[1]
bot.tg.answer_callback = lambda cb_id, text="", show_alert=False: (alerts.append((cb_id, text, show_alert)), {"ok": True})[1]

daily_state = [False]
calls = []
def make_hc(mode):
    return dict(
        ok=True, mode=mode, version="v4.9.9", duration_ms=1450 if mode == "quick" else 9200,
        score=95, status="warn", counts=dict(ok=18, warn=1, fail=0, info=1),
        autofixable=True, daily_enabled=daily_state[0],
        layers=[
            dict(id="system", title="Система и ресурсы", short_title="Система", icon="🟢", status="ok", summary="RAM 22%, Диск 14.0 ГБ", counts=dict(ok=5, warn=0, fail=0, info=0),
                 checks=[dict(id="ram", name="Память RAM", status="ok", detail="занято 22%", autofixable=False)]),
            dict(id="configs", title="Конфиги и TLS", short_title="Конфиги/TLS", icon="🟡", status="warn", summary="angum.top (15 дн.)", counts=dict(ok=4, warn=1, fail=0, info=0),
                 checks=[dict(id="tls_main", name="TLS angum.top", status="warn", detail="истекает через 15 дн.", autofixable=False)]),
            dict(id="protocols", title="Входные протоколы", short_title="Протоколы", icon="🟢", status="ok", summary="AWG 3.1, NaiveProxy, Xray", counts=dict(ok=3, warn=0, fail=0, info=0), checks=[]),
            dict(id="tunnels", title="Туннели и маршрутизация", short_title="Туннели", icon="🟢", status="ok", summary="extwg1 40 мс", counts=dict(ok=2, warn=0, fail=0, info=0), checks=[]),
            dict(id="subs", title="Подписки и клиенты", short_title="Подписки", icon="🟢", status="ok", summary="10/10 OK", counts=dict(ok=2, warn=0, fail=0, info=0), checks=[]),
            dict(id="control", title="Бот, таймеры и защита", short_title="Бот/Защита", icon="🟢", status="ok", summary="без ошибок", counts=dict(ok=2, warn=0, fail=0, info=1), checks=[]),
        ],
    )

def fake_api(*args, **kw):
    calls.append(args)
    if args[0] == "healthcheck":
        return make_hc(args[1] if len(args) > 1 else "quick")
    if args[0] == "health-daily-set":
        daily_state[0] = (args[1] == "on")
        return dict(ok=True, daily_enabled=daily_state[0])
    if args[0] == "diag-fix":
        return dict(ok=True, issues=0, report="OK")
    return dict(ok=True)
bot.angum.api = fake_api

# 1. Admin (non-owner 222) is blocked from hl:* callbacks
bot.handle_callback({"id": "c_adm", "from": {"id": 222}, "message": {"chat": {"id": 222}, "message_id": 1}, "data": "hl:run:deep"})
assert any(a[2] is True and "Владельцу" in a[1] for a in alerts)

# 2. Owner opens m:diag -> runs quick healthcheck, renders 95/100 card with 6 layer buttons + Deep + Autofix + Daily toggle
edited.clear()
bot.handle_callback({"id": "c_d", "from": {"id": 111}, "message": {"chat": {"id": 111}, "message_id": 10}, "data": "m:diag"})
txt_sum = edited[-1][2]
cbs_sum = [b["callback_data"] for r in edited[-1][3]["reply_markup"]["inline_keyboard"] for b in r]
assert "95/100" in txt_sum and "E2E" in txt_sum
for must_cb in ("hl:cat:system", "hl:cat:configs", "hl:cat:protocols", "hl:cat:tunnels", "hl:cat:subs", "hl:cat:control", "hl:run:deep", "m:diagfix", "hl:daily:on"):
    assert must_cb in cbs_sum, f"Missing {must_cb} in {cbs_sum}"

# 3. Drill-down into configs layer uses cache (no extra API call!)
api_n_before = len(calls)
bot.handle_callback({"id": "c_cat", "from": {"id": 111}, "message": {"chat": {"id": 111}, "message_id": 10}, "data": "hl:cat:configs"})
assert len(calls) == api_n_before, "Drill-down should use cached health result!"
assert "TLS angum.top" in edited[-1][2] and "15 дн." in edited[-1][2]

# 4. Toggle quiet daily autocheck ON -> calls health-daily-set on and updates button to hl:daily:off
bot.handle_callback({"id": "c_t", "from": {"id": 111}, "message": {"chat": {"id": 111}, "message_id": 10}, "data": "hl:daily:on"})
assert daily_state[0] is True
assert "Тихий суточный авточек включён" in edited[-1][2]
cbs_after = [b["callback_data"] for r in edited[-1][3]["reply_markup"]["inline_keyboard"] for b in r]
assert "hl:daily:off" in cbs_after

# 5. Deep mode run
bot.handle_callback({"id": "c_deep", "from": {"id": 111}, "message": {"chat": {"id": 111}, "message_id": 10}, "data": "hl:run:deep"})
assert "E2E" in edited[-1][2]

# 6. run_notify handles health_alert -> Owner-only with score & action buttons
notifs = []
orig_sm = mod.TelegramAPI.send_message
mod.TelegramAPI.send_message = lambda self, cid, txt, reply_markup=None, parse_mode="HTML": (notifs.append((cid, txt, reply_markup)), {"ok": True, "result": {"message_id": 401}})[1]
try:
    mod.run_notify(bot_conf, json.dumps({"event": "health_alert", "target": "80:1:1", "detail": "🔴 TLS main: 3 дн. ; 🟡 NTP: off"}))
    assert len(notifs) == 1 and notifs[0][0] == 111
    assert "80/100" in notifs[0][1] and "TLS main" in notifs[0][1]
    n_cbs = [b["callback_data"] for r in notifs[0][2]["inline_keyboard"] for b in r]
    for want_cb in ("m:diag", "hl:fix:seamless", "m:diagfix", "ep:del"):
        assert want_cb in n_cbs, f"Missing {want_cb} in health_alert kb: {n_cbs}"
finally:
    mod.TelegramAPI.send_message = orig_sm
PY_TEST_V499
}

@test "v4.10.0 bot: client 'VPN not working?' + report, Owner broadcast (all & picked user), encrypted offsite backup to TG, and Audit Log with Admin alerts" {
    python3 - "${ANGUM_ROOT}/py/tg_bot.py" "$BOT_CONF" "$BATS_TEST_TMPDIR/audit_test.jsonl" "$BATS_TEST_TMPDIR/fake.enc" << 'PY_TEST_V410'
import importlib.util, json, os, sys

bot_py, bot_conf, audit_p, enc_f = sys.argv[1:5]
os.environ["ANGUM_AUDIT_LOG"] = audit_p

spec = importlib.util.spec_from_file_location("tg_bot", bot_py)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

cfg = dict(
    schema=1, token="12345:TEST_TOKEN_V410_0123456789",
    bot_username="angum_test_bot", owner_id=111, admins=[111, 222],
    admin_meta={"111": {"name": "Owner", "role": "owner"}, "222": {"name": "HelperAdmin", "role": "admin"}},
    notifications=True, invites={},
)
mod.save_bot_config(bot_conf, cfg)
bot = mod.AngumBot(bot_conf)

sent, edited, docs, alerts = [], [], [], []
bot.tg.send_message = lambda cid, txt, **kw: (sent.append((cid, txt, kw)), {"ok": True, "result": {"message_id": 100 + len(sent)}})[1]
bot.tg.edit_message = lambda cid, mid, txt, **kw: (edited.append((cid, mid, txt, kw)), {"ok": True})[1]
bot.tg.send_document = lambda cid, fp, caption="", filename="", reply_markup=None: (docs.append((cid, fp, caption, filename)), {"ok": True, "result": {"message_id": 500 + len(docs)}})[1]
bot.tg.answer_callback = lambda cb_id, text="", show_alert=False: (alerts.append((cb_id, text, show_alert)), {"ok": True})[1]

off_en = [False]
clients_db = dict(
    alice=dict(name="alice", paused=False, auto_paused_reason="", auto_resume_at=0, online=True, last_seen=0, active_ips_count=1,
               protocols=dict(awg=True, naive=True, xray=True, openflux=False), limit_gb=100, expire_date="", tg_id="555",
               traffic=dict(dl_bytes=0, ul_bytes=0, total_bytes=0)),
    bob=dict(name="bob", paused=True, auto_paused_reason="quota", auto_resume_at=0, online=False, last_seen=0, active_ips_count=0,
             protocols=dict(awg=True, naive=False, xray=False, openflux=False), limit_gb=50, expire_date="", tg_id="666",
             traffic=dict(dl_bytes=0, ul_bytes=0, total_bytes=0)),
)

def fake_api(*args, **kw):
    cmd = args[0]
    if cmd == "clients":
        return dict(ok=True, clients=list(clients_db.values()), openflux_installed=False)
    if cmd == "client-info":
        c = clients_db.get(args[1])
        return dict(ok=True, client=c, openflux_installed=False) if c else dict(ok=False, error="not found")
    if cmd == "healthcheck":
        return dict(ok=True, score=100, layers=[dict(id="protocols", checks=[]), dict(id="tunnels", checks=[])])
    if cmd == "client-delete":
        clients_db.pop(args[1], None)
        return dict(ok=True)
    if cmd == "offsite-backup-info":
        return dict(ok=True, enabled=off_en[0], has_key=True, last_sent_ts=0)
    if cmd == "offsite-backup-set":
        off_en[0] = (args[1] == "on")
        return dict(ok=True, enabled=off_en[0])
    if cmd == "offsite-backup-key":
        return dict(ok=True, key="SuperSecretKey1234567890ABCD", rotated=(args[1] == "rotate"))
    if cmd == "offsite-backup-run":
        with open(enc_f, "wb") as f:
            f.write(b"ENCRYPTED_AES256_BYTES")
        return dict(ok=True, path="/root/angum-backups/angum-backup-test.tar.gz", enc_path=enc_f, encrypted=True, size_bytes=22)
    return dict(ok=True)
bot.angum.api = fake_api

# 1. Client personal card has "🛠 Не работает VPN?", help shows checklist for active & pause reason for paused, report alerts Owner + cooldown
_, kb_me = bot.render_client_card("alice", for_client_self=True)
assert any(b.get("callback_data") == "me:help:alice" for r in kb_me["inline_keyboard"] for b in r)

edited.clear()
bot.handle_callback({"id": "c_h1", "from": {"id": 555}, "message": {"chat": {"id": 555}, "message_id": 1}, "data": "me:help:alice"})
assert "Профиль активен" in edited[-1][2] and any(b.get("callback_data") == "me:report:alice" for r in edited[-1][3]["reply_markup"]["inline_keyboard"] for b in r)

edited.clear()
bot.handle_callback({"id": "c_h2", "from": {"id": 666}, "message": {"chat": {"id": 666}, "message_id": 2}, "data": "me:help:bob"})
assert "на паузе" in edited[-1][2] and "исчерпана квота" in edited[-1][2]

sent.clear()
bot.handle_callback({"id": "c_r1", "from": {"id": 555, "first_name": "Alice"}, "message": {"chat": {"id": 555}, "message_id": 1}, "data": "me:report:alice"})
assert any(cid == 111 and "Запрос помощи" in t and "alice" in t for cid, t, _ in sent)
edited.clear()
bot.handle_callback({"id": "c_r2", "from": {"id": 555, "first_name": "Alice"}, "message": {"chat": {"id": 555}, "message_id": 1}, "data": "me:report:alice"})
assert "уже отправляли отчёт" in edited[-1][2]

# 2. Owner broadcast: (a) targeted single user (bc:pick:bob) and (b) ALL bound users (bc:all), Admin blocked from bc:*
bot.handle_callback({"id": "c_bca", "from": {"id": 222}, "message": {"chat": {"id": 222}, "message_id": 3}, "data": "bc:menu"})
assert any(a[2] is True and "Владельцу" in a[1] for a in alerts)

bot.handle_callback({"id": "c_bcp", "from": {"id": 111}, "message": {"chat": {"id": 111}, "message_id": 4}, "data": "bc:pick:bob"})
sent.clear()
bot.handle_message({"chat": {"type": "private", "id": 111}, "from": {"id": 111}, "text": "Привет, Боб!"})
assert any("Предпросмотр" in t and "bob" in t for cid, t, _ in sent if cid == 111)
sent.clear()
bot.handle_callback({"id": "c_bcs1", "from": {"id": 111}, "message": {"chat": {"id": 111}, "message_id": 5}, "data": "bc:send"})
assert [cid for cid, _, _ in sent] == [666] and "Привет, Боб!" in sent[0][1]

bot.handle_callback({"id": "c_bcall", "from": {"id": 111}, "message": {"chat": {"id": 111}, "message_id": 6}, "data": "bc:all"})
bot.handle_message({"chat": {"type": "private", "id": 111}, "from": {"id": 111}, "text": "Плановые работы"})
sent.clear()
bot.handle_callback({"id": "c_bcs2", "from": {"id": 111}, "message": {"chat": {"id": 111}, "message_id": 7}, "data": "bc:send"})
assert sorted(cid for cid, _, _ in sent) == [555, 666]

# 3. Encrypted offsite backup: toggle weekly, manual send to Owner (deletes temp .enc)
bot.handle_callback({"id": "c_os1", "from": {"id": 111}, "message": {"chat": {"id": 111}, "message_id": 8}, "data": "bkp:offsite:set:on"})
assert off_en[0] is True
docs.clear()
bot.handle_callback({"id": "c_os2", "from": {"id": 111}, "message": {"chat": {"id": 111}, "message_id": 8}, "data": "bkp:offsite:now"})
assert len(docs) == 1 and docs[0][0] == 111 and docs[0][3].endswith(".enc") and not os.path.exists(enc_f)

# 4. Audit log: Admin deletes bob -> Owner immediately alerted AND audit log records events
sent.clear()
bot.handle_callback({"id": "c_del", "from": {"id": 222}, "message": {"chat": {"id": 222}, "message_id": 9}, "data": "c:del:bob"})
assert any(cid == 111 and "Действие администратора" in t and "bob" in t for cid, t, _ in sent)
edited.clear()
bot.handle_callback({"id": "c_aud", "from": {"id": 111}, "message": {"chat": {"id": 111}, "message_id": 10}, "data": "aud:view:20"})
aud_txt = edited[-1][2]
assert "Журнал аудита" in aud_txt and "bob" in aud_txt and "HelperAdmin" in aud_txt
PY_TEST_V410
}

@test "v4.10.1 bot: targeted & seamless autofix UI with before/after score, warp_reprobed, angum_update_rollback & enriched angum_updated notifications" {
    python3 - "${ANGUM_ROOT}/py/tg_bot.py" "$BOT_CONF" << 'PY_TEST_V4101'
import importlib.util, json, sys

bot_py, bot_conf = sys.argv[1:3]
spec = importlib.util.spec_from_file_location("tg_bot", bot_py)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

cfg = dict(
    schema=1, token="12345:TEST_TOKEN_V4101_0123456789",
    bot_username="angum_test_bot", owner_id=111, admins=[111],
    admin_meta={"111": {"name": "Owner", "role": "owner"}},
    notifications=True, invites={},
)
mod.save_bot_config(bot_conf, cfg)
bot = mod.AngumBot(bot_conf)

edited = []
bot.tg.edit_message = lambda cid, mid, txt, **kw: (edited.append((cid, mid, txt, kw)), {"ok": True})[1]
bot.tg.answer_callback = lambda *a, **kw: {"ok": True}

hc_before = dict(
    ok=True, mode="deep", version="v4.10.1", duration_ms=1900, score=75, status="warn",
    counts=dict(ok=20, warn=3, fail=0, info=0), autofixable=True, daily_enabled=True,
    fix_plan=[
        dict(id="caddy_contract", title="Пересобрать Caddyfile", impact="seamless", impact_label="без разрыва"),
        dict(id="xray_tff", title="Включить trustedXForwardedFor", impact="restart", impact_label="рестарт Xray"),
    ],
    layers=[dict(id="configs", title="Конфиги и TLS", short_title="Конфиги/TLS", icon="🟡", status="warn", summary="2 предупр.", counts=dict(ok=4, warn=2, fail=0, info=0), checks=[])],
)
hc_after = dict(
    ok=True, mode="deep", version="v4.10.1", duration_ms=1800, score=100, status="ok",
    counts=dict(ok=23, warn=0, fail=0, info=0), autofixable=False, daily_enabled=True,
    fix_plan=[],
    layers=[dict(id="configs", title="Конфиги и TLS", short_title="Конфиги/TLS", icon="🟢", status="ok", summary="OK", counts=dict(ok=6, warn=0, fail=0, info=0), checks=[])],
)

af_calls = []
def fake_api(*args, **kw):
    if args[0] == "healthcheck":
        return hc_before
    if args[0] == "autofix":
        af_calls.append(args[1])
        return dict(ok=True, mode=args[1], steps=[dict(id="caddy_contract", title="Пересобрать Caddyfile", ok=True)], before=hc_before, after=hc_after)
    return dict(ok=True)
bot.angum.api = fake_api

bot.handle_callback({"id": "c1", "from": {"id": 111}, "message": {"chat": {"id": 111}, "message_id": 1}, "data": "m:diag"})
cbs = [b["callback_data"] for r in edited[-1][3]["reply_markup"]["inline_keyboard"] for b in r]
assert "hl:fix:targeted" in cbs and "hl:fix:seamless" in cbs

bot.handle_callback({"id": "c2", "from": {"id": 111}, "message": {"chat": {"id": 111}, "message_id": 1}, "data": "hl:fix:seamless"})
assert af_calls == ["seamless"]
assert "75/100 → <b>100/100</b>" in edited[-1][2] and "✅ Пересобрать Caddyfile" in edited[-1][2]

notifs = []
orig_sm = mod.TelegramAPI.send_message
mod.TelegramAPI.send_message = lambda self, cid, txt, reply_markup=None, parse_mode="HTML": (notifs.append((cid, txt, reply_markup)), {"ok": True, "result": {"message_id": 600 + len(notifs)}})[1]
try:
    mod.run_notify(bot_conf, json.dumps({"event": "warp_reprobed", "target": "162.159.193.5:2408", "detail": "188.114.97.1:2408|1520|24"}))
    mod.run_notify(bot_conf, json.dumps({"event": "angum_update_rollback", "target": "v4.10.2", "detail": "failed:angum-naive(:443)"}))
    mod.run_notify(bot_conf, json.dumps({"event": "angum_updated", "target": "v4.10.1", "detail": "from:v4.10.0|score:50->100|mig:[OK] Caddyfile обновлён"}))
    assert len(notifs) == 3 and all(n[0] == 111 for n in notifs)
    assert "1520 мс → 24 мс" in notifs[0][1] and "162.159.193.5:2408" in notifs[0][1]
    assert "автооткат" in notifs[1][1] and "angum-naive(:443)" in notifs[1][1]
    assert "v4.10.0" in notifs[2][1] and "50 → 100" in notifs[2][1] and "Caddyfile обновлён" in notifs[2][1]
finally:
    mod.TelegramAPI.send_message = orig_sm
PY_TEST_V4101
}

@test "v4.10.4 bot: persistent bottom menu (Owner/Admin/Client), multi-profile Мой профиль, Нет связи?, diagnostic header, no inline Меню, no AWG DNS, WARP result & Xray rot confirm" {
    python3 - "$ANGUM_ROOT/py/tg_bot.py" "$BATS_TEST_TMPDIR" << 'PY_BOT_4104'
import importlib.util, json, os, sys

bot_py, tmpd = sys.argv[1], sys.argv[2]
spec = importlib.util.spec_from_file_location("tg_bot", bot_py)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

cfg_p = os.path.join(tmpd, "bot.json")
with open(cfg_p, "w") as f:
    json.dump({"token": "123:TEST", "owner_id": 111, "admins": [111], "admin_meta": {"111": {"role": "owner"}}, "invites": {}}, f)

bot = mod.AngumBot(cfg_p, angum_bin="/bin/true")
sent, edited, deleted = [], [], []
bot.tg.send_message = lambda cid, txt, reply_markup=None, parse_mode="HTML": (sent.append((cid, txt, reply_markup)), {"ok": True, "result": {"message_id": len(sent)}})[1]
bot.tg.edit_message = lambda cid, mid, txt, reply_markup=None, parse_mode="HTML": (edited.append((cid, mid, txt, reply_markup)), {"ok": True})[1]
bot.tg.delete_message = lambda cid, mid: (deleted.append((cid, mid)), {"ok": True})[1]
bot.tg.answer_callback = lambda *a, **kw: {"ok": True}

def fake_api(cmd, *args, timeout=60):
    if cmd == "status":
        return {
            "ok": True, "version": "v4.10.4", "exit_ip": "1.2.3.4", "sites_exit_ip": "",
            "traffic_month": {"dl_bytes": 100, "ul_bytes": 50, "total_bytes": 150},
            "clients_unique_total": 2, "clients_unique_online": 1,
            "protocols": {
                "awg": {"installed": True, "active": True, "health": "ok", "health_note": ""},
                "naive": {"installed": True, "active": True, "health": "fail", "health_note": "E2E NaiveProxy (CONNECT)"},
                "xray": {"installed": True, "active": True, "health": "warn", "health_note": "Xray trustedXForwardedFor"},
                "openflux": {"installed": False},
            },
        }
    if cmd == "clients":
        return {"ok": True, "clients": [
            {"name": "p1", "tg_id": "777", "online": True, "paused": False},
            {"name": "p2", "tg_id": "777", "online": False, "paused": True},
        ]}
    if cmd == "client-info":
        nm = args[0]
        return {"ok": True, "client": {"name": nm, "tg_id": "777", "online": nm == "p1", "paused": nm == "p2", "last_seen": 1, "limit_gb": 0, "expire_date": "", "traffic": {}, "protocols": {"awg": True}}}
    if cmd == "awg-info":
        return {"ok": True, "installed": True, "active": True, "endpoint": "1.2.3.4", "port": 51820, "subnet": "10.90", "dns": "1.1.1.1", "s1": 1, "s2": 2, "s3": 3, "s4": 4, "jc": 4, "jmin": 8, "jmax": 80, "udp_gro": False}
    if cmd == "xray-info":
        return {"ok": True, "installed": True, "active": True, "version": "26.12.22", "domain": "xr.ex.org", "path": "/api/v2/sync-1", "cdn_domain": "", "cdn_path": "", "origin_key": "", "mode": "packet-up", "xmux": True, "clients_total": 2, "clients_online": 1, "clients_paused": 0}
    if cmd == "xray-rotate-paths":
        return {"ok": True, "installed": True, "active": True, "version": "26.12.22", "domain": "xr.ex.org", "path": "/api/v2/sync-2", "cdn_domain": "", "cdn_path": "", "origin_key": "", "mode": "packet-up", "xmux": True, "clients_total": 2, "clients_online": 1, "clients_paused": 0}
    if cmd == "tunnel-warp":
        return {"ok": True, "warp_message": "Подобран лучший Endpoint WARP: 162.159.192.1:2408 (45 мс)", "tunnels": {"warp": {"active": True}}}
    if cmd == "routing-status":
        return {"ok": True, "tunnels": {"warp": {"active": True}}}
    if cmd == "healthcheck":
        return {"ok": True, "layers": []}
    return {"ok": True}

bot.angum.api = fake_api

# 1. Diagnostic-grade header status in main panel
txt_m, kb_m = bot.render_main_panel(111)
assert "🔴 Сбой (E2E NaiveProxy (CONNECT))" in txt_m, txt_m
assert "🟡 Внимание (Xray trustedXForwardedFor)" in txt_m, txt_m

# 2. Persistent bottom keyboard for Owner on /start, and tapping 🏠 Главное меню deletes user message
sent.clear(); deleted.clear()
bot.handle_message({"message_id": 10, "chat": {"type": "private", "id": 111}, "from": {"id": 111}, "text": "/start"})
assert any(rm and rm.get("is_persistent") and rm.get("keyboard") == [[{"text": "🏠 Главное меню"}, {"text": "📖 Инструкции"}]] for _, _, rm in sent)
bot.handle_message({"message_id": 11, "chat": {"type": "private", "id": 111}, "from": {"id": 111}, "text": "🏠 Главное меню"})
assert (111, 11) in deleted

# 3. Client (777) with TWO profiles gets persistent bottom bar (👤 Мой профиль + 🛠 Нет связи?)
#    and tapping 👤 Мой профиль lists both profiles, selecting one shows ⬅️ Все мои профили & 🛠 Нет связи?
sent.clear(); deleted.clear()
bot.handle_message({"message_id": 20, "chat": {"type": "private", "id": 777}, "from": {"id": 777}, "text": "👤 Мой профиль"})
assert (777, 20) in deleted
assert any(rm and rm.get("is_persistent") and rm.get("keyboard") == [[{"text": "👤 Мой профиль"}, {"text": "📖 Инструкции"}]] for _, _, rm in sent)
last_kb = sent[-1][2]["inline_keyboard"]
cbs = [b["callback_data"] for r in last_kb for b in r]
assert "me:v:p1" in cbs and "me:v:p2" in cbs, cbs

edited.clear()
bot.handle_callback({"id": "c_p1", "from": {"id": 777}, "message": {"chat": {"id": 777}, "message_id": 5}, "data": "me:v:p1"})
p1_btns = [(b["text"], b["callback_data"]) for r in edited[-1][3]["inline_keyboard"] for b in r]
assert ("🛠 Нет связи?", "me:help:p1") in p1_btns
assert ("⬅️ Все мои профили", "me:home") in p1_btns

# 4. No 🧭 DNS in AWG menu & no 🏠 Меню button
awg_t, awg_kb = bot.render_awg_menu()
assert "DNS:" not in awg_t
awg_cbs = [b["callback_data"] for r in awg_kb["inline_keyboard"] for b in r]
assert "awg:dns" not in awg_cbs and "m:home" not in awg_cbs

# 5. WARP reprobe displays warp_message at the top of tunnels menu
edited.clear()
bot.handle_callback({"id": "c_w", "from": {"id": 111}, "message": {"chat": {"id": 111}, "message_id": 6}, "data": "tun:warpa:reprobe"})
assert "162.159.192.1:2408 (45 мс)" in edited[-1][2], edited[-1][2]
PY_BOT_4104
}

@test "v4.10.5 bot: client bottom Инструкции, clean client list names, clean Xray header + TLS certs + fp selector, no guides GitHub sync button, Watchdog menu in Maintenance & /start menu button" {
    python3 - "$ANGUM_ROOT/py/tg_bot.py" "$BATS_TEST_TMPDIR" << 'PY_BOT_4105'
import importlib.util, json, os, sys

bot_py, tmpd = sys.argv[1], sys.argv[2]
spec = importlib.util.spec_from_file_location("tg_bot", bot_py)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

cfg_p = os.path.join(tmpd, "bot.json")
with open(cfg_p, "w") as f:
    json.dump({"token": "123:TEST", "owner_id": 111, "admins": [111], "admin_meta": {"111": {"role": "owner"}}, "invites": {}}, f)

bot = mod.AngumBot(cfg_p, angum_bin="/bin/true")
sent, edited, deleted, api_calls = [], [], [], []
bot.tg.send_message = lambda cid, txt, reply_markup=None, parse_mode="HTML": (sent.append((cid, txt, reply_markup)), {"ok": True, "result": {"message_id": len(sent)}})[1]
bot.tg.edit_message = lambda cid, mid, txt, reply_markup=None, parse_mode="HTML": (edited.append((cid, mid, txt, reply_markup)), {"ok": True})[1]
bot.tg.delete_message = lambda cid, mid: (deleted.append((cid, mid)), {"ok": True})[1]
bot.tg.answer_callback = lambda *a, **kw: {"ok": True}

def fake_api(cmd, *args, timeout=60):
    api_calls.append((cmd, args))
    if cmd == "clients":
        return {"ok": True, "clients": [
            {"name": "alice", "tg_id": "777", "online": True, "paused": False, "traffic": {"total_bytes": 5368709120}},
            {"name": "bob", "tg_id": "", "online": False, "paused": True, "traffic": {"total_bytes": 1048576}},
        ]}
    if cmd == "xray-info":
        return {
            "ok": True, "installed": True, "active": True, "version": "26.12.22",
            "domain": "a.ex.org", "path": "/api/v2/secret-path-999",
            "cdn_domain": "cdn.ex.org", "cdn_path": "/api/v2/edge-secret",
            "origin_key": "TopSecretKey777", "origin_key_enabled": True,
            "mode": "packet-up", "xmux": True, "fp": "chrome",
            "cert_direct_msg": "действителен 82 дн.", "cert_cdn_msg": "действителен 60 дн.",
            "clients_total": 2, "clients_online": 1, "clients_paused": 0,
        }
    if cmd == "xray-fp":
        return {
            "ok": True, "installed": True, "active": True, "version": "26.12.22",
            "domain": "a.ex.org", "path": "/api/v2/secret-path-999",
            "cdn_domain": "", "cdn_path": "", "origin_key": "", "origin_key_enabled": False,
            "mode": "packet-up", "xmux": True, "fp": args[0],
            "cert_direct_msg": "действителен 82 дн.", "cert_cdn_msg": "",
            "clients_total": 2, "clients_online": 1, "clients_paused": 0,
        }
    if cmd == "sb-eng-info":
        return {"ok": True, "singbox_version": "1.12", "urltest_interval": "60s", "urltest_tolerance": 100, "client_dns": "1.1.1.1", "srs_count": 13, "geoblock_domains": 1000, "torrent_block": True, "watchdog_active": True, "geo_autoupdate_active": True}
    if cmd in ("watchdog-info", "watchdog-set"):
        iv = int(args[1]) if (cmd == "watchdog-set" and len(args) > 1 and str(args[1]).isdigit()) else 2
        return {
            "ok": True, "active": True, "enabled": True, "interval_min": iv,
            "daily_health_active": True, "last_run_ts": 1798731635,
            "warp_enabled": True, "warp_window_bad": 1, "warp_window_len": 6,
            "warp_cooldown_rem_min": 0, "fail_counters": {}, "last_health_score": 100,
            "notifications_always_on": True, "recent_logs": ["Jan 01 12:00:00 vps angum-watchdog: OK"],
        }
    return {"ok": True}

bot.angum.api = fake_api

# 1. Client list buttons show online/paused icon + name ONLY (no traffic in parentheses!)
_, cl_kb = bot.render_clients_page(111)
cl_texts = [b["text"] for r in cl_kb["inline_keyboard"] for b in r]
assert "🟢 alice" in cl_texts and "⏸ bob" in cl_texts, cl_texts
assert not any("GiB" in t or "MiB" in t for t in cl_texts), cl_texts

# 2. Client tapping 📖 Инструкции deletes user message and opens guides menu (no GitHub sync button!)
sent.clear(); deleted.clear()
bot.handle_message({"message_id": 55, "chat": {"type": "private", "id": 777}, "from": {"id": 777}, "text": "📖 Инструкции"})
assert (777, 55) in deleted
assert "Инструкции по подключению" in sent[-1][1]
_, g_owner_kb = bot.render_guides_menu(back="home", is_owner=True)
assert not any("gd:sync" in b.get("callback_data", "") for r in g_owner_kb["inline_keyboard"] for b in r)

# 3. Xray menu hides secret path & X-Origin-Key value, displays TLS cert expiry & fp selector
xr_txt, xr_kb = bot.render_xray_menu()
assert "secret-path-999" not in xr_txt and "edge-secret" not in xr_txt and "TopSecretKey777" not in xr_txt, xr_txt
assert "🟢 включена" in xr_txt and "действителен 82 дн." in xr_txt and "действителен 60 дн." in xr_txt, xr_txt
assert "TLS fp: <b>chrome</b>" in xr_txt
xr_cbs = [b["callback_data"] for r in xr_kb["inline_keyboard"] for b in r]
assert "xr:fpm" in xr_cbs

edited.clear()
bot.handle_callback({"id": "c_fpm", "from": {"id": 111}, "message": {"chat": {"id": 111}, "message_id": 1}, "data": "xr:fpm"})
fp_cbs = [b["callback_data"] for r in edited[-1][3]["inline_keyboard"] for b in r]
assert set(["xr:fp:chrome", "xr:fp:firefox", "xr:fp:safari", "xr:fp:ios", "xr:fp:edge", "xr:fp:randomized"]).issubset(set(fp_cbs))
bot.handle_callback({"id": "c_fp", "from": {"id": 111}, "message": {"chat": {"id": 111}, "message_id": 1}, "data": "xr:fp:firefox"})
assert ("xray-fp", ("firefox",)) in api_calls

# 4. Watchdog moved out of Sing-box Engineering into Maintenance -> Watchdog menu with interval & notifications always ON
sbe_txt, sbe_kb = bot.render_sb_eng_menu()
assert "Watchdog" not in sbe_txt
assert not any("sbe:wd" in b["callback_data"] for r in sbe_kb["inline_keyboard"] for b in r)

_, mnt_kb = bot.render_maintenance_menu()
assert any(b["callback_data"] == "wd:menu" for r in mnt_kb["inline_keyboard"] for b in r)

wd_txt, wd_kb = bot.render_watchdog_menu()
assert "Всегда включены" in wd_txt and "100/100" in wd_txt and "1/6" in wd_txt, wd_txt
wd_cbs = [b["callback_data"] for r in wd_kb["inline_keyboard"] for b in r]
assert "wd:int" in wd_cbs and "wd:set:run" in wd_cbs and "wd:set:warp-reset" in wd_cbs

edited.clear()
bot.handle_callback({"id": "c_wdi", "from": {"id": 111}, "message": {"chat": {"id": 111}, "message_id": 2}, "data": "wd:int"})
int_cbs = [b["callback_data"] for r in edited[-1][3]["inline_keyboard"] for b in r]
assert set(["wd:set:interval:1", "wd:set:interval:2", "wd:set:interval:5", "wd:set:interval:10"]).issubset(set(int_cbs))
bot.handle_callback({"id": "c_wds", "from": {"id": 111}, "message": {"chat": {"id": 111}, "message_id": 2}, "data": "wd:set:interval:5"})
assert ("watchdog-set", ("interval", "5")) in api_calls

# 5. TelegramAPI exposes set_my_commands & set_chat_menu_button for /start Menu button
assert hasattr(bot.tg, "set_my_commands") and hasattr(bot.tg, "set_chat_menu_button")
PY_BOT_4105
}

@test "v4.10.6 bot: Owner/Admin bottom Инструкции, no duplicate inline Инструкции, Logs & Audit moved to Watchdog, and Client<->Owner contextual chat with screenshots & swipe-reply" {
    python3 - "$ANGUM_ROOT/py/tg_bot.py" "$BATS_TEST_TMPDIR" << 'PY_BOT_4106'
import importlib.util, json, os, sys

bot_py, tmpd = sys.argv[1], sys.argv[2]
spec = importlib.util.spec_from_file_location("tg_bot", bot_py)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

os.environ["ANGUM_AUDIT_LOG"] = os.path.join(tmpd, "audit.jsonl")
cfg_p = os.path.join(tmpd, "bot.json")
with open(cfg_p, "w") as f:
    json.dump({
        "token": "123:TEST", "owner_id": 111, "admins": [111, 222],
        "admin_meta": {"111": {"role": "owner", "name": "Boss"}, "222": {"role": "admin", "name": "Mod"}},
        "invites": {},
    }, f)

bot = mod.AngumBot(cfg_p, angum_bin="/bin/true")
sent, photos, edited, deleted = [], [], [], []
def _fake_send(cid, txt, reply_markup=None, parse_mode="HTML"):
    mid = 100 + len(sent) + len(photos)
    sent.append((cid, txt, reply_markup, mid))
    return {"ok": True, "result": {"message_id": mid}}
def _fake_photo(cid, file_id, caption="", reply_markup=None):
    mid = 100 + len(sent) + len(photos)
    photos.append((cid, file_id, caption, reply_markup, mid))
    return {"ok": True, "result": {"message_id": mid}}

bot.tg.send_message = _fake_send
bot.tg.send_photo_id = _fake_photo
bot.tg.edit_message = lambda cid, mid, txt, reply_markup=None, parse_mode="HTML": (edited.append((cid, mid, txt, reply_markup)), {"ok": True})[1]
bot.tg.delete_message = lambda cid, mid: (deleted.append((cid, mid)), {"ok": True})[1]
bot.tg.answer_callback = lambda *a, **kw: {"ok": True}

def fake_api(cmd, *args, timeout=60):
    if cmd == "clients":
        return {"ok": True, "clients": [
            {"name": "alice", "tg_id": "777", "online": True, "paused": False},
            {"name": "boss_vpn", "tg_id": "111", "online": True, "paused": False},
            {"name": "mod_vpn", "tg_id": "222", "online": False, "paused": False},
        ]}
    if cmd == "client-info":
        nm = args[0]
        return {"ok": True, "client": {
            "name": nm, "tg_id": "777" if nm == "alice" else "111",
            "online": True, "paused": False, "last_seen": 1,
            "limit_gb": 100, "expire_date": "2027-05-01",
            "traffic": {"total_bytes": 10737418240, "dl_bytes": 8589934592, "ul_bytes": 2147483648},
            "protocols": {"awg": True, "naive": True},
        }}
    if cmd == "watchdog-info":
        return {"ok": True, "active": True, "interval_min": 2, "daily_health_active": True, "last_run_ts": 1798731635, "warp_enabled": False, "fail_counters": {}, "recent_logs": []}
    return {"ok": True}

bot.angum.api = fake_api

assert bot.bottom_reply_kb(111)["keyboard"] == [[{"text": "🏠 Главное меню"}, {"text": "📖 Инструкции"}]]
assert bot.bottom_reply_kb(222)["keyboard"] == [[{"text": "🏠 Главное меню"}, {"text": "📖 Инструкции"}]]
assert bot.bottom_reply_kb(777)["keyboard"] == [[{"text": "👤 Мой профиль"}, {"text": "📖 Инструкции"}]]

sent.clear(); deleted.clear()
bot.handle_message({"message_id": 15, "chat": {"type": "private", "id": 111}, "from": {"id": 111}, "text": "📖 Инструкции"})
assert (111, 15) in deleted and "Инструкции по подключению" in sent[-1][1]

for uid_t in (111, 222):
    mkb = bot.main_menu_kb(uid_t)
    assert not any("gd:menu" in b.get("callback_data", "") for r in mkb["inline_keyboard"] for b in r)
_, card_kb = bot.render_client_card("alice", for_client_self=True, viewer_is_admin=False)
card_cbs = [b["callback_data"] for r in card_kb["inline_keyboard"] for b in r]
assert not any("gd:menu" in c for c in card_cbs), card_cbs
assert "me:msg:alice" in card_cbs, card_cbs

_, mnt_kb = bot.render_maintenance_menu()
mnt_cbs = [b["callback_data"] for r in mnt_kb["inline_keyboard"] for b in r]
assert "log:menu" not in mnt_cbs and "aud:view:20" not in mnt_cbs and "wd:menu" in mnt_cbs

_, wd_kb = bot.render_watchdog_menu()
wd_cbs = [b["callback_data"] for r in wd_kb["inline_keyboard"] for b in r]
assert "log:menu" in wd_cbs and "aud:view:20" in wd_cbs

edited.clear()
bot.handle_callback({"id": "c_log", "from": {"id": 111}, "message": {"chat": {"id": 111}, "message_id": 5}, "data": "log:menu"})
assert any(b["callback_data"] == "wd:menu" for r in edited[-1][3]["inline_keyboard"] for b in r)
_, aud_kb = bot.render_audit_log_menu()
assert any(b["callback_data"] == "wd:menu" for r in aud_kb["inline_keyboard"] for b in r)

sent.clear(); photos.clear()
bot.handle_callback({"id": "c_msg", "from": {"id": 777}, "message": {"chat": {"id": 777}, "message_id": 20}, "data": "me:msg:alice"})
assert 777 in bot.states and bot.states[777]["step"] == "client_chat_msg"

bot.handle_message({
    "message_id": 21, "chat": {"type": "private", "id": 777},
    "from": {"id": 777, "username": "alice_tg", "first_name": "Alice"},
    "photo": [{"file_id": "small_1"}, {"file_id": "big_photo_999"}],
    "caption": "YouTube не грузится на Naive",
})
assert len(photos) == 1
p_cid, p_fid, p_cap, p_kb, owner_mid = photos[0]
assert p_cid == 111 and p_fid == "big_photo_999"
assert "alice" in p_cap and "@alice_tg" in p_cap and "100 GiB" in p_cap and "YouTube не грузится на Naive" in p_cap
p_cbs = [b["callback_data"] for r in p_kb["inline_keyboard"] for b in r]
assert "chat:reply:777:alice" in p_cbs and "c:v:alice" in p_cbs
assert owner_mid in bot.reply_map and bot.reply_map[owner_mid]["tg_id"] == 777

sent.clear()
bot.handle_message({
    "message_id": 30, "chat": {"type": "private", "id": 111},
    "from": {"id": 111},
    "reply_to_message": {"message_id": owner_mid},
    "text": "Попробуйте переключиться на XHTTP",
})
cli_msgs = [x for x in sent if x[0] == 777]
assert cli_msgs and "Попробуйте переключиться на XHTTP" in cli_msgs[0][1]
cli_reply_cbs = [b["callback_data"] for r in cli_msgs[0][2]["inline_keyboard"] for b in r]
assert "me:msg:alice" in cli_reply_cbs

ans = []
bot.tg.answer_callback = lambda cid, t="", show_alert=False: (ans.append((t, show_alert)), {"ok": True})[1]
bot.handle_callback({"id": "c_forbid", "from": {"id": 222}, "message": {"chat": {"id": 222}, "message_id": 9}, "data": "chat:reply:777:alice"})
assert ans and ans[-1][1] is True
PY_BOT_4106
}

@test "v4.10.8 bot: Watchdog wd: Owner-only ACL, streaming download_file size cap & runtime cache TTL pruning" {
    python3 - "$ANGUM_ROOT/py/tg_bot.py" "$BATS_TEST_TMPDIR" << 'PY_BOT_4108'
import importlib.util, json, os, sys, time

bot_py, tmpd = sys.argv[1], sys.argv[2]
spec = importlib.util.spec_from_file_location("tg_bot", bot_py)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

cfg_p = os.path.join(tmpd, "bot.json")
with open(cfg_p, "w") as f:
    json.dump({
        "token": "123:TEST", "owner_id": 111, "admins": [111, 222],
        "admin_meta": {"111": {"role": "owner"}, "222": {"role": "admin"}},
        "invites": {},
    }, f)

bot = mod.AngumBot(cfg_p, angum_bin="/bin/true")
api_hits, alerts = [], []
bot.tg.answer_callback = lambda cid, t="", show_alert=False: (alerts.append((t, show_alert)), {"ok": True})[1]
bot.angum.api = lambda cmd, *a, **kw: (api_hits.append((cmd, a)), {"ok": True})[1]

bot.handle_callback({"id": "c1", "from": {"id": 222}, "message": {"chat": {"id": 222}, "message_id": 1}, "data": "wd:set:off"})
assert not api_hits, f"ACL bypass! Admin executed: {api_hits}"
assert alerts and alerts[-1][1] is True and "Owner" in alerts[-1][0]

bot.tg.call = lambda m, p=None, timeout=15: {"ok": True, "result": {"file_path": "docs/huge.zip", "file_size": 50 * 1024 * 1024}}
dst = os.path.join(tmpd, "huge.zip")
assert bot.tg.download_file("fid_huge", dst, max_bytes=25 * 1024 * 1024) is False
assert not os.path.exists(dst)

now_i = int(time.time())
for i in range(600):
    bot.chat_cooldowns[i] = now_i - (90000 if i < 200 else 10)
    bot.states[i] = {"step": "x"}
    bot.bottom_kb_sent.add((i, False))
for i in range(600, 1200):
    bot.bottom_kb_sent.add((i, False))
bot._prune_runtime_caches(now_i)
assert len(bot.chat_cooldowns) == 400 and 0 not in bot.chat_cooldowns
assert len(bot.states) == 200
assert len(bot.bottom_kb_sent) == 0
PY_BOT_4108
}
