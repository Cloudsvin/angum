#!/bin/bash
# Angum — Unified Clients, Quotas, Subscriptions & Traffic Accounting

_modify_client_traffic_db() {
    local mode="$1" # pop | clear_awg | clear_naive
    local arg="${2:-}"
    local db_path="$WORKDIR/client_traffic.json"
    [ -f "$db_path" ] || return 0

    (
        flock -w 10 202 || exit 0
        python3 - "$db_path" "$mode" "$arg" << 'PY_EOF' 2>/dev/null || true
import sys, os, json, tempfile

db_path, mode, arg = sys.argv[1:4]
if not os.path.exists(db_path):
    sys.exit(0)
with open(db_path, "r", encoding="utf-8") as f:
    db = json.load(f)

if mode == "pop" and arg:
    db.get("clients", {}).pop(arg, None)
elif mode == "clear_naive":
    db["naive_boot_id"] = ""
    for c in db.get("clients", {}).values():
        for k in ("naive_month_dl", "naive_month_ul", "naive_seen_dl", "naive_seen_ul",
                  "naive_active", "naive_last_seen"):
            if k in c:
                c[k] = 0
elif mode == "clear_awg":
    for c in db.get("clients", {}).values():
        for k in ("awg_month_dl", "awg_month_ul", "awg_seen_dl", "awg_seen_ul", "awg_last_seen"):
            if k in c:
                c[k] = 0
elif mode == "clear_openflux":
    for c in db.get("clients", {}).values():
        for k in ("of_month_dl", "of_month_ul", "of_seen_dl", "of_seen_ul",
                  "of_seen_in", "of_seen_out", "of_active", "of_last_seen"):
            if k in c:
                c[k] = 0
        if "of_boot_id" in c:
            c["of_boot_id"] = ""

fd, tmp_p = tempfile.mkstemp(dir=os.path.dirname(db_path) or ".", prefix=".traffic.tmp.")
try:
    with os.fdopen(fd, "w", encoding="utf-8") as wf:
        json.dump(db, wf, indent=2, ensure_ascii=False)
    os.chmod(tmp_p, 0o600)
    os.replace(tmp_p, db_path)
except Exception:
    try:
        os.unlink(tmp_p)
    except OSError:
        pass
    raise
PY_EOF
    ) 202>"${TRAFFIC_LOCK:-/run/angum-traffic.lock}"
}

setup_traffic_accounting() {
    local force="${1:-0}"
    mkdir -p "$WORKDIR" "$NAIVE_DIR"

    if [ "$force" != "1" ] && [ -x "$WORKDIR/traffic_flush.sh" ] && \
       grep -q "angum-limit-actions" "$WORKDIR/traffic_flush.sh" 2>/dev/null && \
       [ -f /etc/systemd/system/angum-traffic.timer ]; then
        return 0
    fi

    ensure_openflux_stats_nft

    write_atomic "$WORKDIR/traffic_flush.sh" 700 << 'EOF'
#!/bin/bash
TRAFFIC_LOCK="/run/angum-traffic.lock"
exec 202>"$TRAFFIC_LOCK"
flock -w 10 202 || exit 0

WORKDIR="/opt/angum"
TRAFFIC_STATE="$WORKDIR/traffic_state.conf"
CLIENT_DB="$WORKDIR/client_traffic.json"
WG_CONF="/etc/amnezia/amneziawg/wg0.conf"
NAIVE_USERS="$WORKDIR/naive/users.conf"
NAIVE_STATS="/run/angum-naive-stats.json"
OF_CLIENTS_DIR="/var/lib/angum-openflux/clients"

[ -x "$WORKDIR/openflux_stats_nft.sh" ] && "$WORKDIR/openflux_stats_nft.sh" >/dev/null 2>&1 || true

python3 - "$WG_CONF" "$NAIVE_USERS" "$NAIVE_STATS" "$OF_CLIENTS_DIR" "$CLIENT_DB" "$TRAFFIC_STATE" << 'PY_EOF'
import sys, os, re, json, time, hashlib, subprocess, datetime

wg_conf, naive_users, naive_stats_path, of_clients_dir, db_path, state_conf = sys.argv[1:7]
cur_ym = datetime.datetime.now().strftime("%Y-%m")
now_ts = int(time.time())

db = {
    "schema": 4,
    "ym": cur_ym,
    "naive_boot_id": "",
    "clients": {}
}

def make_empty_client():
    return {
        "awg_month_dl": 0, "awg_month_ul": 0,
        "awg_seen_dl": 0,  "awg_seen_ul": 0,
        "naive_month_dl": 0, "naive_month_ul": 0,
        "naive_seen_dl": 0,  "naive_seen_ul": 0,
        "naive_active": 0,
        "awg_last_seen": 0, "naive_last_seen": 0,
        "of_month_dl": 0, "of_month_ul": 0,
        "of_seen_dl": 0,  "of_seen_ul": 0,
        "of_seen_in": 0,  "of_seen_out": 0,
        "of_boot_id": "",
        "of_active": 0, "of_last_seen": 0
    }

if os.path.exists(db_path):
    try:
        with open(db_path, "r", encoding="utf-8") as f:
            loaded = json.load(f)
        if isinstance(loaded, dict):
            same_month = (loaded.get("ym") == cur_ym)
            db["naive_boot_id"] = str(loaded.get("naive_boot_id", ""))
            for c_k, c_v in loaded.get("clients", {}).items():
                rec = make_empty_client()
                for k in ("awg_last_seen", "naive_last_seen", "of_last_seen",
                          "awg_seen_dl", "awg_seen_ul", "naive_seen_dl", "naive_seen_ul",
                          "of_seen_dl", "of_seen_ul", "of_seen_in", "of_seen_out"):
                    rec[k] = int(c_v.get(k, 0) or 0)
                rec["of_boot_id"] = str(c_v.get("of_boot_id", "") or "")
                if same_month:
                    for k in ("awg_month_dl", "awg_month_ul", "naive_month_dl", "naive_month_ul",
                              "of_month_dl", "of_month_ul"):
                        rec[k] = int(c_v.get(k, 0) or 0)
                db["clients"][c_k] = rec
    except Exception:
        pass

clients = db["clients"]

def ensure_client(c):
    if c not in clients:
        clients[c] = make_empty_client()
    return clients[c]

pub_to_client = {}
if os.path.exists(wg_conf):
    cur_c = None
    with open(wg_conf, "r", encoding="utf-8", errors="ignore") as f:
        for line in f:
            s = line.strip()
            if s.startswith("# Client:"):
                raw = s.split(":", 1)[1].strip()
                if raw.endswith("[PAUSED]"):
                    raw = raw[:-8].strip()
                if raw:
                    cur_c = raw
                    ensure_client(cur_c)
            elif "PublicKey" in s and "=" in s and cur_c:
                pk = s.split("=", 1)[1].strip()
                pub_to_client[pk] = cur_c
                cur_c = None

valid_naive_users = set()
if os.path.exists(naive_users):
    with open(naive_users, "r", encoding="utf-8", errors="ignore") as f:
        for line in f:
            s = line.strip()
            if not s or ":" not in s:
                continue
            u = s.split(":", 1)[0]
            if u.startswith("#PAUSED#"):
                u = u[8:]
            if u and not u.startswith("#"):
                valid_naive_users.add(u)
                ensure_client(u)

if os.path.exists("/sys/class/net/wg0"):
    try:
        out = subprocess.check_output(["awg", "show", "wg0", "transfer"], stderr=subprocess.DEVNULL, text=True)
        for line in out.splitlines():
            parts = line.split()
            if len(parts) >= 3 and parts[0] in pub_to_client:
                c_rec = ensure_client(pub_to_client[parts[0]])
                live_ul = int(parts[1])
                live_dl = int(parts[2])
                delta_dl = (live_dl - c_rec["awg_seen_dl"]) if live_dl >= c_rec["awg_seen_dl"] else live_dl
                delta_ul = (live_ul - c_rec["awg_seen_ul"]) if live_ul >= c_rec["awg_seen_ul"] else live_ul
                c_rec["awg_month_dl"] += delta_dl
                c_rec["awg_month_ul"] += delta_ul
                c_rec["awg_seen_dl"] = live_dl
                c_rec["awg_seen_ul"] = live_ul

        hs_out = subprocess.check_output(["awg", "show", "wg0", "latest-handshakes"], stderr=subprocess.DEVNULL, text=True)
        for line in hs_out.splitlines():
            parts = line.split()
            if len(parts) >= 2 and parts[0] in pub_to_client:
                hs_ts = int(parts[1])
                if hs_ts > 0:
                    c_rec = ensure_client(pub_to_client[parts[0]])
                    if hs_ts > c_rec["awg_last_seen"]:
                        c_rec["awg_last_seen"] = hs_ts
    except Exception:
        pass

for c_rec in clients.values():
    c_rec["naive_active"] = 0
    c_rec["of_active"] = 0

if os.path.exists(naive_stats_path):
    try:
        with open(naive_stats_path, "r", encoding="utf-8") as nf:
            ns = json.load(nf)
        pid = int(ns.get("pid", 0) or 0)
        start_ts = int(ns.get("start_ts", 0) or 0)
        boot_id = f"{pid}:{start_ts}"
        proc_alive = False
        if pid > 0:
            try:
                os.kill(pid, 0)
                proc_alive = True
            except OSError:
                proc_alive = False

        if boot_id != db["naive_boot_id"]:
            for c_rec in clients.values():
                c_rec["naive_seen_dl"] = 0
                c_rec["naive_seen_ul"] = 0
            db["naive_boot_id"] = boot_id

        for u, u_rec in ns.get("users", {}).items():
            if os.path.exists(naive_users) and u not in valid_naive_users:
                continue
            c_rec = ensure_client(u)
            live_dl = int(u_rec.get("dl", 0) or 0)
            live_ul = int(u_rec.get("ul", 0) or 0)
            delta_dl = (live_dl - c_rec["naive_seen_dl"]) if live_dl >= c_rec["naive_seen_dl"] else live_dl
            delta_ul = (live_ul - c_rec["naive_seen_ul"]) if live_ul >= c_rec["naive_seen_ul"] else live_ul
            c_rec["naive_month_dl"] += delta_dl
            c_rec["naive_month_ul"] += delta_ul
            c_rec["naive_seen_dl"] = live_dl
            c_rec["naive_seen_ul"] = live_ul
            c_rec["naive_active"] = int(u_rec.get("active", 0) or 0) if proc_alive else 0
            ls_ts = int(u_rec.get("last_seen", 0) or 0)
            if ls_ts > c_rec["naive_last_seen"]:
                c_rec["naive_last_seen"] = ls_ts
    except Exception:
        pass

def parse_u64(s):
    try:
        v = int(s)
        return v if 0 <= v < (1 << 62) else 0
    except Exception:
        return 0

# Read exact per-client directional OpenFlux counters from nftables (if supported by kernel)
nft_of_counters = {}
try:
    nft_out = subprocess.check_output(["nft", "list", "table", "ip", "angum_of_stats"], stderr=subprocess.DEVNULL, text=True)
    cur_ctr = ""
    for ln in nft_out.splitlines():
        m_c = re.match(r"^\s*counter\s+(of_[0-9a-f]+_(?:dl|ul))\s*\{", ln)
        if m_c:
            cur_ctr = m_c.group(1)
        elif cur_ctr and "bytes" in ln:
            m_b = re.search(r"bytes\s+(\d+)", ln)
            if m_b:
                nft_of_counters[cur_ctr] = int(m_b.group(1))
            cur_ctr = ""
except Exception:
    pass

ss_socks_by_pid = {}
if os.path.isdir(of_clients_dir):
    try:
        ss_out = subprocess.check_output(["ss", "-Htnp"], stderr=subprocess.DEVNULL, text=True)
        for line in ss_out.splitlines():
            if "127.0.0.1:10881" in line:
                m_pid = re.search(r"pid=(\d+)", line)
                if m_pid:
                    p = int(m_pid.group(1))
                    ss_socks_by_pid[p] = ss_socks_by_pid.get(p, 0) + 1
    except Exception:
        pass

    for entry in sorted(os.listdir(of_clients_dir)):
        if not re.match(r"^[a-zA-Z0-9_-]+$", entry):
            continue
        if not os.path.isfile(os.path.join(of_clients_dir, entry, "client.conf")):
            continue
        c_rec = ensure_client(entry)
        unit = f"angum-openflux@{entry}.service"
        try:
            raw = subprocess.check_output(
                ["systemctl", "show", unit,
                 "-p", "ActiveState", "-p", "MainPID", "-p", "InvocationID",
                 "-p", "IPIngressBytes", "-p", "IPEgressBytes"],
                stderr=subprocess.DEVNULL, text=True
            )
        except Exception:
            continue
        props = {}
        for ln in raw.splitlines():
            if "=" in ln:
                k, v = ln.split("=", 1)
                props[k.strip()] = v.strip()

        act_state = props.get("ActiveState", "")
        inv_id = props.get("InvocationID", "")
        main_pid = parse_u64(props.get("MainPID", "0"))
        live_in = parse_u64(props.get("IPIngressBytes", "0"))
        live_out = parse_u64(props.get("IPEgressBytes", "0"))

        if inv_id and inv_id != c_rec["of_boot_id"]:
            c_rec["of_seen_in"] = 0
            c_rec["of_seen_out"] = 0
            c_rec["of_seen_dl"] = 0
            c_rec["of_seen_ul"] = 0
            c_rec["of_boot_id"] = inv_id

        hid = hashlib.md5(entry.encode("utf-8")).hexdigest()[:10]
        k_dl, k_ul = f"of_{hid}_dl", f"of_{hid}_ul"

        delta_dl = 0
        delta_ul = 0
        if k_dl in nft_of_counters and k_ul in nft_of_counters:
            live_dl = nft_of_counters[k_dl]
            live_ul = nft_of_counters[k_ul]
            delta_dl = (live_dl - c_rec["of_seen_dl"]) if live_dl >= c_rec["of_seen_dl"] else live_dl
            delta_ul = (live_ul - c_rec["of_seen_ul"]) if live_ul >= c_rec["of_seen_ul"] else live_ul
            c_rec["of_seen_dl"] = live_dl
            c_rec["of_seen_ul"] = live_ul
            c_rec["of_seen_in"] = live_in
            c_rec["of_seen_out"] = live_out
        else:
            delta_in = (live_in - c_rec["of_seen_in"]) if live_in >= c_rec["of_seen_in"] else live_in
            delta_out = (live_out - c_rec["of_seen_out"]) if live_out >= c_rec["of_seen_out"] else live_out
            if live_in > 0 or live_out > 0:
                delta_dl = delta_in // 2
                delta_ul = delta_out // 2
                c_rec["of_seen_in"] = live_in
                c_rec["of_seen_out"] = live_out

        if delta_dl > 0 or delta_ul > 0:
            c_rec["of_month_dl"] += delta_dl
            c_rec["of_month_ul"] += delta_ul

        if act_state == "active":
            s_cnt = ss_socks_by_pid.get(main_pid, 0)
            if s_cnt > 0 or (delta_dl + delta_ul) >= 32768:
                c_rec["of_active"] = max(1, s_cnt)
                c_rec["of_last_seen"] = now_ts

tmp_db = f"{db_path}.tmp.{os.getpid()}"
with open(tmp_db, "w", encoding="utf-8") as f:
    json.dump(db, f, indent=2, ensure_ascii=False)
os.chmod(tmp_db, 0o600)
os.replace(tmp_db, db_path)

tot_dl = sum(c["awg_month_dl"] + c["naive_month_dl"] + c["of_month_dl"] for c in clients.values())
tot_ul = sum(c["awg_month_ul"] + c["naive_month_ul"] + c["of_month_ul"] for c in clients.values())

tmp_st = f"{state_conf}.tmp.{os.getpid()}"
with open(tmp_st, "w", encoding="utf-8") as sf:
    sf.write(f'SAVED_YM="{cur_ym}"\nACCUM_RX={tot_ul}\nACCUM_TX={tot_dl}\n')
os.chmod(tmp_st, 0o600)
os.replace(tmp_st, state_conf)

# Enforce per-client monthly traffic quotas and expiration dates
meta_path = os.path.join(os.path.dirname(db_path), "client_meta.json")
actions_path = "/run/angum-limit-actions.tmp"
today_str = datetime.datetime.now().strftime("%Y-%m-%d")
actions = []
meta_changed = False

if os.path.exists(meta_path):
    try:
        with open(meta_path, "r", encoding="utf-8") as mf:
            meta = json.load(mf)
        m_clients = meta.get("clients", {}) if isinstance(meta, dict) else {}
        prev_ym = str(meta.get("last_checked_ym", "") or "")
        month_rolled = bool(prev_ym and prev_ym != cur_ym)
        if prev_ym != cur_ym:
            meta["last_checked_ym"] = cur_ym
            meta_changed = True

        for c_name, m_rec in m_clients.items():
            if not isinstance(m_rec, dict):
                continue
            limit_gb = float(m_rec.get("limit_gb", 0) or 0)
            exp_date = str(m_rec.get("expire_date", "") or "").strip()
            auto_reason = str(m_rec.get("auto_paused_reason", "") or "").strip()

            c_tr = clients.get(c_name, {})
            c_tot = (
                int(c_tr.get("awg_month_dl", 0) or 0) + int(c_tr.get("awg_month_ul", 0) or 0) +
                int(c_tr.get("naive_month_dl", 0) or 0) + int(c_tr.get("naive_month_ul", 0) or 0) +
                int(c_tr.get("of_month_dl", 0) or 0) + int(c_tr.get("of_month_ul", 0) or 0)
            )

            is_expired = bool(exp_date and re.match(r"^\d{4}-\d{2}-\d{2}$", exp_date) and today_str > exp_date)
            is_over_quota = bool(limit_gb > 0 and c_tot >= int(limit_gb * 1073741824))

            if month_rolled and auto_reason == "quota" and not is_expired and not is_over_quota:
                m_rec["auto_paused_reason"] = ""
                meta_changed = True
                actions.append(("unpause", c_name, ""))
            elif is_expired:
                if auto_reason != "expired":
                    m_rec["auto_paused_reason"] = "expired"
                    meta_changed = True
                    actions.append(("pause", c_name, "expired"))
            elif is_over_quota:
                if auto_reason != "quota":
                    m_rec["auto_paused_reason"] = "quota"
                    meta_changed = True
                    actions.append(("pause", c_name, "quota"))

        if meta_changed:
            tmp_m = f"{meta_path}.tmp.{os.getpid()}"
            with open(tmp_m, "w", encoding="utf-8") as mf:
                json.dump(meta, mf, indent=2, ensure_ascii=False)
            os.chmod(tmp_m, 0o600)
            os.replace(tmp_m, meta_path)
    except Exception:
        pass

if actions:
    try:
        with open(actions_path, "w", encoding="utf-8") as af:
            for act, cn, rsn in actions:
                af.write(f"{act}|{cn}|{rsn}\n")
        os.chmod(actions_path, 0o600)
    except Exception:
        pass

# Throttled subscription userinfo sync (at most every 10 min when >= 5 MiB changed)
sub_sync_stamp = "/run/angum-subs-sync.stamp"
sub_sync_flag = "/run/angum-subs-sync.need"
if os.path.isdir("/var/lib/angum-subs"):
    last_ts, last_tot = 0, 0
    if os.path.exists(sub_sync_stamp):
        try:
            with open(sub_sync_stamp, "r", encoding="utf-8") as sf:
                parts = sf.read().strip().split()
                if len(parts) >= 2:
                    last_ts, last_tot = int(parts[0]), int(parts[1])
        except Exception:
            pass
    cur_tot_all = tot_dl + tot_ul
    if (now_ts - last_ts) >= 600 and abs(cur_tot_all - last_tot) >= 5242880:
        try:
            with open(sub_sync_stamp, "w", encoding="utf-8") as sf:
                sf.write(f"{now_ts} {cur_tot_all}\n")
            with open(sub_sync_flag, "w", encoding="utf-8") as ff:
                ff.write("1\n")
        except Exception:
            pass
PY_EOF

# Release traffic lock before calling angum CLI hooks
exec 202>&- 2>/dev/null || true

if [ -s /run/angum-limit-actions.tmp ] && [ -x /usr/local/bin/angum ]; then
    while IFS='|' read -r _act _cn _rsn; do
        [ -z "$_cn" ] && continue
        if [ "$_act" = "pause" ]; then
            /usr/local/bin/angum --pause-auto "$_cn" "$_rsn" >/dev/null 2>&1 || true
        elif [ "$_act" = "unpause" ]; then
            /usr/local/bin/angum --unpause-auto "$_cn" >/dev/null 2>&1 || true
        fi
    done < /run/angum-limit-actions.tmp
    rm -f /run/angum-limit-actions.tmp 2>/dev/null || true
fi

if [ -f /run/angum-subs-sync.need ] && [ -x /usr/local/bin/angum ]; then
    rm -f /run/angum-subs-sync.need 2>/dev/null || true
    /usr/local/bin/angum --rebuild-subs >/dev/null 2>&1 || true
fi
EOF

    cat << 'EOF' > /etc/systemd/system/angum-traffic.service
[Unit]
Description=Angum Traffic Accounting Flush (AWG, NaiveProxy & OpenFlux)

[Service]
Type=oneshot
ExecStart=/opt/angum/traffic_flush.sh
EOF

    cat << 'EOF' > /etc/systemd/system/angum-traffic.timer
[Unit]
Description=Flush Angum traffic counters every 60s

[Timer]
OnBootSec=45s
OnUnitActiveSec=60s
AccuracySec=5s
Unit=angum-traffic.service

[Install]
WantedBy=timers.target
EOF

    cat << 'EOF' > /etc/systemd/system/angum-traffic-shutdown.service
[Unit]
Description=Save Angum traffic counters before shutdown/reboot
DefaultDependencies=no
Before=shutdown.target reboot.target halt.target

[Service]
Type=oneshot
ExecStart=/opt/angum/traffic_flush.sh

[Install]
WantedBy=halt.target reboot.target shutdown.target
EOF

    systemctl daemon-reload 2>/dev/null || true
    systemctl enable --now angum-traffic.timer >/dev/null 2>&1 || true
    systemctl enable angum-traffic-shutdown.service >/dev/null 2>&1 || true
}

