load test_helper

setup() {
    setup_angum_env
    export BOT_CONF="$BATS_TEST_TMPDIR/bot.json"
    export ANGUM_CLIENT_META="$CLIENT_META"
}

@test "tg_bot.py --pair automatically captures Owner ID via one-time code and rejects unauthenticated strangers" {
    python3 - "${ANGUM_ROOT}/py/tg_bot.py" "$BOT_CONF" << 'PY_TEST_PAIR'
import http.server, json, os, subprocess, sys, threading

bot_py, bot_conf = sys.argv[1], sys.argv[2]
sent_msgs = []
state = {"pair_code": "", "sent_updates": False}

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
                                "from": {"id": 777777, "first_name": "Stranger"},
                                "text": "/start"
                            }
                        },
                        {
                            "update_id": 101,
                            "message": {
                                "chat": {"id": 111222, "type": "private"},
                                "from": {"id": 111222, "first_name": "Mikhail", "username": "mikhail_dev"},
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

env = dict(os.environ, ANGUM_TG_API_BASE=f"http://127.0.0.1:{port}")
proc = subprocess.Popen(
    [sys.executable, "-u", bot_py, "--pair", "--token", "12345:TEST_TOKEN_ABCDEF0123456789", "--mode", "owner", "--timeout", "15", "--config", bot_conf],
    stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env
)
for ln in proc.stdout:
    if ln.startswith("PAIR_CODE="):
        state["pair_code"] = ln.split("=", 1)[1].strip()
proc.wait(timeout=15)
srv.shutdown()

assert proc.returncode == 0, f"pair failed: rc={proc.returncode}, stderr={proc.stderr.read()}"
cfg = json.load(open(bot_conf, "r", encoding="utf-8"))
assert cfg["owner_id"] == 111222
assert cfg["admins"] == [111222]
assert 777777 not in cfg["admins"]
assert cfg["bot_username"] == "angum_test_bot"
assert any(m["chat_id"] == 111222 and "Владельцем" in m["text"] for m in sent_msgs)
assert any(m["chat_id"] == 777777 and "ожидает подтверждения" in m["text"] for m in sent_msgs)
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
    awg_conf_path="", awg_vpn_uri="vpn://dummy", naive_uri="naive+https://ivan:pw@test.org:443", openflux_uri="",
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

@test "tg_bot.py --notify delivers quota alert to all admins and to affected bound client" {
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
assert ids == [111, 222, 555], f"Expected [111, 222, 555], got {ids}"
PY_TEST_NOTIFY
}