ensure_client_meta_record() {
    local c_name="$1"
    local force_regen="${2:-0}"
    mkdir -p "$WORKDIR" && chmod 700 "$WORKDIR"
    (
        flock -w 10 202 || exit 1
        python3 - "$CLIENT_META" "$c_name" "$force_regen" << 'PY_META_ENSURE'
import sys, os, json, secrets, tempfile

meta_path, c_name, force_regen = sys.argv[1:4]
data = {"schema": 1, "last_checked_ym": "", "clients": {}}
if os.path.exists(meta_path):
    try:
        with open(meta_path, "r", encoding="utf-8") as f:
            loaded = json.load(f)
        if isinstance(loaded, dict):
            data.update(loaded)
            if not isinstance(data.get("clients"), dict):
                data["clients"] = {}
    except Exception:
        pass

rec = data["clients"].setdefault(c_name, {
    "limit_gb": 0,
    "expire_date": "",
    "sub_token": "",
    "auto_paused_reason": ""
})
if not rec.get("sub_token") or force_regen == "1":
    rec["sub_token"] = secrets.token_hex(16)

fd, tmp_p = tempfile.mkstemp(dir=os.path.dirname(meta_path) or ".", prefix=".meta.tmp.")
with os.fdopen(fd, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2, ensure_ascii=False)
os.chmod(tmp_p, 0o600)
os.replace(tmp_p, meta_path)
print(rec["sub_token"])
PY_META_ENSURE
    ) 202>"${TRAFFIC_LOCK:-/run/angum-traffic.lock}"
}

_remove_client_meta_record() {
    local c_name="$1"
    [ -f "$CLIENT_META" ] || return 0
    (
        flock -w 10 202 || exit 0
        python3 - "$CLIENT_META" "$c_name" << 'PY_META_RM' 2>/dev/null || true
import sys, os, json, tempfile
meta_path, c_name = sys.argv[1:3]
if not os.path.exists(meta_path):
    sys.exit(0)
with open(meta_path, "r", encoding="utf-8") as f:
    data = json.load(f)
data.get("clients", {}).pop(c_name, None)
fd, tmp_p = tempfile.mkstemp(dir=os.path.dirname(meta_path) or ".", prefix=".meta.tmp.")
with os.fdopen(fd, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2, ensure_ascii=False)
os.chmod(tmp_p, 0o600)
os.replace(tmp_p, meta_path)
PY_META_RM
    ) 202>"${TRAFFIC_LOCK:-/run/angum-traffic.lock}"
}

_set_client_meta_field() {
    local c_name="$1"
    local field="$2"
    local value="$3"
    mkdir -p "$WORKDIR" && chmod 700 "$WORKDIR"
    (
        flock -w 10 202 || exit 1
        python3 - "$CLIENT_META" "$c_name" "$field" "$value" << 'PY_META_SET'
import sys, os, json, secrets, tempfile
meta_path, c_name, field, val = sys.argv[1:5]
data = {"schema": 1, "last_checked_ym": "", "clients": {}}
if os.path.exists(meta_path):
    try:
        with open(meta_path, "r", encoding="utf-8") as f:
            loaded = json.load(f)
        if isinstance(loaded, dict):
            data.update(loaded)
            if not isinstance(data.get("clients"), dict):
                data["clients"] = {}
    except Exception:
        pass
rec = data.setdefault("clients", {}).setdefault(c_name, {
    "limit_gb": 0, "expire_date": "", "sub_token": "", "auto_paused_reason": ""
})
if not rec.get("sub_token"):
    rec["sub_token"] = secrets.token_hex(16)
if field == "limit_gb":
    try:
        fv = float(val)
        rec["limit_gb"] = int(fv) if fv.is_integer() else round(fv, 2)
    except Exception:
        rec["limit_gb"] = 0
else:
    rec[field] = val
fd, tmp_p = tempfile.mkstemp(dir=os.path.dirname(meta_path) or ".", prefix=".meta.tmp.")
with os.fdopen(fd, "w", encoding="utf-8") as f:
    json.dump(data, f, indent=2, ensure_ascii=False)
os.chmod(tmp_p, 0o600)
os.replace(tmp_p, meta_path)
PY_META_SET
    ) 202>"${TRAFFIC_LOCK:-/run/angum-traffic.lock}"
}

get_client_meta_summary() {
    local c_name="$1"
    python3 - "$CLIENT_META" "$c_name" << 'PY_META_GET' 2>/dev/null || echo "0|||"
import sys, os, json
meta_path, c_name = sys.argv[1:3]
if not os.path.exists(meta_path):
    print("0|||")
    sys.exit(0)
try:
    with open(meta_path, "r", encoding="utf-8") as f:
        rec = json.load(f).get("clients", {}).get(c_name, {})
except Exception:
    rec = {}
print(f"{rec.get('limit_gb', 0) or 0}|{rec.get('expire_date', '') or ''}|{rec.get('sub_token', '') or ''}|{rec.get('auto_paused_reason', '') or ''}")
PY_META_GET
}

manage_client_quota_expiry() {
    local c_name="$1"
    ensure_client_meta_record "$c_name" "0" >/dev/null
    while true; do
        local lim exp tok rsn
        IFS='|' read -r lim exp tok rsn <<< "$(get_client_meta_summary "$c_name")"
        local lim_str="Безлимит" exp_str="Бессрочно" rsn_str="Нет"
        [ -n "$lim" ] && [ "$lim" != "0" ] && lim_str="${lim} GiB / мес"
        [ -n "$exp" ] && exp_str="до ${exp}"
        [ "$rsn" = "quota" ] && rsn_str="${RED}Авто-пауза (квота исчерпана)${NC}"
        [ "$rsn" = "expired" ] && rsn_str="${RED}Авто-пауза (срок истёк)${NC}"

        clear
        echo -e "${CYAN}=========================================================${NC}"
        echo -e " Квота трафика и срок действия: ${GREEN}${c_name}${NC}"
        echo -e "${CYAN}=========================================================${NC}"
        echo -e " Лимит трафика (мес): ${YELLOW}${lim_str}${NC}"
        echo -e " Срок действия:       ${YELLOW}${exp_str}${NC}"
        echo -e " Авто-ограничение:    ${rsn_str}"
        echo -e "${CYAN}=========================================================${NC}"
        echo " 1. Задать месячный лимит трафика в GiB (0 — безлимит)"
        echo " 2. Задать срок действия (ГГГГ-ММ-ДД или +30d / +90d / 0)"
        echo " 3. Снять все ограничения (безлимит + бессрочно)"
        echo " 0. Назад"
        echo -e "${CYAN}=========================================================${NC}"
        local q_opt
        read -r -p " Выбор (0-3): " q_opt
        case "${q_opt:-0}" in
            0) return 0 ;;
            1)
                local new_lim
                read -r -p " Введите лимит в GiB (например 50, 100, 0 — безлимит): " new_lim
                new_lim=$(echo "$new_lim" | tr ',' '.' | tr -d ' \t\r\n')
                if [[ "$new_lim" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
                    _set_client_meta_field "$c_name" "limit_gb" "$new_lim"
                    if [ "$rsn" = "quota" ]; then
                        _set_client_meta_field "$c_name" "auto_paused_reason" ""
                        toggle_pause_client "$c_name" "force_unpause"
                    fi
                    rebuild_client_subscriptions >/dev/null 2>&1 || true
                    echo -e " ${GREEN}Лимит трафика обновлён!${NC}"
                else
                    echo -e " ${RED}Некорректное число!${NC}"
                fi
                sleep 1
                ;;
            2)
                local new_exp parsed_exp=""
                echo -e " Примеры: ${CYAN}2027-06-01${NC}, ${CYAN}+30d${NC}, ${CYAN}+90d${NC}, ${CYAN}+365d${NC}, либо ${CYAN}0${NC} / ${CYAN}-${NC} (бессрочно)"
                read -r -p " Введите дату окончания: " new_exp
                new_exp=$(echo "$new_exp" | tr -d ' \t\r\n')
                if [[ "$new_exp" == "0" || "$new_exp" == "-" ]]; then
                    parsed_exp=""
                elif [[ "$new_exp" =~ ^\+([0-9]+)[dD]?$ ]]; then
                    local add_d="${BASH_REMATCH[1]}"
                    parsed_exp=$(date -d "+${add_d} days" +"%Y-%m-%d" 2>/dev/null || true)
                elif [[ "$new_exp" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] && date -d "$new_exp" +"%Y-%m-%d" >/dev/null 2>&1; then
                    parsed_exp=$(date -d "$new_exp" +"%Y-%m-%d")
                else
                    echo -e " ${RED}Некорректный формат даты!${NC}"
                    sleep 1
                    continue
                fi
                _set_client_meta_field "$c_name" "expire_date" "$parsed_exp"
                if [ "$rsn" = "expired" ]; then
                    local today_s
                    today_s=$(date +"%Y-%m-%d")
                    if [ -z "$parsed_exp" ] || [[ "$today_s" < "$parsed_exp" || "$today_s" == "$parsed_exp" ]]; then
                        _set_client_meta_field "$c_name" "auto_paused_reason" ""
                        toggle_pause_client "$c_name" "force_unpause"
                    fi
                fi
                rebuild_client_subscriptions >/dev/null 2>&1 || true
                echo -e " ${GREEN}Срок действия обновлён (${parsed_exp:-Бессрочно})!${NC}"
                sleep 1
                ;;
            3)
                _set_client_meta_field "$c_name" "limit_gb" "0"
                _set_client_meta_field "$c_name" "expire_date" ""
                if [ -n "$rsn" ]; then
                    _set_client_meta_field "$c_name" "auto_paused_reason" ""
                    toggle_pause_client "$c_name" "force_unpause"
                fi
                rebuild_client_subscriptions >/dev/null 2>&1 || true
                echo -e " ${GREEN}Все ограничения сняты!${NC}"
                sleep 1
                ;;
        esac
    done
}

regenerate_client_sub_token() {
    local c_name="$1"
    local new_tok
    new_tok=$(ensure_client_meta_record "$c_name" "1")
    rebuild_client_subscriptions >/dev/null 2>&1 || true
    echo -e " ${GREEN}Токен единой подписки для '$c_name' обновлён!${NC}"
    if [ -n "${NAIVE_DOMAIN:-}" ]; then
        echo -e " Новая ссылка: ${YELLOW}https://${NAIVE_DOMAIN}/s/${new_tok}${NC}"
    fi
    sleep 2
}

rebuild_client_subscriptions() {
    load_settings 2>/dev/null || true
    ensure_vpn_gen

    mkdir -p "$SUBS_DIR"
    chown root:www-data "$SUBS_DIR" 2>/dev/null || true
    chmod 750 "$SUBS_DIR"

    if [ -z "${NAIVE_DOMAIN:-}" ] || [ ! -f "$NGINX_DECOY_CONF" ]; then
        : > "$NGINX_SUBS_INC" 2>/dev/null || true
        return 0
    fi

    mapfile -t _sub_clients < <(get_all_unified_clients)
    local _c
    for _c in "${_sub_clients[@]}"; do
        [ -n "$_c" ] && ensure_client_meta_record "$_c" "0" >/dev/null
    done

    python3 - "$WORKDIR" "$WG_CONF" "$CLIENTS_DIR" "$NAIVE_USERS" "$OPENFLUX_CLIENTS_DIR"         "$CLIENT_META" "$WORKDIR/client_traffic.json" "$SUBS_DIR" "$NGINX_SUBS_INC"         "${NAIVE_DOMAIN}" "${NAIVE_PORT:-443}" << 'PY_SUBS_GEN'
import sys, os, re, json, html, base64, shutil, datetime, subprocess, urllib.parse

(workdir, wg_conf, clients_dir, naive_users, of_dir,
 meta_path, traffic_path, subs_dir, nginx_inc, domain, nport) = sys.argv[1:12]

sys.path.insert(0, workdir)
try:
    from vpn_gen import parse_and_generate_link
except Exception:
    parse_and_generate_link = None

meta = {}
if os.path.exists(meta_path):
    try:
        with open(meta_path, "r", encoding="utf-8") as f:
            meta = json.load(f).get("clients", {})
    except Exception:
        pass

tr_db = {}
if os.path.exists(traffic_path):
    try:
        with open(traffic_path, "r", encoding="utf-8") as f:
            tr_db = json.load(f).get("clients", {})
    except Exception:
        pass

awg_paused = set()
awg_present = set()
if os.path.exists(wg_conf):
    with open(wg_conf, "r", encoding="utf-8", errors="ignore") as f:
        for ln in f:
            s = ln.strip()
            if s.startswith("# Client:"):
                raw = s.split(":", 1)[1].strip()
                if raw.endswith("[PAUSED]"):
                    c = raw[:-8].strip()
                    awg_present.add(c)
                    awg_paused.add(c)
                else:
                    awg_present.add(raw)

naive_pass = {}
naive_paused = set()
if os.path.exists(naive_users):
    with open(naive_users, "r", encoding="utf-8", errors="ignore") as f:
        for ln in f:
            s = ln.strip()
            if not s or ":" not in s:
                continue
            u, p = s.split(":", 1)
            if u.startswith("#PAUSED#"):
                u = u[8:]
                naive_paused.add(u)
            if u and not u.startswith("#"):
                naive_pass[u] = p.strip()

of_links = {}
of_paused = set()
if os.path.isdir(of_dir):
    for entry in os.listdir(of_dir):
        cf = os.path.join(of_dir, entry, "client.conf")
        if not os.path.isfile(cf):
            continue
        paused_f = False
        with open(cf, "r", encoding="utf-8", errors="ignore") as f:
            for ln in f:
                if ln.strip().startswith("OPENFLUX_PAUSED=") and "1" in ln:
                    paused_f = True
        if paused_f:
            of_paused.add(entry)
        sl = os.path.join(of_dir, entry, "share.link")
        if os.path.isfile(sl):
            with open(sl, "r", encoding="utf-8", errors="ignore") as f:
                lnk = f.read().strip()
            if lnk:
                of_links[entry] = lnk

def fmt_b(b):
    b = float(b)
    if b < 1024: return f"{int(b)} B"
    if b < 1048576: return f"{b/1024:.2f} KiB"
    if b < 1073741824: return f"{b/1048576:.2f} MiB"
    return f"{b/1073741824:.2f} GiB"

valid_tokens = set()
nginx_blocks = []

all_clients = sorted(set(awg_present) | set(naive_pass.keys()) | set(of_links.keys()))
for c in all_clients:
    m = meta.get(c, {})
    tok = str(m.get("sub_token", "") or "").strip()
    if not re.match(r"^[a-fA-F0-9]{16,64}$", tok):
        continue

    if c in awg_paused or c in naive_paused or c in of_paused:
        continue

    valid_tokens.add(tok)
    c_dir = os.path.join(subs_dir, tok)
    os.makedirs(c_dir, exist_ok=True)
    os.chmod(c_dir, 0o750)

    tr = tr_db.get(c, {})
    dl_b = int(tr.get("awg_month_dl", 0) or 0) + int(tr.get("naive_month_dl", 0) or 0) + int(tr.get("of_month_dl", 0) or 0)
    ul_b = int(tr.get("awg_month_ul", 0) or 0) + int(tr.get("naive_month_ul", 0) or 0) + int(tr.get("of_month_ul", 0) or 0)
    limit_gb = float(m.get("limit_gb", 0) or 0)
    total_b = int(limit_gb * 1073741824) if limit_gb > 0 else 0
    exp_date = str(m.get("expire_date", "") or "").strip()
    exp_unix = 0
    if re.match(r"^\d{4}-\d{2}-\d{2}$", exp_date):
        try:
            dt = datetime.datetime.strptime(exp_date + " 23:59:59", "%Y-%m-%d %H:%M:%S")
            exp_unix = int(dt.timestamp())
        except Exception:
            exp_unix = 0

    def make_qr_svg(payload):
        if not payload or not shutil.which("qrencode"):
            return ""
        for args in (
            ["qrencode", "-8", "-l", "L", "-m", "2", "-t", "SVG", "--svg-path", "--inline", "-o", "-"],
            ["qrencode", "-8", "-l", "L", "-m", "2", "-t", "SVG", "-o", "-"],
        ):
            try:
                p = subprocess.run(args, input=payload.encode("utf-8"), capture_output=True, timeout=5)
                if p.returncode == 0 and p.stdout:
                    svg = p.stdout.decode("utf-8", errors="ignore")
                    idx = svg.find("<svg")
                    if idx >= 0:
                        return svg[idx:].strip()
            except Exception:
                continue
        return ""

    def qr_block(qid, svg_str, caption, open_by_default=False):
        if not svg_str:
            return ""
        cls = "qr-box open" if open_by_default else "qr-box"
        return (
            f'<div id="{qid}" class="{cls}">'
            f'<div class="qr-inner">{svg_str}</div>'
            f'<div class="qr-cap">{html.escape(caption)}</div>'
            f'</div>'
        )

    sub_url = f"https://{domain}/s/{tok}"
    awg_dl_url = f"https://{domain}/s/{tok}/awg.conf"

    n_pass = naive_pass.get(c, "")
    naive_uri = f"naive+https://{c}:{n_pass}@{domain}:{nport}?padding=true#Naive-{c}" if n_pass else ""

    awg_conf_path = os.path.join(clients_dir, f"{c}.conf")
    awg_uri = ""
    raw_awg = ""
    has_awg_conf = False
    if os.path.isfile(awg_conf_path):
        has_awg_conf = True
        with open(awg_conf_path, "r", encoding="utf-8", errors="ignore") as f:
            raw_awg = f.read()
        with open(os.path.join(c_dir, "awg.conf"), "w", encoding="utf-8") as f:
            f.write(raw_awg)
        os.chmod(os.path.join(c_dir, "awg.conf"), 0o640)
        if parse_and_generate_link:
            try:
                awg_uri = parse_and_generate_link(raw_awg, c) or ""
            except Exception:
                awg_uri = ""

    of_uri = of_links.get(c, "")

    if awg_uri:
        with open(os.path.join(c_dir, "awg.vpn"), "w", encoding="utf-8") as f:
            f.write(awg_uri + "\n")
        os.chmod(os.path.join(c_dir, "awg.vpn"), 0o640)

    # Remove deprecated singbox.json if left over from older versions
    old_sb_file = os.path.join(c_dir, "singbox.json")
    if os.path.exists(old_sb_file):
        try:
            os.remove(old_sb_file)
        except OSError:
            pass

    sub_lines = []
    if naive_uri:
        sub_lines.append(naive_uri)
    if awg_uri:
        sub_lines.append(awg_uri)
    sub_b64 = base64.b64encode(("\n".join(sub_lines) + ("\n" if sub_lines else "")).encode("utf-8")).decode("ascii")
    with open(os.path.join(c_dir, "sub.txt"), "w", encoding="utf-8") as f:
        f.write(sub_b64)
    os.chmod(os.path.join(c_dir, "sub.txt"), 0o640)

    karing_deep = "karing://install-config?url=" + urllib.parse.quote(sub_url, safe="")
    lim_txt = f"{fmt_b(dl_b + ul_b)} / {limit_gb:g} GiB" if limit_gb > 0 else f"{fmt_b(dl_b + ul_b)} / Unlimited"
    exp_txt = exp_date if exp_date else "No expiration"

    cards = []
    if sub_lines:
        sub_qr = make_qr_svg(sub_url)
        sub_qr_btn = '<button class="btn" onclick="tqr(\'qr-sub\')">QR Code</button>' if sub_qr else ""
        cards.append(f"""<div class="card">
          <h3>Unified Subscription (Karing / Throne / NekoBox)</h3>
          <p class="muted">Auto-updates profile, traffic quota, and expiration inside the app.</p>
          <div class="row">
            <a class="btn primary" href="{html.escape(karing_deep)}">Open in Karing</a>
            <button class="btn" data-copy="{html.escape(sub_url, quote=True)}" data-msg="Subscription URL copied" onclick="cpBtn(this)">Copy Subscription URL</button>
            {sub_qr_btn}
          </div>
          <code class="box">{html.escape(sub_url)}</code>
          {qr_block("qr-sub", sub_qr, "Scan in Karing / Throne / NekoBox", open_by_default=True)}
        </div>""")
    if naive_uri:
        naive_qr = make_qr_svg(naive_uri)
        naive_qr_btn = '<button class="btn" onclick="tqr(\'qr-naive\')">QR Code</button>' if naive_qr else ""
        cards.append(f"""<div class="card">
          <h3>NaiveProxy Direct Link (HTTP/2 TCP 443)</h3>
          <div class="row">
            <button class="btn" data-copy="{html.escape(naive_uri, quote=True)}" data-msg="NaiveProxy link copied" onclick="cpBtn(this)">Copy naive+https://</button>
            {naive_qr_btn}
          </div>
          <code class="box">{html.escape(naive_uri)}</code>
          {qr_block("qr-naive", naive_qr, "NaiveProxy (naive+https://)")}
        </div>""")
    if awg_uri or has_awg_conf:
        awg_btns = []
        awg_qrs = []
        if awg_uri:
            awg_btns.append(f"""<button class="btn primary" data-copy="{html.escape(awg_uri, quote=True)}" data-msg="AmneziaVPN link copied" onclick="cpBtn(this)">Copy vpn:// (AmneziaVPN)</button>""")
            awg_vpn_qr = make_qr_svg(awg_uri)
            if awg_vpn_qr:
                awg_btns.append('<button class="btn" onclick="tqr(\'qr-awg-vpn\')">QR (vpn://)</button>')
                awg_qrs.append(qr_block("qr-awg-vpn", awg_vpn_qr, "AmneziaVPN / NekoBox (vpn://)"))
        if has_awg_conf:
            awg_btns.append(f"""<a class="btn" href="{html.escape(awg_dl_url)}" download="{html.escape(c)}.conf">Download .conf (AmneziaWG)</a>""")
            awg_conf_qr = make_qr_svg(raw_awg)
            if awg_conf_qr:
                awg_btns.append('<button class="btn" onclick="tqr(\'qr-awg-conf\')">QR (.conf)</button>')
                awg_qrs.append(qr_block("qr-awg-conf", awg_conf_qr, "AmneziaWG App (.conf)"))
        awg_box = f'<code class="box">{html.escape(awg_uri)}</code>' if awg_uri else ""
        cards.append(f"""<div class="card">
          <h3>AmneziaWG 3.1 (UDP Obfuscated)</h3>
          <p class="muted">Use AmneziaVPN (vpn://) or AmneziaWG (.conf).</p>
          <div class="row">{''.join(awg_btns)}</div>
          {awg_box}
          {''.join(awg_qrs)}
        </div>""")
    if of_uri:
        of_qr = make_qr_svg(of_uri)
        of_qr_btn = '<button class="btn" onclick="tqr(\'qr-of\')">QR Code</button>' if of_qr else ""
        cards.append(f"""<div class="card">
          <h3>OpenFlux (Whitelist Reserve)</h3>
          <div class="row">
            <button class="btn" data-copy="{html.escape(of_uri, quote=True)}" data-msg="OpenFlux link copied" onclick="cpBtn(this)">Copy openflux://</button>
            {of_qr_btn}
          </div>
          <code class="box">{html.escape(of_uri)}</code>
          {qr_block("qr-of", of_qr, "OpenFlux (openflux://)")}
        </div>""")

    portal_tpl = """<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="robots" content="noindex,nofollow">
<title>Profile — __CLIENT__</title>
<style>
:root{--bg:#0b0f19;--card:#121826;--bd:rgba(148,163,184,.18);--tx:#f1f5f9;--mt:#94a3b8;--ac:#38bdf8;}
*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--tx);font-family:-apple-system,BlinkMacSystemFont,Segoe UI,Roboto,sans-serif;padding:24px 16px}
.wrap{max-width:680px;margin:0 auto;display:flex;flex-direction:column;gap:14px}
.card{background:var(--card);border:1px solid var(--bd);border-radius:16px;padding:18px}
h1{margin:0 0 6px;font-size:1.35rem}h3{margin:0 0 8px;font-size:1rem}.muted{color:var(--mt);font-size:.85rem;margin:0 0 12px}
.meta{display:flex;flex-wrap:wrap;gap:10px;font-size:.84rem;color:var(--mt)}.pill{padding:4px 10px;border-radius:999px;background:rgba(56,189,248,.12);color:var(--ac);font-weight:600}
.row{display:flex;flex-wrap:wrap;gap:8px;margin-top:8px}
.btn{display:inline-flex;align-items:center;padding:9px 14px;border-radius:10px;border:1px solid var(--bd);background:#1e293b;color:var(--tx);font-size:.85rem;font-weight:600;text-decoration:none;cursor:pointer}
.btn.primary{background:var(--ac);color:#0b0f19;border-color:var(--ac)}
.box{display:block;margin-top:10px;padding:10px;border-radius:10px;background:#090d16;border:1px solid var(--bd);font-family:ui-monospace,monospace;font-size:.76rem;word-break:break-all;color:#cbd5e1}
.qr-box{display:none;margin-top:12px;text-align:center}
.qr-box.open{display:block}
.qr-inner{display:inline-block;background:#fff;padding:12px;border-radius:12px;line-height:0;max-width:100%}
.qr-inner svg{display:block;width:220px;height:220px;max-width:100%;height:auto}
.qr-cap{margin-top:6px;font-size:.78rem;color:var(--mt)}
#t{position:fixed;bottom:18px;right:18px;background:#0f172a;border:1px solid var(--ac);color:#e0f2fe;padding:10px 14px;border-radius:10px;font-size:.85rem;display:none}
</style>
</head>
<body>
<div class="wrap">
  <div class="card">
    <h1>Profile: __CLIENT__</h1>
    <div class="meta">
      <span class="pill">Traffic: __LIM__</span>
      <span class="pill">Expires: __EXP__</span>
    </div>
  </div>
  __CARDS__
</div>
<div id="t"></div>
<script>
function cp(s,m){if(navigator.clipboard&&navigator.clipboard.writeText){navigator.clipboard.writeText(s).then(()=>ok(m)).catch(()=>fbCp(s,m));}else{fbCp(s,m);}}
function fbCp(s,m){var ta=document.createElement('textarea');ta.value=s;ta.style.position='fixed';ta.style.opacity='0';document.body.appendChild(ta);ta.select();try{document.execCommand('copy');}catch(e){}document.body.removeChild(ta);ok(m);}
function cpBtn(el){cp(el.getAttribute('data-copy')||'',el.getAttribute('data-msg')||'Copied');}
function ok(m){var e=document.getElementById('t');e.textContent=m;e.style.display='block';clearTimeout(window._tt);window._tt=setTimeout(()=>e.style.display='none',2600);}
function tqr(id){var el=document.getElementById(id);if(el)el.classList.toggle('open');}
</script>
</body></html>
"""
    portal_html = (
        portal_tpl
        .replace("__CLIENT__", html.escape(c))
        .replace("__LIM__", html.escape(lim_txt))
        .replace("__EXP__", html.escape(exp_txt))
        .replace("__CARDS__", "".join(cards))
    )
    with open(os.path.join(c_dir, "portal.html"), "w", encoding="utf-8") as f:
        f.write(portal_html)
    os.chmod(os.path.join(c_dir, "portal.html"), 0o640)

    title_b64 = base64.b64encode(f"Angum - {c}".encode("utf-8")).decode("ascii")
    userinfo_parts = [f"upload={ul_b}", f"download={dl_b}"]
    if total_b > 0:
        userinfo_parts.append(f"total={total_b}")
    if exp_unix > 0:
        userinfo_parts.append(f"expire={exp_unix}")
    userinfo_hdr = "; ".join(userinfo_parts)

    nginx_blocks.append(
        f"location = /s/{tok} {{\n"
        f"    default_type text/plain;\n"
        f"    add_header Content-Type \"text/plain; charset=utf-8\" always;\n"
        f"    add_header Profile-Title \"base64:{title_b64}\" always;\n"
        f"    add_header Profile-Update-Interval \"12\" always;\n"
        f"    add_header Subscription-Userinfo \"{userinfo_hdr}\" always;\n"
        f"    add_header Cache-Control \"no-store\" always;\n"
        f"    alias {c_dir}/sub.txt;\n"
        f"}}\n"
        f"location = /s/{tok}/portal {{\n"
        f"    default_type text/html;\n"
        f"    add_header Cache-Control \"no-store\" always;\n"
        f"    alias {c_dir}/portal.html;\n"
        f"}}"
    )
    if has_awg_conf:
        nginx_blocks.append(
            f"location = /s/{tok}/awg.conf {{\n"
            f"    default_type application/octet-stream;\n"
            f"    add_header Content-Disposition 'attachment; filename=\"{c}.conf\"' always;\n"
            f"    add_header Cache-Control \"no-store\" always;\n"
            f"    alias {c_dir}/awg.conf;\n"
            f"}}"
        )
    if awg_uri:
        nginx_blocks.append(
            f"location = /s/{tok}/awg.vpn {{\n"
            f"    default_type text/plain;\n"
            f"    add_header Content-Type \"text/plain; charset=utf-8\" always;\n"
            f"    add_header Cache-Control \"no-store\" always;\n"
            f"    alias {c_dir}/awg.vpn;\n"
            f"}}"
        )

if os.path.isdir(subs_dir):
    for existing in os.listdir(subs_dir):
        if existing not in valid_tokens:
            shutil.rmtree(os.path.join(subs_dir, existing), ignore_errors=True)

tmp_inc = f"{nginx_inc}.tmp.{os.getpid()}"
with open(tmp_inc, "w", encoding="utf-8") as f:
    f.write("# Auto-generated by Angum — Unified Subscriptions\n")
    f.write("\n".join(nginx_blocks) + ("\n" if nginx_blocks else ""))
os.chmod(tmp_inc, 0o640)
os.replace(tmp_inc, nginx_inc)
PY_SUBS_GEN

    chown -R root:www-data "$SUBS_DIR" "$NGINX_SUBS_INC" 2>/dev/null || true
    if command -v nginx >/dev/null 2>&1 && nginx -t >/dev/null 2>&1; then
        systemctl reload nginx >/dev/null 2>&1 || true
    fi
}

delete_single_client() {
    local target="$1"
    if [ -f "$WG_CONF" ]; then
        local tmp_conf
        tmp_conf=$(mktemp "${WG_CONF}.tmp.$$.XXXXXX") || return 1
        gawk -v client="$target" '
            $0 == ("# Client: " client) || $0 == ("# Client: " client " [PAUSED]") { in_block=1; next }
            in_block {
                if ($0 ~ "^# Client:" || $0 ~ "^\\[Interface\\]") {
                    in_block=0
                } else {
                    next
                }
            }
            !in_block { print }
        ' "$WG_CONF" > "$tmp_conf"
        chmod 600 "$tmp_conf"
        mv -f "$tmp_conf" "$WG_CONF"
        rm -f "$CLIENTS_DIR/${target}.conf"
        check_file_permissions
        sync_wg_config
    fi

    if [ -f "$NAIVE_USERS" ]; then
        sed -i -E "/^(#PAUSED#)?${target}:/d" "$NAIVE_USERS"
        if [ -f "$NAIVE_CADDYFILE" ]; then
            rebuild_naive_caddyfile
            reload_or_restart_naive
        fi
    fi

    if [ -d "$OPENFLUX_CLIENTS_DIR/$target" ]; then
        systemctl disable --now "angum-openflux@${target}.service" >/dev/null 2>&1 || true
        rm -rf "$OPENFLUX_CLIENTS_DIR/$target"
        reload_active_singbox >/dev/null 2>&1 || true
    fi

    _modify_client_traffic_db "pop" "$target"
    _remove_client_meta_record "$target"
    rebuild_client_subscriptions >/dev/null 2>&1 || true
}

get_monthly_traffic() {
    local force="${1:-0}"
    local dl=0 ul=0 total=0
    local cur_ym now_ts file_mtime=0
    cur_ym=$(date +"%Y-%m")
    now_ts=$(date +%s)

    if [ ! -x "$WORKDIR/traffic_flush.sh" ] || ! grep -q "of_month_dl" "$WORKDIR/traffic_flush.sh" 2>/dev/null; then
        setup_traffic_accounting
    fi

    [ -f "$TRAFFIC_STATE" ] && file_mtime=$(stat -c %Y "$TRAFFIC_STATE" 2>/dev/null || echo 0)
    if [ "$force" = "1" ] || [ ! -f "$TRAFFIC_STATE" ] || (( now_ts - file_mtime >= 30 )); then
        "$WORKDIR/traffic_flush.sh" >/dev/null 2>&1 || true
    fi

    if [ -f "$TRAFFIC_STATE" ]; then
        local SAVED_YM="" ACCUM_RX=0 ACCUM_TX=0
        # shellcheck source=/dev/null
        source "$TRAFFIC_STATE" 2>/dev/null || true
        if [ "$SAVED_YM" = "$cur_ym" ]; then
            ul=${ACCUM_RX:-0}
            dl=${ACCUM_TX:-0}
        fi
    fi

    total=$(( dl + ul ))
    echo "↓ $(format_bytes "$dl") | ↑ $(format_bytes "$ul") | ↑↓ $(format_bytes "$total")"
}

ensure_vpn_gen() {
    mkdir -p "$WORKDIR" && chmod 700 "$WORKDIR"
    local src_py="${ANGUM_ROOT}/py/vpn_gen.py"
    if [ ! -f "$src_py" ]; then
        echo -e " ${RED}Ошибка: не найден модуль ${src_py}!${NC}" >&2
        return 1
    fi
    if [ "${1:-}" = "force" ] || [ ! -f "$WORKDIR/vpn_gen.py" ] || ! cmp -s "$src_py" "$WORKDIR/vpn_gen.py" 2>/dev/null; then
        cp -f "$src_py" "$WORKDIR/vpn_gen.py"
    fi
    chmod 700 "$WORKDIR/vpn_gen.py"
}

show_client_qr() {
    local conf_file="$1"
    local vpn_link="$2"
    local naive_link="${3:-}"
    local of_link="${4:-}"
    local sub_link="${5:-}"

    local has_awg=0 has_naive=0 has_of=0 has_sub=0
    [ -n "$conf_file" ] && [ -f "$conf_file" ] && has_awg=1
    [ -n "$naive_link" ] && has_naive=1
    [ -n "$of_link" ] && has_of=1
    [ -n "$sub_link" ] && has_sub=1

    (( has_awg + has_naive + has_of + has_sub == 0 )) && return 0

    local qr_actions=()
    echo -e " Какой QR-код показать для сканирования с экрана?"
    if [ "$has_sub" -eq 1 ]; then
        qr_actions+=("sub");      echo -e " ${YELLOW}${#qr_actions[@]}.${NC} QR единой подписки (Karing / Throne / NekoBox)"
    fi
    if [ "$has_awg" -eq 1 ]; then
        qr_actions+=("awg_conf"); echo -e " ${YELLOW}${#qr_actions[@]}.${NC} QR конфигурации (.conf) — для приложения AmneziaWG"
        qr_actions+=("awg_link"); echo -e " ${YELLOW}${#qr_actions[@]}.${NC} QR ссылки (vpn://) — для AmneziaVPN / NekoBox"
    fi
    if [ "$has_naive" -eq 1 ]; then
        qr_actions+=("naive");    echo -e " ${YELLOW}${#qr_actions[@]}.${NC} QR прямой ссылки NaiveProxy (naive+https://)"
    fi
    if [ "$has_of" -eq 1 ]; then
        qr_actions+=("openflux"); echo -e " ${YELLOW}${#qr_actions[@]}.${NC} QR ссылки OpenFlux (openflux://)"
    fi
    if (( has_awg + has_naive + has_of + has_sub >= 2 )); then
        qr_actions+=("all");      echo -e " ${YELLOW}${#qr_actions[@]}.${NC} Показать ВСЕ QR-коды подряд"
    fi
    echo -e " ${YELLOW}0.${NC} Не показывать (Enter)"

    local qr_opt
    read -r -p " Ваш выбор (0-${#qr_actions[@]}, Enter - 0): " qr_opt
    if [[ ! "$qr_opt" =~ ^[0-9]+$ ]] || (( qr_opt < 1 || qr_opt > ${#qr_actions[@]} )); then
        return 0
    fi

    case "${qr_actions[$((qr_opt - 1))]}" in
        sub)
            echo -e "\n${CYAN}--- QR-код Единой подписки (Karing / Throne) ---${NC}"
            printf '%s' "$sub_link" | qrencode -8 -l L -m 2 -t ansiutf8
            ;;
        awg_conf)
            echo -e "\n${CYAN}--- QR-код AmneziaWG (.conf) ---${NC}"
            qrencode -8 -l L -m 2 -t ansiutf8 < "$conf_file"
            ;;
        awg_link)
            if [ -n "$vpn_link" ]; then
                echo -e "\n${CYAN}--- QR-код AmneziaVPN (vpn://) ---${NC}"
                printf '%s' "$vpn_link" | qrencode -8 -l L -m 2 -t ansiutf8
            fi
            ;;
        naive)
            echo -e "\n${CYAN}--- QR-код NaiveProxy (TCP HTTP/2) ---${NC}"
            printf '%s' "$naive_link" | qrencode -8 -l L -m 2 -t ansiutf8
            ;;
        openflux)
            echo -e "\n${CYAN}--- QR-код OpenFlux (openflux://) ---${NC}"
            printf '%s' "$of_link" | qrencode -8 -l L -m 2 -t ansiutf8
            ;;
        all)
            if [ "$has_sub" -eq 1 ]; then
                echo -e "\n${CYAN}--- QR-код Единой подписки (Karing / Throne) ---${NC}"
                printf '%s' "$sub_link" | qrencode -8 -l L -m 2 -t ansiutf8
            fi
            if [ "$has_awg" -eq 1 ]; then
                echo -e "\n${CYAN}--- QR-код AmneziaWG (.conf) ---${NC}"
                qrencode -8 -l L -m 2 -t ansiutf8 < "$conf_file"
            fi
            if [ "$has_naive" -eq 1 ]; then
                echo -e "\n${CYAN}--- QR-код NaiveProxy (TCP HTTP/2) ---${NC}"
                printf '%s' "$naive_link" | qrencode -8 -l L -m 2 -t ansiutf8
            fi
            if [ "$has_of" -eq 1 ]; then
                echo -e "\n${CYAN}--- QR-код OpenFlux (openflux://) ---${NC}"
                printf '%s' "$of_link" | qrencode -8 -l L -m 2 -t ansiutf8
            fi
            ;;
    esac
    read -r -p $'\n Нажмите Enter, чтобы продолжить...'
}

_provision_awg_for_client() {
    local CLIENT_NAME="$1"
    [ ! -f "$WG_CONF" ] && return 1
    load_settings
    ensure_vpn_gen

    if [ -z "$SERVER_IP" ]; then
        get_network_info
        save_settings
    fi

    if grep -qE "^# Client: ${CLIENT_NAME}( \[PAUSED\])?$" "$WG_CONF" || [ -f "$CLIENTS_DIR/${CLIENT_NAME}.conf" ]; then
        return 0
    fi

    declare -A USED_IPS
    USED_IPS["${VPN_SUBNET}.0.1"]=1
    while IFS= read -r line; do
        if [[ "$line" =~ AllowedIPs[[:space:]]*=[[:space:]]*([0-9.]+)/32 ]]; then
            USED_IPS["${BASH_REMATCH[1]}"]=1
        fi
    done < "$WG_CONF"

    local CLIENT_IP=""
    local MAX_CLIENTS=64000
    local start_idx=$((CLIENT_COUNTER + 1))
    [ "$start_idx" -gt "$MAX_CLIENTS" ] && start_idx=1

    local i c candidate_ip
    for (( i=start_idx; i<=MAX_CLIENTS; i++ )); do
        c=$((i - 1))
        candidate_ip="${VPN_SUBNET}.$((c / 253)).$(((c % 253) + 2))"
        if [[ -z "${USED_IPS[$candidate_ip]:-}" ]]; then
            CLIENT_IP="$candidate_ip"
            CLIENT_COUNTER="$i"
            save_settings
            break
        fi
    done
    if [ -z "$CLIENT_IP" ]; then
        for (( i=1; i<start_idx; i++ )); do
            c=$((i - 1))
            candidate_ip="${VPN_SUBNET}.$((c / 253)).$(((c % 253) + 2))"
            if [[ -z "${USED_IPS[$candidate_ip]:-}" ]]; then
                CLIENT_IP="$candidate_ip"
                CLIENT_COUNTER="$i"
                save_settings
                break
            fi
        done
    fi
    [ -z "$CLIENT_IP" ] && return 1

    local CLIENT_PRIV_KEY CLIENT_PUB_KEY CLIENT_PSK SERVER_PRIV_KEY SERVER_PUB_KEY CLIENT_CONF tmp_client_conf
    CLIENT_PRIV_KEY=$(awg genkey)
    CLIENT_PUB_KEY=$(echo "$CLIENT_PRIV_KEY" | awg pubkey)
    CLIENT_PSK=$(awg genpsk)
    SERVER_PRIV_KEY=$(grep -m1 "^[[:space:]]*PrivateKey" "$WG_CONF" | cut -d '=' -f 2- | tr -d ' \t\r\n')
    [ -z "$SERVER_PRIV_KEY" ] && return 1
    SERVER_PUB_KEY=$(echo "$SERVER_PRIV_KEY" | awg pubkey)

    mkdir -p "$CLIENTS_DIR"
    CLIENT_CONF="$CLIENTS_DIR/${CLIENT_NAME}.conf"
    tmp_client_conf=$(mktemp "${CLIENT_CONF}.tmp.$$.XXXXXX") || return 1

    if ! python3 "$WORKDIR/vpn_gen.py" --render "$SETTINGS_CONF" \
        "$CLIENT_IP" "$CLIENT_PRIV_KEY" "$SERVER_PUB_KEY" "$CLIENT_PSK" "0.0.0.0/0" > "$tmp_client_conf"; then
        rm -f "$tmp_client_conf"
        return 1
    fi
    chmod 600 "$tmp_client_conf"
    mv -f "$tmp_client_conf" "$CLIENT_CONF"

    local tmp_wg_conf
    tmp_wg_conf=$(mktemp "${WG_CONF}.tmp.$$.XXXXXX") || return 1
    cat "$WG_CONF" > "$tmp_wg_conf"
    cat <<EOF >> "$tmp_wg_conf"
# Client: $CLIENT_NAME
[Peer]
PublicKey = $CLIENT_PUB_KEY
PresharedKey = $CLIENT_PSK
AllowedIPs = $CLIENT_IP/32

EOF
    chmod 600 "$tmp_wg_conf"
    mv -f "$tmp_wg_conf" "$WG_CONF"
    check_file_permissions
    sync_wg_config
    return 0
}

_provision_naive_for_client() {
    local CLIENT_NAME="$1"
    [ ! -f "$NAIVE_CADDYFILE" ] && return 1
    load_settings
    mkdir -p "$NAIVE_DIR" && chmod 700 "$NAIVE_DIR"
    touch "$NAIVE_USERS" && chmod 600 "$NAIVE_USERS"

    if grep -qE "^(#PAUSED#)?${CLIENT_NAME}:" "$NAIVE_USERS" 2>/dev/null; then
        return 0
    fi

    local u_pass
    u_pass=$(head -c 18 /dev/urandom | base64 | tr -dc 'a-zA-Z0-9' | head -c 20)
    echo "${CLIENT_NAME}:${u_pass}" >> "$NAIVE_USERS"
    rebuild_naive_caddyfile
    reload_or_restart_naive
    return 0
}

display_unified_client_card() {
    local CLIENT_NAME="$1"
    local title_prefix="${2:-Конфигурация для клиента}"
    load_settings
    ensure_vpn_gen

    local has_awg=0 has_naive=0 has_of=0
    local CLIENT_CONF="$CLIENTS_DIR/${CLIENT_NAME}.conf"
    local AWG_LINK="" NAIVE_LINK="" NAIVE_PASS="" OF_LINK=""

    if [ -f "$WG_CONF" ] && [ -f "$CLIENT_CONF" ]; then
        has_awg=1
        if [ -f "$WORKDIR/vpn_gen.py" ]; then
            if ! AWG_LINK=$(python3 "$WORKDIR/vpn_gen.py" "$CLIENT_CONF" 2>/dev/null) || [ -z "$AWG_LINK" ]; then
                AWG_LINK="amneziawg://$(base64 -w 0 < "$CLIENT_CONF")"
            fi
        else
            AWG_LINK="amneziawg://$(base64 -w 0 < "$CLIENT_CONF")"
        fi
    fi

    if [ -f "$NAIVE_CADDYFILE" ] && [ -f "$NAIVE_USERS" ]; then
        local n_line
        n_line=$(grep -m1 -E "^(#PAUSED#)?${CLIENT_NAME}:" "$NAIVE_USERS" 2>/dev/null || true)
        if [ -n "$n_line" ]; then
            has_naive=1
            NAIVE_PASS="${n_line#*:}"
            NAIVE_LINK="naive+https://${CLIENT_NAME}:${NAIVE_PASS}@${NAIVE_DOMAIN}:${NAIVE_PORT:-443}?padding=true#Naive-${CLIENT_NAME}"
        fi
    fi

    if [ -f "$OPENFLUX_CONF" ] && [ -f "$OPENFLUX_CLIENTS_DIR/${CLIENT_NAME}/client.conf" ]; then
        has_of=1
        _of_read_client_conf "$CLIENT_NAME"
        _of_refresh_client_link "$CLIENT_NAME" >/dev/null 2>&1 || true
        [ -s "$OPENFLUX_CLIENTS_DIR/${CLIENT_NAME}/share.link" ] && OF_LINK=$(< "$OPENFLUX_CLIENTS_DIR/${CLIENT_NAME}/share.link")
    fi

    local c_lim c_exp c_tok c_rsn SUB_LINK="" PORTAL_LINK=""
    c_tok=$(ensure_client_meta_record "$CLIENT_NAME" "0")
    IFS='|' read -r c_lim c_exp c_tok c_rsn <<< "$(get_client_meta_summary "$CLIENT_NAME")"
    if [ -n "${NAIVE_DOMAIN:-}" ] && [ -f "$NGINX_DECOY_CONF" ] && [ -n "$c_tok" ]; then
        rebuild_client_subscriptions >/dev/null 2>&1 || true
        SUB_LINK="https://${NAIVE_DOMAIN}/s/${c_tok}"
        PORTAL_LINK="https://${NAIVE_DOMAIN}/s/${c_tok}/portal"
    fi

    clear
    echo -e "${CYAN}=========================================================${NC}"
    echo -e " ${title_prefix}: ${GREEN}${CLIENT_NAME}${NC}"
    if { [ -n "$c_lim" ] && [ "$c_lim" != "0" ]; } || [ -n "$c_exp" ]; then
        local q_s="Безлимит" e_s="Бессрочно"
        [ -n "$c_lim" ] && [ "$c_lim" != "0" ] && q_s="${c_lim} GiB/мес"
        [ -n "$c_exp" ] && e_s="до ${c_exp}"
        echo -e " Лимит: ${YELLOW}${q_s}${NC} | Срок: ${YELLOW}${e_s}${NC}"
    fi
    echo -e "${CYAN}=========================================================${NC}"
    if [ -n "$SUB_LINK" ]; then
        echo -e "\n ${GREEN}Единая выдача профилей (Karing / Throne / NekoBox)${NC}"
        echo -e " Подписка (URL):  ${YELLOW}${SUB_LINK}${NC}"
        echo -e " Веб-карточка:    ${CYAN}${PORTAL_LINK}${NC}"
    fi

    if [ "$has_awg" -eq 1 ]; then
        echo -e "\n ${GREEN}Протокол AmneziaWG 3.1${NC}"
        echo -e " Файл конфигурации: ${YELLOW}${CLIENT_CONF}${NC}"
        echo -e " Ссылка для импорта в AmneziaVPN (Профиль: AWG - ${CLIENT_NAME}):"
        echo -e " ${CYAN}••••••${NC}"
        echo -e "${YELLOW}${AWG_LINK}${NC}"
        echo -e " ${CYAN}••••••${NC}"
    fi

    if [ "$has_naive" -eq 1 ]; then
        echo -e "\n ${GREEN}Протокол NaiveProxy${NC}"
        echo -e " Сервер: ${YELLOW}${NAIVE_DOMAIN}:${NAIVE_PORT:-443}${NC} | Логин: ${CYAN}${CLIENT_NAME}${NC}"
        echo -e " Пароль: ${CYAN}${NAIVE_PASS}${NC}"
        echo -e " Ссылка для импорта (Karing / Throne / NekoBox ...):"
        echo -e " ${CYAN}••••••${NC}"
        echo -e " ${YELLOW}${NAIVE_LINK}${NC}"
        echo -e " ${CYAN}••••••${NC}"
    fi

    if [ "$has_of" -eq 1 ]; then
        local of_svc_st="${RED}ОСТАНОВЛЕН${NC}"
        if systemctl is-active --quiet "angum-openflux@${CLIENT_NAME}.service" 2>/dev/null; then
            of_svc_st="${GREEN}РАБОТАЕТ${NC}"
        elif [ "$OF_C_PAUSED" = "1" ]; then
            of_svc_st="${YELLOW}НА ПАУЗЕ${NC}"
        elif [ "${OPENFLUX_ENABLED:-off}" != "on" ]; then
            of_svc_st="${YELLOW}ОСТАНОВЛЕН ВРУЧНУЮ${NC}"
        fi
        local tr_lbl _tr_u
        IFS='|' read -r tr_lbl _tr_u <<< "$(_openflux_transport_info "$OF_C_TRANSPORT" "$OF_C_URL")"
        echo -e "\n ${GREEN}Протокол OpenFlux (белые списки)${NC} — $of_svc_st"
        echo -e " Транспорт: ${YELLOW}${tr_lbl} (${OF_C_TRANSPORT})${NC}"
        [ -n "$OF_C_URL" ] && echo -e " URL:       ${CYAN}${OF_C_URL}${NC}"
        echo -e " Ключ:      ${CYAN}$(cat "$OPENFLUX_CLIENTS_DIR/${CLIENT_NAME}/encryption.key" 2>/dev/null || echo "Н/Д")${NC}"
        if [ -n "$OF_LINK" ]; then
            echo -e " Ссылка для OpenFluxAndroid / OpenFluxDesktop / iOS:"
            echo -e " ${CYAN}••••••${NC}"
            echo -e " ${YELLOW}${OF_LINK}${NC}"
            echo -e " ${CYAN}••••••${NC}"
        else
            echo -e " ${YELLOW}Ссылка openflux:// ещё не сгенерирована (проверьте: journalctl -u angum-openflux@${CLIENT_NAME} -n 30).${NC}"
        fi
    fi

    echo ""
    show_client_qr "${CLIENT_CONF}" "${AWG_LINK}" "${NAIVE_LINK}" "${OF_LINK}" "${SUB_LINK}"
}

create_client() {
    if [ ! -f "$WG_CONF" ] && [ ! -f "$NAIVE_CADDYFILE" ] && [ ! -f "$OPENFLUX_CONF" ]; then
        echo -e " ${RED}Ни один протокол (AmneziaWG / NaiveProxy / OpenFlux) не установлен!${NC}"
        sleep 2
        return 1
    fi
    check_dependencies || return 1
    load_settings

    local p_list=()
    [ -f "$WG_CONF" ]         && p_list+=("AmneziaWG 3.1")
    [ -f "$NAIVE_CADDYFILE" ] && p_list+=("NaiveProxy")
    [ -f "$OPENFLUX_CONF" ]   && p_list+=("OpenFlux")
    local p_hdr="" p_item
    for p_item in "${p_list[@]}"; do
        p_hdr+="${p_hdr:+ + }${p_item}"
    done

    clear
    echo -e "${CYAN}=========================================================${NC}"
    echo -e " Создание нового клиента"
    echo -e " Протоколы: ${GREEN}${p_hdr}${NC}"
    echo -e "${CYAN}=========================================================${NC}"

    local RAW_CLIENT_NAME CLIENT_NAME
    echo -e " Введите имя нового клиента (латиница, цифры, дефис):"
    read -r -p " " RAW_CLIENT_NAME
    CLIENT_NAME=$(echo "$RAW_CLIENT_NAME" | tr ' ' '_' | tr -cd 'a-zA-Z0-9_-')

    if [ -z "$CLIENT_NAME" ]; then
        echo -e " ${RED}Имя содержит недопустимые символы или пустое.${NC}"
        read -r -p " Нажмите Enter, чтобы продолжить..."
        return 1
    fi

    local exists_awg=0 exists_naive=0 exists_of=0
    if [ -f "$WG_CONF" ] && (grep -qE "^# Client: ${CLIENT_NAME}( \[PAUSED\])?$" "$WG_CONF" 2>/dev/null || [ -f "$CLIENTS_DIR/${CLIENT_NAME}.conf" ]); then
        exists_awg=1
    fi
    if [ -f "$NAIVE_CADDYFILE" ] && [ -f "$NAIVE_USERS" ] && grep -qE "^(#PAUSED#)?${CLIENT_NAME}:" "$NAIVE_USERS" 2>/dev/null; then
        exists_naive=1
    fi
    if [ -f "$OPENFLUX_CONF" ] && [ -f "$OPENFLUX_CLIENTS_DIR/${CLIENT_NAME}/client.conf" ]; then
        exists_of=1
    fi

    if { [ ! -f "$WG_CONF" ] || [ "$exists_awg" -eq 1 ]; } && \
       { [ ! -f "$NAIVE_CADDYFILE" ] || [ "$exists_naive" -eq 1 ]; } && \
       { [ ! -f "$OPENFLUX_CONF" ] || [ "$exists_of" -eq 1 ]; }; then
        echo -e " ${RED}Клиент '$CLIENT_NAME' уже существует во всех установленных протоколах!${NC}"
        read -r -p " Нажмите Enter, чтобы продолжить..."
        return 1
    fi

    if [ -f "$WG_CONF" ] && [ "$exists_awg" -eq 0 ]; then
        if ! _provision_awg_for_client "$CLIENT_NAME"; then
            echo -e " ${RED}Ошибка при создании профиля AmneziaWG для $CLIENT_NAME!${NC}"
            read -r -p " Нажмите Enter..."
            return 1
        fi
    fi

    if [ -f "$NAIVE_CADDYFILE" ] && [ "$exists_naive" -eq 0 ]; then
        if ! _provision_naive_for_client "$CLIENT_NAME"; then
            echo -e " ${RED}Ошибка при создании профиля NaiveProxy для $CLIENT_NAME!${NC}"
            read -r -p " Нажмите Enter..."
            return 1
        fi
    fi

    if [ -f "$OPENFLUX_CONF" ] && [ "$exists_of" -eq 0 ]; then
        _provision_openflux_for_client "$CLIENT_NAME" "interactive" || true
    fi

    display_unified_client_card "$CLIENT_NAME" "Клиент успешно создан"
}

get_all_unified_clients() {
    {
        if [ -f "$WG_CONF" ]; then
            awk '/^# Client:/ {print $3}' "$WG_CONF" 2>/dev/null
        fi
        if [ -d "$CLIENTS_DIR" ]; then
            for f in "$CLIENTS_DIR"/*.conf; do
                [ -f "$f" ] && basename "$f" .conf
            done
        fi
        if [ -f "$NAIVE_USERS" ]; then
            awk -F':' '!/^[[:space:]]*$/ {
                u=$1
                sub(/^#PAUSED#/, "", u)
                if (u !~ /^#/) print u
            }' "$NAIVE_USERS" 2>/dev/null
        fi
        if [ -f "$OPENFLUX_CONF" ]; then
            _of_list_clients
        fi
    } | sort -u
}

get_client_proto_and_state() {
    local c_name="$1"
    local has_awg=0 has_naive=0 has_of=0 paused=0

    if [ -f "$WG_CONF" ] && (grep -qE "^# Client: ${c_name}( \[PAUSED\])?$" "$WG_CONF" 2>/dev/null || [ -f "$CLIENTS_DIR/${c_name}.conf" ]); then
        has_awg=1
        grep -qFx "# Client: $c_name [PAUSED]" "$WG_CONF" 2>/dev/null && paused=1
    fi
    if [ -f "$NAIVE_CADDYFILE" ] && [ -f "$NAIVE_USERS" ] && grep -qE "^(#PAUSED#)?${c_name}:" "$NAIVE_USERS" 2>/dev/null; then
        has_naive=1
        grep -qE "^#PAUSED#${c_name}:" "$NAIVE_USERS" 2>/dev/null && paused=1
    fi
    if [ -f "$OPENFLUX_CONF" ] && [ -f "$OPENFLUX_CLIENTS_DIR/${c_name}/client.conf" ]; then
        has_of=1
        _of_read_client_conf "$c_name" && [ "$OF_C_PAUSED" = "1" ] && paused=1
    fi

    local p_arr=()
    [ "$has_awg" -eq 1 ]   && p_arr+=("AWG")
    [ "$has_naive" -eq 1 ] && p_arr+=("Naive")
    [ "$has_of" -eq 1 ]    && p_arr+=("OF")

    local p_str="Н/Д"
    if [ ${#p_arr[@]} -eq 1 ]; then
        p_str="Только ${p_arr[0]}"
    elif [ ${#p_arr[@]} -gt 1 ]; then
        local IFS="+"
        p_str="${p_arr[*]}"
        p_str="${p_str//+/ + }"
    fi

    local st_str="ACTIVE"
    [ "$paused" -eq 1 ] && st_str="PAUSED"
    echo "${p_str}|${st_str}|${has_awg}|${has_naive}|${has_of}"
}

list_clients() {
    if [ ! -f "$WG_CONF" ] && [ ! -f "$NAIVE_CADDYFILE" ] && [ ! -f "$OPENFLUX_CONF" ]; then
        echo -e " ${RED}Сервер не установлен!${NC}"
        sleep 2
        return
    fi

    while true; do
        mapfile -t ALL_CLIENTS < <(get_all_unified_clients)
        if [ ${#ALL_CLIENTS[@]} -eq 0 ]; then
            echo -e " ${YELLOW}Клиенты пока не созданы (или все удалены).${NC}"
            sleep 2
            return
        fi

        clear
        echo -e "${CYAN}=========================================================${NC}"
        echo -e " Клиенты: список, управление, конфиги, QR"
        echo -e "${CYAN}=========================================================${NC}"

        local i=1 c_name proto_b state_b has_a has_n has_o st_label
        local states=()
        local protos=()
        local has_a_arr=()
        local has_n_arr=()
        local has_o_arr=()
        local m_lim m_exp m_tok m_rsn meta_badge
        for c_name in "${ALL_CLIENTS[@]}"; do
            IFS='|' read -r proto_b state_b has_a has_n has_o <<< "$(get_client_proto_and_state "$c_name")"
            IFS='|' read -r m_lim m_exp m_tok m_rsn <<< "$(get_client_meta_summary "$c_name")"
            states+=("$state_b")
            protos+=("$proto_b")
            has_a_arr+=("$has_a")
            has_n_arr+=("$has_n")
            has_o_arr+=("$has_o")
            st_label="${GREEN}[АКТИВЕН]${NC}"
            if [ "$state_b" = "PAUSED" ]; then
                if [ "$m_rsn" = "quota" ]; then
                    st_label="${RED}[ПАУЗА: КВОТА]${NC}"
                elif [ "$m_rsn" = "expired" ]; then
                    st_label="${RED}[ПАУЗА: ИСТЁК]${NC}"
                else
                    st_label="${YELLOW}[НА ПАУЗЕ]${NC}"
                fi
            fi
            meta_badge=""
            if { [ -n "$m_lim" ] && [ "$m_lim" != "0" ]; } && [ -n "$m_exp" ]; then
                meta_badge=" ${CYAN}[${m_lim} GiB | до ${m_exp}]${NC}"
            elif [ -n "$m_lim" ] && [ "$m_lim" != "0" ]; then
                meta_badge=" ${CYAN}[${m_lim} GiB]${NC}"
            elif [ -n "$m_exp" ]; then
                meta_badge=" ${CYAN}[до ${m_exp}]${NC}"
            fi
            echo -e " ${YELLOW}$i)${NC} ${c_name} — ${CYAN}[${proto_b}]${NC} ${st_label}${meta_badge}"
            ((i++))
        done

        echo -e "========================================================="
        echo -e " ${YELLOW}D)${NC} Удалить ВСЕХ клиентов"
        echo -e " ${YELLOW}0)${NC} Назад в главное меню"
        echo -e "${CYAN}=========================================================${NC}"
        local CLIENT_CHOICE
        read -r -p " Выберите клиента (1-$((i-1)), D или 0): " CLIENT_CHOICE

        if [[ -z "$CLIENT_CHOICE" || "$CLIENT_CHOICE" == "0" ]]; then
            break
        elif [[ "$CLIENT_CHOICE" =~ ^[dD]$ ]]; then
            delete_all_clients
            return
        elif [[ "$CLIENT_CHOICE" =~ ^[0-9]+$ ]] && (( CLIENT_CHOICE >= 1 && CLIENT_CHOICE < i )); then
            local c_idx=$((CLIENT_CHOICE - 1))
            local SELECTED_CLIENT="${ALL_CLIENTS[$c_idx]}"
            local target_state="${states[$c_idx]}"
            local target_proto="${protos[$c_idx]}"
            local has_a="${has_a_arr[$c_idx]}"
            local has_n="${has_n_arr[$c_idx]}"
            local has_o="${has_o_arr[$c_idx]}"

            echo ""
            if [ "$target_state" = "ACTIVE" ]; then
                echo -e " Выбран клиент: ${CYAN}$SELECTED_CLIENT${NC} [${target_proto}] (${GREEN}АКТИВЕН${NC})"
                echo " 1. Показать конфигурацию, ссылки и QR-коды"
                echo " 2. Приостановить доступ (поставить на паузу)"
            else
                echo -e " Выбран клиент: ${CYAN}$SELECTED_CLIENT${NC} [${target_proto}] (${YELLOW}НА ПАУЗЕ${NC})"
                echo " 1. Показать конфигурацию, ссылки и QR-коды"
                echo " 2. Возобновить доступ (снять с паузы)"
            fi

            local act_choice
            echo " 3. Квота трафика и срок действия (лимит GiB / дата)"
            echo " 4. Обновить токен единой подписки (Karing / Throne)"
            if [ -f "$OPENFLUX_CONF" ]; then
                if [ "$has_o" -eq 1 ]; then
                    echo " 5. Настройки OpenFlux клиента (URL / ключ / логи / отключить)"
                else
                    echo " 5. Подключить OpenFlux для этого клиента"
                fi
                echo " 6. Полностью удалить клиента из всех сервисов"
                echo " 0. Отмена"
                read -r -p " Выберите действие (0-6, Enter - 1): " act_choice
                case "${act_choice:-1}" in
                    3) act_choice="QUOTA" ;;
                    4) act_choice="SUB_ROT" ;;
                    5) act_choice="OF_EDIT" ;;
                    6) act_choice="DEL" ;;
                esac
            else
                echo " 5. Полностью удалить клиента из всех сервисов"
                echo " 0. Отмена"
                read -r -p " Выберите действие (0-5, Enter - 1): " act_choice
                case "${act_choice:-1}" in
                    3) act_choice="QUOTA" ;;
                    4) act_choice="SUB_ROT" ;;
                    5) act_choice="DEL" ;;
                esac
            fi

            case "${act_choice:-1}" in
                1)
                    if { [ -f "$WG_CONF" ] && [ "$has_a" -eq 0 ]; } || { [ -f "$NAIVE_CADDYFILE" ] && [ "$has_n" -eq 0 ]; }; then
                        echo -e "\n${YELLOW} У клиента '$SELECTED_CLIENT' отсутствует профиль${NC}"
                        echo -e "${YELLOW} для одного из установленных протоколов (${target_proto}).${NC}"
                        local sync_ans
                        echo -e " Досоздать недостающий протокол AWG/Naive для '$SELECTED_CLIENT'?"
                        read -r -p " (y/n, Enter - y): " sync_ans
                        if [[ -z "$sync_ans" || "$sync_ans" =~ ^[yY]$ ]]; then
                            [ -f "$WG_CONF" ] && [ "$has_a" -eq 0 ] && _provision_awg_for_client "$SELECTED_CLIENT"
                            [ -f "$NAIVE_CADDYFILE" ] && [ "$has_n" -eq 0 ] && _provision_naive_for_client "$SELECTED_CLIENT"
                        fi
                    fi
                    display_unified_client_card "$SELECTED_CLIENT" "Конфигурация для клиента"
                    ;;
                2)
                    toggle_pause_client "$SELECTED_CLIENT"
                    ;;
                QUOTA)
                    manage_client_quota_expiry "$SELECTED_CLIENT"
                    ;;
                SUB_ROT)
                    regenerate_client_sub_token "$SELECTED_CLIENT"
                    ;;
                OF_EDIT)
                    if [ "$has_o" -eq 0 ]; then
                        _provision_openflux_for_client "$SELECTED_CLIENT" "interactive"
                        if [ -f "$OPENFLUX_CLIENTS_DIR/${SELECTED_CLIENT}/client.conf" ]; then
                            display_unified_client_card "$SELECTED_CLIENT" "Конфигурация для клиента"
                        fi
                    else
                        echo ""
                        echo -e " ${CYAN}OpenFlux для клиента '${SELECTED_CLIENT}':${NC}"
                        echo " 1. Изменить транспорт / URL документа"
                        echo " 2. Ротация ключа шифрования"
                        echo " 3. Перезапустить канал клиента"
                        echo " 4. Показать логи клиента (journalctl)"
                        echo -e " 5. ${RED}Отключить OpenFlux только у этого клиента${NC}"
                        echo " 0. Отмена"
                        local of_sub
                        read -r -p " Выбор (0-5): " of_sub
                        case "$of_sub" in
                            1)
                                if _prompt_openflux_client_transport "$SELECTED_CLIENT"; then
                                    _of_read_client_conf "$SELECTED_CLIENT" || true
                                    OF_C_TRANSPORT="$OF_PROMPT_TR"
                                    OF_C_URL="$OF_PROMPT_URL"
                                    OF_C_ONEME_TOKEN="$OF_PROMPT_TOK"
                                    OF_C_ONEME_UID="$OF_PROMPT_UID"
                                    if [ -n "$OF_PROMPT_CK" ] && [ -f "$OF_PROMPT_CK" ]; then
                                        cp -f "$OF_PROMPT_CK" "$OPENFLUX_CLIENTS_DIR/$SELECTED_CLIENT/yandex-cookies.txt"
                                        OF_C_COOKIES_FILE="$OPENFLUX_CLIENTS_DIR/$SELECTED_CLIENT/yandex-cookies.txt"
                                    else
                                        OF_C_COOKIES_FILE=""
                                    fi
                                    _of_write_client_conf "$SELECTED_CLIENT"
                                    rm -f "$OPENFLUX_CLIENTS_DIR/$SELECTED_CLIENT/share.link" 2>/dev/null || true
                                    reload_active_singbox >/dev/null 2>&1 || true
                                    if [ "${OPENFLUX_ENABLED:-off}" = "on" ] && [ "$OF_C_PAUSED" != "1" ]; then
                                        systemctl enable --now "angum-openflux@${SELECTED_CLIENT}.service" >/dev/null 2>&1 || true
                                        systemctl restart "angum-openflux@${SELECTED_CLIENT}.service" 2>/dev/null || true
                                        sleep 2
                                    fi
                                    _of_refresh_client_link "$SELECTED_CLIENT" >/dev/null 2>&1 || true
                                    invalidate_exit_ip_cache
                                    display_unified_client_card "$SELECTED_CLIENT" "Конфигурация OpenFlux обновлена"
                                fi
                                ;;
                            2)
                                local rot_c
                                read -r -p " Сгенерировать новый ключ OpenFlux для '$SELECTED_CLIENT'? (y/N): " rot_c
                                if [[ "$rot_c" =~ ^[yY]$ ]]; then
                                    rm -f "$OPENFLUX_CLIENTS_DIR/$SELECTED_CLIENT/share.link" 2>/dev/null || true
                                    head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' | write_atomic "$OPENFLUX_CLIENTS_DIR/$SELECTED_CLIENT/encryption.key" 600
                                    chown "$OPENFLUX_USER:$OPENFLUX_USER" "$OPENFLUX_CLIENTS_DIR/$SELECTED_CLIENT/encryption.key"
                                    if systemctl is-active --quiet "angum-openflux@${SELECTED_CLIENT}.service" 2>/dev/null; then
                                        systemctl restart "angum-openflux@${SELECTED_CLIENT}.service" 2>/dev/null || true
                                        sleep 2
                                    fi
                                    _of_refresh_client_link "$SELECTED_CLIENT" >/dev/null 2>&1 || true
                                    display_unified_client_card "$SELECTED_CLIENT" "Ключ OpenFlux обновлён"
                                fi
                                ;;
                            3)
                                _of_read_client_conf "$SELECTED_CLIENT" || true
                                if [ "$OF_C_PAUSED" = "1" ] || [ "${OPENFLUX_ENABLED:-off}" != "on" ]; then
                                    echo -e " ${YELLOW}Невозможно перезапустить: клиент на паузе или OpenFlux остановлен глобально.${NC}"
                                    sleep 2
                                else
                                    rm -f "$OPENFLUX_CLIENTS_DIR/$SELECTED_CLIENT/share.link" 2>/dev/null || true
                                    systemctl restart "angum-openflux@${SELECTED_CLIENT}.service" 2>/dev/null || true
                                    sleep 2
                                    _of_refresh_client_link "$SELECTED_CLIENT" >/dev/null 2>&1 || true
                                    invalidate_exit_ip_cache
                                    echo -e " ${GREEN}Канал OpenFlux для '$SELECTED_CLIENT' перезапущен!${NC}"
                                    sleep 1
                                fi
                                ;;
                            4)
                                clear
                                journalctl -u "angum-openflux@${SELECTED_CLIENT}.service" -n 50 --no-pager
                                echo ""
                                read -r -p " Нажмите Enter..."
                                ;;
                            5)
                                local rm_of
                                read -r -p " Отключить OpenFlux для '$SELECTED_CLIENT'? (y/N): " rm_of
                                if [[ "$rm_of" =~ ^[yY]$ ]]; then
                                    systemctl disable --now "angum-openflux@${SELECTED_CLIENT}.service" >/dev/null 2>&1 || true
                                    rm -rf "$OPENFLUX_CLIENTS_DIR/$SELECTED_CLIENT"
                                    reload_active_singbox >/dev/null 2>&1 || true
                                    invalidate_exit_ip_cache
                                    echo -e " ${YELLOW}OpenFlux отключён для клиента '$SELECTED_CLIENT'.${NC}"
                                    sleep 1
                                fi
                                ;;
                        esac
                    fi
                    ;;
                DEL)
                    local confirm
                    echo -e " ${YELLOW}Вы действительно хотите безвозвратно удалить:${NC}"
                    read -r -p " '$SELECTED_CLIENT' (${target_proto})? (y/n): " confirm
                    if [[ "$confirm" =~ ^[yY]$ ]]; then
                        delete_single_client "$SELECTED_CLIENT"
                        echo -e " ${GREEN}Клиент $SELECTED_CLIENT удален из всех сервисов!${NC}"
                        sleep 1
                    fi
                    ;;
            esac
        else
            echo -e " ${RED}Неверный выбор!${NC}"
            sleep 1
        fi
    done
}

toggle_pause_client() {
    local target="$1"
    local force_mode="${2:-}"
    local proto_b state_b has_a has_n has_o
    IFS='|' read -r proto_b state_b has_a has_n has_o <<< "$(get_client_proto_and_state "$target")"

    local action="pause"
    if [ "$force_mode" = "force_pause" ]; then
        action="pause"
    elif [ "$force_mode" = "force_unpause" ]; then
        action="unpause"
    elif [ "$state_b" = "PAUSED" ]; then
        action="unpause"
    fi

    if [ "$action" = "pause" ]; then
        if [ "$has_a" -eq 1 ] && [ -f "$WG_CONF" ]; then
            local tmp_conf
            tmp_conf=$(mktemp "${WG_CONF}.tmp.$$.XXXXXX") || return 1
            gawk -v client="$target" '
                $0 == ("# Client: " client) {
                    print "# Client: " client " [PAUSED]"
                    in_block=1
                    next
                }
                in_block {
                    if ($0 ~ "^# Client:" || $0 ~ "^\\[Interface\\]") {
                        in_block=0
                        print $0
                    } else if ($0 ~ "^[[:space:]]*$" || $0 ~ "^#PAUSED# ") {
                        print $0
                    } else {
                        print "#PAUSED# " $0
                    }
                    next
                }
                { print $0 }
            ' "$WG_CONF" > "$tmp_conf"
            chmod 600 "$tmp_conf"
            mv -f "$tmp_conf" "$WG_CONF"
            sync_wg_config
        fi
        if [ "$has_n" -eq 1 ] && [ -f "$NAIVE_USERS" ]; then
            sed -i -E "s|^${target}:|#PAUSED#${target}:|" "$NAIVE_USERS"
            rebuild_naive_caddyfile
            reload_or_restart_naive
        fi
        if [ "$has_o" -eq 1 ] && _of_read_client_conf "$target"; then
            [ -x "$WORKDIR/traffic_flush.sh" ] && "$WORKDIR/traffic_flush.sh" >/dev/null 2>&1 || true
            OF_C_PAUSED="1"
            _of_write_client_conf "$target"
            systemctl disable --now "angum-openflux@${target}.service" >/dev/null 2>&1 || true
            reload_active_singbox >/dev/null 2>&1 || true
        fi
        [ -z "$force_mode" ] && echo -e "${YELLOW}Доступ для клиента '$target' приостановлен (${proto_b}).${NC}"
    else
        if [ "$has_a" -eq 1 ] && [ -f "$WG_CONF" ]; then
            local tmp_conf
            tmp_conf=$(mktemp "${WG_CONF}.tmp.$$.XXXXXX") || return 1
            gawk -v client="$target" '
                $0 == ("# Client: " client " [PAUSED]") {
                    print "# Client: " client
                    in_block=1
                    next
                }
                in_block {
                    if ($0 ~ "^# Client:" || $0 ~ "^\\[Interface\\]") {
                        in_block=0
                        print $0
                    } else {
                        sub(/^#PAUSED# /, "", $0)
                        print $0
                    }
                    next
                }
                { print $0 }
            ' "$WG_CONF" > "$tmp_conf"
            chmod 600 "$tmp_conf"
            mv -f "$tmp_conf" "$WG_CONF"
            sync_wg_config
        fi
        if [ "$has_n" -eq 1 ] && [ -f "$NAIVE_USERS" ]; then
            sed -i -E "s|^#PAUSED#${target}:|${target}:|" "$NAIVE_USERS"
            rebuild_naive_caddyfile
            reload_or_restart_naive
        fi
        if [ "$has_o" -eq 1 ] && _of_read_client_conf "$target"; then
            OF_C_PAUSED="0"
            _of_write_client_conf "$target"
            reload_active_singbox >/dev/null 2>&1 || true
            if [ "${OPENFLUX_ENABLED:-off}" = "on" ]; then
                systemctl enable --now "angum-openflux@${target}.service" >/dev/null 2>&1 || true
            fi
        fi
        _set_client_meta_field "$target" "auto_paused_reason" "" >/dev/null 2>&1 || true
        [ -z "$force_mode" ] && echo -e "${GREEN}Доступ для клиента '$target' возобновлен (${proto_b})!${NC}"
    fi
    rebuild_client_subscriptions >/dev/null 2>&1 || true
    [ -z "$force_mode" ] && sleep 1
}

delete_all_clients() {
    local silent="${1:-}"
    if [ ! -f "$WG_CONF" ] && [ ! -f "$NAIVE_CADDYFILE" ] && [ ! -f "$OPENFLUX_CONF" ]; then
        [ "$silent" != "silent" ] && { echo -e "${RED}Сервер не установлен!${NC}"; sleep 2; }
        return
    fi

    if [ "$silent" != "silent" ]; then
        local confirm
        echo -e " Вы действительно хотите удалить ВСЕХ клиентов"
        read -r -p "  AWG 3.1, NaiveProxy и OpenFlux? (y/n): " confirm
        [[ ! "$confirm" =~ ^[yY]$ ]] && return
    fi

    load_settings 2>/dev/null || true

    if [ -f "$WG_CONF" ]; then
        local tmp_conf
        tmp_conf=$(mktemp "${WG_CONF}.tmp.$$.XXXXXX") || return 1
        awk '/^# Client:|^\[Peer\]|^#PAUSED# \[Peer\]/ {exit} {print}' "$WG_CONF" > "$tmp_conf"
        chmod 600 "$tmp_conf"
        mv -f "$tmp_conf" "$WG_CONF"
        rm -f "$CLIENTS_DIR"/*.conf
        CLIENT_COUNTER=0
        save_settings
        check_file_permissions
        sync_wg_config
    fi

    if [ -f "$NAIVE_USERS" ]; then
        : > "$NAIVE_USERS"
        chmod 600 "$NAIVE_USERS"
        if [ -f "$NAIVE_CADDYFILE" ]; then
            rebuild_naive_caddyfile
            reload_or_restart_naive
        fi
    fi

    if [ -d "$OPENFLUX_CLIENTS_DIR" ]; then
        local c_of
        while IFS= read -r c_of; do
            [ -n "$c_of" ] && systemctl disable --now "angum-openflux@${c_of}.service" >/dev/null 2>&1 || true
        done < <(_of_list_clients)
        rm -rf "${OPENFLUX_CLIENTS_DIR:?}"/*
        reload_active_singbox >/dev/null 2>&1 || true
    fi

    rm -f "$WORKDIR/client_traffic.json" "$TRAFFIC_STATE" "$CLIENT_META" 2>/dev/null || true
    rm -rf "${SUBS_DIR:?}"/* 2>/dev/null || true
    rebuild_client_subscriptions >/dev/null 2>&1 || true

    if [ "$silent" != "silent" ]; then
        echo -e "${GREEN}Все клиенты (AWG 3.1, NaiveProxy и OpenFlux) удалены!${NC}"
        read -r -p " Нажмите Enter, чтобы продолжить..."
    fi
}

sync_existing_clients_across_protocols() {
    mapfile -t ALL_CLIENTS < <(get_all_unified_clients)
    [ ${#ALL_CLIENTS[@]} -eq 0 ] && return 0
    local c_name proto_b state_b has_a has_n has_o
    for c_name in "${ALL_CLIENTS[@]}"; do
        IFS='|' read -r proto_b state_b has_a has_n has_o <<< "$(get_client_proto_and_state "$c_name")"
        if [ -f "$WG_CONF" ] && [ "$has_a" -eq 0 ]; then
            _provision_awg_for_client "$c_name"
            [ "$state_b" = "PAUSED" ] && toggle_pause_client "$c_name" "force_pause"
        fi
        if [ -f "$NAIVE_CADDYFILE" ] && [ "$has_n" -eq 0 ]; then
            _provision_naive_for_client "$c_name"
            [ "$state_b" = "PAUSED" ] && toggle_pause_client "$c_name" "force_pause"
        fi
        if [ -f "$OPENFLUX_CONF" ] && [ "$has_o" -eq 0 ]; then
            _provision_openflux_for_client "$c_name" "auto_only"
            if [ -f "$OPENFLUX_CLIENTS_DIR/${c_name}/client.conf" ] && [ "$state_b" = "PAUSED" ]; then
                toggle_pause_client "$c_name" "force_pause"
            fi
        fi
    done
}

show_status() {
    load_settings 2>/dev/null || true
    setup_traffic_accounting
    "$WORKDIR/traffic_flush.sh" >/dev/null 2>&1 || true

    clear
    echo -e "${CYAN}=========================================================${NC}"
    echo -e " Статистика подключений, активность и трафик клиентов"
    echo -e "${CYAN}=========================================================${NC}\n"

    mapfile -t ALL_CLIENTS < <(get_all_unified_clients)
    if [ ${#ALL_CLIENTS[@]} -eq 0 ]; then
        echo -e " ${YELLOW}Клиенты еще не созданы.${NC}\n"
        echo -e "${CYAN}=========================================================${NC}"
        read -r -p " Нажмите Enter для возврата в меню..."
        return
    fi

    python3 - "$WORKDIR/client_traffic.json" "$CLIENT_META" "${ALL_CLIENTS[@]}" << 'PY_EOF'
import sys, os, json, time, datetime

db_path = sys.argv[1]
meta_path = sys.argv[2]
client_list = sys.argv[3:]
now_ts = int(time.time())
today_dt = datetime.date.today()

CYAN   = "\033[0;36m"
GREEN  = "\033[0;32m"
YELLOW = "\033[1;33m"
RED    = "\033[0;31m"
NC     = "\033[0m"

db = {}
if os.path.exists(db_path):
    try:
        with open(db_path, "r", encoding="utf-8") as f:
            db = json.load(f)
    except Exception:
        pass

meta_db = {}
if os.path.exists(meta_path):
    try:
        with open(meta_path, "r", encoding="utf-8") as f:
            meta_db = json.load(f).get("clients", {})
    except Exception:
        pass

clients_db = db.get("clients", {})

def fmt_b(b):
    b = float(b)
    if b < 1024:
        return f"{int(b)} B"
    elif b < 1048576:
        return f"{b/1024:.2f} KiB"
    elif b < 1073741824:
        return f"{b/1048576:.2f} MiB"
    elif b < 1099511627776:
        return f"{b/1073741824:.2f} GiB"
    return f"{b/1099511627776:.2f} TiB"

def fmt_last_seen(c_rec):
    awg_ts = int(c_rec.get("awg_last_seen", 0) or 0)
    naive_ts = int(c_rec.get("naive_last_seen", 0) or 0)
    of_ts = int(c_rec.get("of_last_seen", 0) or 0)
    naive_act = int(c_rec.get("naive_active", 0) or 0)
    of_act = int(c_rec.get("of_active", 0) or 0)

    awg_online = (awg_ts > 0 and (now_ts - awg_ts) <= 180)
    naive_online = (naive_act > 0 or (naive_ts > 0 and (now_ts - naive_ts) <= 180))
    of_online = (of_act > 0 or (of_ts > 0 and (now_ts - of_ts) <= 180))

    if awg_online or naive_online or of_online:
        srcs = []
        if awg_online:
            srcs.append("AWG")
        if naive_online:
            srcs.append(f"Naive:{naive_act}" if naive_act > 0 else "Naive")
        if of_online:
            srcs.append("OpenFlux")
        best_ts = max(awg_ts, naive_ts, of_ts, now_ts if (naive_act > 0 or of_act > 0) else 0)
        dt_s = datetime.datetime.fromtimestamp(best_ts).strftime("%d.%m.%Y %H:%M:%S")
        return f"{GREEN}ОНЛАЙН сейчас{NC} ({dt_s}, {' + '.join(srcs)})"

    best_ts = max(awg_ts, naive_ts, of_ts)
    if best_ts <= 0:
        return f"{YELLOW}Еще не подключался{NC}"
    if best_ts == awg_ts:
        proto_src = "AWG"
    elif best_ts == naive_ts:
        proto_src = "Naive"
    else:
        proto_src = "OpenFlux"
    diff = max(0, now_ts - best_ts)
    dt_s = datetime.datetime.fromtimestamp(best_ts).strftime("%d.%m.%Y %H:%M:%S")
    if diff < 3600:
        ago = f"{diff // 60}м. назад"
    elif diff < 86400:
        ago = f"{diff // 3600}ч. {(diff % 3600) // 60}м. назад"
    else:
        ago = f"{diff // 86400} дн. {(diff % 86400) // 3600}ч. назад"
    return f"{YELLOW}{dt_s}{NC} ({ago}, {proto_src})"

for idx, c_name in enumerate(client_list, 1):
    c_rec = clients_db.get(c_name, {})
    awg_dl = int(c_rec.get("awg_month_dl", 0) or 0)
    awg_ul = int(c_rec.get("awg_month_ul", 0) or 0)
    awg_tot = awg_dl + awg_ul

    naive_dl = int(c_rec.get("naive_month_dl", 0) or 0)
    naive_ul = int(c_rec.get("naive_month_ul", 0) or 0)
    naive_tot = naive_dl + naive_ul

    of_dl = int(c_rec.get("of_month_dl", 0) or 0)
    of_ul = int(c_rec.get("of_month_ul", 0) or 0)
    of_tot = of_dl + of_ul

    tot_dl = awg_dl + naive_dl + of_dl
    tot_ul = awg_ul + naive_ul + of_ul
    tot_all = tot_dl + tot_ul

    last_str = fmt_last_seen(c_rec)

    m_rec = meta_db.get(c_name, {})
    lim_gb = float(m_rec.get("limit_gb", 0) or 0)
    exp_d = str(m_rec.get("expire_date", "") or "").strip()
    lim_parts = []
    if lim_gb > 0:
        pct = min(999.9, (tot_all / (lim_gb * 1073741824.0)) * 100.0)
        col = RED if pct >= 100.0 else (YELLOW if pct >= 85.0 else CYAN)
        lim_parts.append(f"Квота: {col}{fmt_b(tot_all)} / {lim_gb:g} GiB ({pct:.1f}%){NC}")
    if exp_d:
        try:
            d_left = (datetime.date.fromisoformat(exp_d) - today_dt).days
            if d_left < 0:
                lim_parts.append(f"Срок: {RED}ИСТЁК ({exp_d}){NC}")
            elif d_left <= 7:
                lim_parts.append(f"Срок: {YELLOW}до {exp_d} (осталось {d_left} дн.){NC}")
            else:
                lim_parts.append(f"Срок: {GREEN}до {exp_d}{NC} ({d_left} дн.)")
        except Exception:
            lim_parts.append(f"Срок: {YELLOW}до {exp_d}{NC}")

    print(f" {YELLOW}{idx}){NC} Клиент: {GREEN}{c_name}{NC}")
    print(f"    Активность: {last_str}")
    if lim_parts:
        print(f"    Лимиты:     {' | '.join(lim_parts)}")
    print(f"    Трафик:      {CYAN}↓ {fmt_b(tot_dl)} | ↑ {fmt_b(tot_ul)} | ↓↑ {fmt_b(tot_all)}{NC}")
    print(f"    ├─ AWG:      ↓ {fmt_b(awg_dl)} | ↑ {fmt_b(awg_ul)} | ↓↑ {fmt_b(awg_tot)}")
    print(f"    ├─ Naive:    ↓ {fmt_b(naive_dl)} | ↑ {fmt_b(naive_ul)} | ↓↑ {fmt_b(naive_tot)}")
    print(f"    └─ OpenFlux: ↓ {fmt_b(of_dl)} | ↑ {fmt_b(of_ul)} | ↓↑ {fmt_b(of_tot)}\n")
PY_EOF

    echo -e "${CYAN}=========================================================${NC}"
    read -r -p " Нажмите Enter для возврата в меню..."
}
