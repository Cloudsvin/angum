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
elif mode == "clear_xray":
    for c in db.get("clients", {}).values():
        for k in ("xray_month_dl", "xray_month_ul", "xray_last_seen"):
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
elif mode == "clear_ips":
    if arg:
        c_rec = db.get("clients", {}).get(arg)
        if isinstance(c_rec, dict):
            c_rec["recent_ips"] = {}
    else:
        for c in db.get("clients", {}).values():
            if isinstance(c, dict):
                c["recent_ips"] = {}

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
       grep -q "sharing_guard_v5" "$WORKDIR/traffic_flush.sh" 2>/dev/null && \
       grep -q "traffic_flush_v8_ipv4mapped" "$WORKDIR/traffic_flush.sh" 2>/dev/null && \
       [ -f /etc/systemd/system/angum-traffic.timer ]; then
        return 0
    fi

    ensure_openflux_stats_nft

    write_atomic "$WORKDIR/traffic_flush.sh" 700 << 'EOF'
#!/bin/bash
# traffic_flush_v6_portal_fix traffic_flush_v7_paused_fix traffic_flush_v8_ipv4mapped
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
        "of_active": 0, "of_last_seen": 0,
        "xray_month_dl": 0, "xray_month_ul": 0,
        "xray_last_seen": 0,
        "recent_ips": {}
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
                for k in ("awg_last_seen", "naive_last_seen", "of_last_seen", "xray_last_seen",
                          "awg_seen_dl", "awg_seen_ul", "naive_seen_dl", "naive_seen_ul",
                          "of_seen_dl", "of_seen_ul", "of_seen_in", "of_seen_out"):
                    rec[k] = int(c_v.get(k, 0) or 0)
                rec["of_boot_id"] = str(c_v.get("of_boot_id", "") or "")
                raw_rips = c_v.get("recent_ips", {})
                if isinstance(raw_rips, dict):
                    rec["recent_ips"] = {
                        str(ip_k): int(ip_ts)
                        for ip_k, ip_ts in raw_rips.items()
                        if isinstance(ip_ts, (int, float)) and (now_ts - int(ip_ts)) <= 120
                    }
                if same_month:
                    for k in ("awg_month_dl", "awg_month_ul", "naive_month_dl", "naive_month_ul",
                              "of_month_dl", "of_month_ul", "xray_month_dl", "xray_month_ul"):
                        rec[k] = int(c_v.get(k, 0) or 0)
                db["clients"][c_k] = rec
    except Exception:
        pass

clients = db["clients"]

# sharing_guard_v5
import ipaddress

def ensure_client(c):
    if c not in clients:
        clients[c] = make_empty_client()
    return clients[c]

def record_public_ip(c_rec, raw_ip, ts_val=None):
    if not raw_ip:
        return
    ip_s = str(raw_ip).strip()
    if ip_s.startswith("["):
        ip_s = ip_s.split("]", 1)[0].lstrip("[")
    elif ip_s.count(":") == 1 and "." in ip_s:
        ip_s = ip_s.split(":", 1)[0]
    if not ip_s:
        return
    try:
        ip_obj = ipaddress.ip_address(ip_s)
        if isinstance(ip_obj, ipaddress.IPv6Address) and ip_obj.ipv4_mapped:
            ip_obj = ip_obj.ipv4_mapped
        if ip_obj.is_loopback or ip_obj.is_private or ip_obj.is_link_local or ip_obj.is_unspecified or ip_obj.is_multicast:
            return
        norm_ip = str(ip_obj)
    except ValueError:
        return
    t_use = int(ts_val) if ts_val else now_ts
    if (now_ts - t_use) > 120:
        return
    rips = c_rec.setdefault("recent_ips", {})
    prev = int(rips.get(norm_ip, 0) or 0)
    if t_use > prev:
        rips[norm_ip] = t_use

pub_to_client = {}
awg_paused_set = set()
if os.path.exists(wg_conf):
    cur_c = None
    with open(wg_conf, "r", encoding="utf-8", errors="ignore") as f:
        for line in f:
            s = line.strip()
            if s.startswith("# Client:"):
                raw = s.split(":", 1)[1].strip()
                is_p = False
                if raw.endswith("[PAUSED]"):
                    raw = raw[:-8].strip()
                    is_p = True
                if raw:
                    cur_c = raw
                    if is_p:
                        awg_paused_set.add(cur_c)
                    ensure_client(cur_c)
            elif "PublicKey" in s and "=" in s and cur_c:
                pk = s.split("=", 1)[1].strip()
                pub_to_client[pk] = cur_c
                cur_c = None

valid_naive_users = set()
naive_paused_set = set()
if os.path.exists(naive_users):
    with open(naive_users, "r", encoding="utf-8", errors="ignore") as f:
        for line in f:
            s = line.strip()
            if not s or ":" not in s:
                continue
            u = s.split(":", 1)[0]
            is_p = False
            if u.startswith("#PAUSED#"):
                u = u[8:]
                is_p = True
            if u and not u.startswith("#"):
                valid_naive_users.add(u)
                if is_p:
                    naive_paused_set.add(u)
                ensure_client(u)

of_paused_set = set()
if of_clients_dir and os.path.isdir(of_clients_dir):
    for _of_e in os.listdir(of_clients_dir):
        _of_cf = os.path.join(of_clients_dir, _of_e, "client.conf")
        if os.path.isfile(_of_cf):
            try:
                if "OPENFLUX_PAUSED=1" in open(_of_cf, "r", encoding="utf-8", errors="ignore").read():
                    of_paused_set.add(_of_e)
            except Exception:
                pass

paused_clients = awg_paused_set | naive_paused_set | of_paused_set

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
        dump_out = subprocess.check_output(["awg", "show", "wg0", "dump"], stderr=subprocess.DEVNULL, text=True)
        for line in dump_out.splitlines()[1:]:
            parts = line.split("\t")
            if len(parts) >= 5 and parts[0] in pub_to_client:
                ep = parts[2].strip()
                hs_t = int(parts[4] or 0)
                if ep and ep != "(none)" and hs_t > 0 and (now_ts - hs_t) <= 120:
                    ep_ip = ep.rsplit(":", 1)[0].strip("[]") if ":" in ep else ep
                    record_public_ip(ensure_client(pub_to_client[parts[0]]), ep_ip, hs_t)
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
            if proc_alive:
                for u_ip in (u_rec.get("ips") or []):
                    record_public_ip(c_rec, u_ip, now_ts)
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

# Poll Xray-core gRPC StatsService (with -reset) if running
xray_bin_p = os.path.join(os.path.dirname(db_path), "xray", "xray")
xray_cfg_p = os.path.join(os.path.dirname(db_path), "xray", "config.json")
if os.path.isfile(xray_cfg_p) and os.access(xray_bin_p, os.X_OK):
    try:
        xr_p = subprocess.run(
            [xray_bin_p, "api", "statsquery", "--server=127.0.0.1:10085", "-pattern", "user>>>", "-reset"],
            capture_output=True, text=True, timeout=4
        )
        if xr_p.returncode == 0 and xr_p.stdout.strip():
            xr_raw = xr_p.stdout.strip()
            j_s, j_e = xr_raw.find("{"), xr_raw.rfind("}")
            if j_s >= 0 and j_e > j_s:
                xr_data = json.loads(xr_raw[j_s:j_e + 1])
            else:
                xr_data = {}
            for st_item in (xr_data.get("stat") or []):
                sname = str(st_item.get("name", "") or "")
                sval = int(st_item.get("value", 0) or 0)
                if sval <= 0:
                    continue
                m_xr = re.match(r"^user>>>([^>]+)>>>traffic>>>(uplink|downlink)$", sname)
                if not m_xr:
                    continue
                u_name, u_dir = m_xr.group(1), m_xr.group(2)
                c_rec = ensure_client(u_name)
                if u_dir == "downlink":
                    c_rec["xray_month_dl"] += sval
                else:
                    c_rec["xray_month_ul"] += sval
                c_rec["xray_last_seen"] = now_ts
    except Exception:
        pass

# Parse Xray tmpfs access log for Anti-Sharing IP tracking & auto-truncate if > 2 MiB
xray_access_log = "/run/angum-xray-access.log"
if os.path.isfile(xray_access_log):
    try:
        st_sz = os.path.getsize(xray_access_log)
        with open(xray_access_log, "rb") as xf:
            if st_sz > 262144:
                xf.seek(st_sz - 262144)
                xf.readline()
            tail_lines = xf.read().decode("utf-8", errors="ignore").splitlines()
        for xln in tail_lines:
            m_ac = re.search(r"^(\d{4}/\d{2}/\d{2} \d{2}:\d{2}:\d{2}).*?from (?:tcp:|udp:)?(\[[0-9a-fA-F:.]+\]|\d{1,3}(?:\.\d{1,3}){3}|[0-9a-fA-F:]+?)(?::\d+)?\s.*?email:\s*(\S+)", xln)
            if not m_ac:
                continue
            ts_str, raw_ip, u_em = m_ac.group(1), m_ac.group(2), m_ac.group(3)
            try:
                line_ts = int(datetime.datetime.strptime(ts_str, "%Y/%m/%d %H:%M:%S").timestamp())
            except Exception:
                continue
            if (now_ts - line_ts) <= 120:
                record_public_ip(ensure_client(u_em), raw_ip, line_ts)
        if st_sz > 2097152:
            keep = tail_lines[-1000:]
            payload_b = ("\n".join(keep) + ("\n" if keep else "")).encode("utf-8")
            with open(xray_access_log, "r+b") as xf_w:
                xf_w.seek(0)
                xf_w.write(payload_b)
                xf_w.truncate()
    except Exception:
        pass

tot_dl = sum(c["awg_month_dl"] + c["naive_month_dl"] + c["xray_month_dl"] + c["of_month_dl"] for c in clients.values())
tot_ul = sum(c["awg_month_ul"] + c["naive_month_ul"] + c["xray_month_ul"] + c["of_month_ul"] for c in clients.values())

tmp_st = f"{state_conf}.tmp.{os.getpid()}"
with open(tmp_st, "w", encoding="utf-8") as sf:
    sf.write(f'SAVED_YM="{cur_ym}"\nACCUM_RX={tot_ul}\nACCUM_TX={tot_dl}\n')
os.chmod(tmp_st, 0o600)
os.replace(tmp_st, state_conf)

# Enforce per-client monthly traffic quotas and expiration dates (skipped on worker nodes when ANGUM_LOCAL_QUOTA_ENFORCE=off)
meta_path = os.path.join(os.path.dirname(db_path), "client_meta.json")
settings_path = os.path.join(os.path.dirname(db_path), "settings.conf")
local_quota_enforce = True
sharing_guard_on = True
sharing_max_ips = 3
sharing_pause_min = 15
if os.path.exists(settings_path):
    try:
        with open(settings_path, "r", encoding="utf-8", errors="ignore") as sf_q:
            for ln in sf_q:
                s_ln = ln.strip()
                if s_ln.startswith("ANGUM_LOCAL_QUOTA_ENFORCE="):
                    qv = s_ln.split("=", 1)[1].strip().strip('"').lower()
                    if qv in ("off", "0", "false", "no"):
                        local_quota_enforce = False
                elif s_ln.startswith("SHARING_GUARD="):
                    sv = s_ln.split("=", 1)[1].strip().strip('"').lower()
                    sharing_guard_on = sv not in ("off", "0", "false", "no")
                elif s_ln.startswith("SHARING_MAX_IPS="):
                    try:
                        sharing_max_ips = max(2, int(s_ln.split("=", 1)[1].strip().strip('"')))
                    except Exception:
                        pass
                elif s_ln.startswith("SHARING_PAUSE_MIN="):
                    try:
                        sharing_pause_min = max(1, int(s_ln.split("=", 1)[1].strip().strip('"')))
                    except Exception:
                        pass
    except Exception:
        pass
actions_path = "/run/angum-limit-actions.tmp"
today_str = datetime.datetime.now().strftime("%Y-%m-%d")
actions = []
meta_changed = False
m_clients = {}
if not local_quota_enforce and os.path.exists(meta_path):
    try:
        with open(meta_path, "r", encoding="utf-8") as mf0:
            _m0 = json.load(mf0)
        if isinstance(_m0, dict) and isinstance(_m0.get("clients"), dict):
            m_clients = _m0["clients"]
    except Exception:
        pass

if local_quota_enforce and os.path.exists(meta_path):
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
                int(c_tr.get("xray_month_dl", 0) or 0) + int(c_tr.get("xray_month_ul", 0) or 0) +
                int(c_tr.get("of_month_dl", 0) or 0) + int(c_tr.get("of_month_ul", 0) or 0)
            )

            is_expired = bool(exp_date and re.match(r"^\d{4}-\d{2}-\d{2}$", exp_date) and today_str > exp_date)
            is_over_quota = bool(limit_gb > 0 and c_tot >= int(limit_gb * 1073741824))
            auto_resume_at = int(m_rec.get("auto_resume_at", 0) or 0)
            active_ips = sorted(
                ip_k for ip_k, ip_ts in (c_tr.get("recent_ips") or {}).items()
                if (now_ts - int(ip_ts or 0)) <= 120
            )
            is_sharing = bool(sharing_guard_on and len(active_ips) >= sharing_max_ips)

            if month_rolled and auto_reason == "quota" and not is_expired and not is_over_quota:
                m_rec["auto_paused_reason"] = ""
                m_rec["auto_resume_at"] = 0
                meta_changed = True
                actions.append(("unpause", c_name, "monthly_reset"))
            elif auto_reason == "sharing" and auto_resume_at > 0 and now_ts >= auto_resume_at and not is_expired and not is_over_quota:
                m_rec["auto_paused_reason"] = ""
                m_rec["auto_resume_at"] = 0
                c_tr["recent_ips"] = {}
                meta_changed = True
                actions.append(("unpause", c_name, "sharing_expired"))
            elif is_expired:
                if auto_reason != "expired":
                    m_rec["auto_paused_reason"] = "expired"
                    m_rec["auto_resume_at"] = 0
                    meta_changed = True
                    actions.append(("pause", c_name, "expired"))
            elif is_over_quota:
                if auto_reason != "quota":
                    m_rec["auto_paused_reason"] = "quota"
                    m_rec["auto_resume_at"] = 0
                    meta_changed = True
                    actions.append(("pause", c_name, "quota"))
            elif is_sharing:
                if auto_reason != "sharing":
                    m_rec["auto_paused_reason"] = "sharing"
                    m_rec["auto_resume_at"] = now_ts + (sharing_pause_min * 60)
                    meta_changed = True
                    ip_sample = ",".join(active_ips[:5])
                    actions.append(("pause", c_name, f"sharing:{len(active_ips)}:{sharing_pause_min}:{ip_sample}"))
            else:
                # Proactive soft warnings to bound client (once per month / per expiry date)
                if limit_gb > 0 and not is_over_quota:
                    lim_bytes = int(limit_gb * 1073741824)
                    if lim_bytes > 0 and c_tot >= int(lim_bytes * 0.8) and str(m_rec.get("warned_quota_ym", "")) != cur_ym:
                        pct = min(99, int((c_tot * 100) // lim_bytes))
                        m_rec["warned_quota_ym"] = cur_ym
                        meta_changed = True
                        actions.append(("warn_quota", c_name, f"{pct}:{limit_gb:g}"))
                if exp_date and re.match(r"^\d{4}-\d{2}-\d{2}$", exp_date) and not is_expired:
                    try:
                        d_left = (datetime.date.fromisoformat(exp_date) - datetime.date.today()).days
                        if 1 <= d_left <= 3 and str(m_rec.get("warned_expire_date", "")) != exp_date:
                            m_rec["warned_expire_date"] = exp_date
                            meta_changed = True
                            actions.append(("warn_expire", c_name, f"{d_left}:{exp_date}"))
                    except Exception:
                        pass

        if meta_changed:
            tmp_m = f"{meta_path}.tmp.{os.getpid()}"
            with open(tmp_m, "w", encoding="utf-8") as mf:
                json.dump(meta, mf, indent=2, ensure_ascii=False)
            os.chmod(tmp_m, 0o600)
            os.replace(tmp_m, meta_path)
    except Exception:
        pass

tmp_db = f"{db_path}.tmp.{os.getpid()}"
with open(tmp_db, "w", encoding="utf-8") as f:
    json.dump(db, f, indent=2, ensure_ascii=False)
os.chmod(tmp_db, 0o600)
os.replace(tmp_db, db_path)

if actions:
    try:
        with open(actions_path, "w", encoding="utf-8") as af:
            for act, cn, rsn in actions:
                af.write(f"{act}|{cn}|{rsn}\n")
        os.chmod(actions_path, 0o600)
    except Exception:
        pass

for _act_k, _act_cn, _act_rsn in actions:
    if _act_k == "pause":
        paused_clients.add(_act_cn)
    elif _act_k == "unpause":
        paused_clients.discard(_act_cn)

# Live web-portal status.json update (atomic, no Nginx reload needed)
if os.path.isdir("/var/lib/angum-subs") and isinstance(m_clients, dict):
    def _live_pause_ru(rsn, resume_at):
        r = str(rsn or "").strip()
        if r == "sharing" or r.startswith("sharing:"):
            rem = int(resume_at or 0) - now_ts
            if rem > 60:
                return f"лимит устройств (авто-снятие через ~{max(1, (rem + 59) // 60)} мин)"
            return "лимит устройств"
        if r == "quota":
            return "исчерпана месячная квота"
        if r == "expired":
            return "истёк срок действия"
        return r

    for c_name, m_rec in m_clients.items():
        tok = str((m_rec or {}).get("sub_token", "") or "").strip()
        if not tok:
            continue
        c_sub_dir = os.path.join("/var/lib/angum-subs", tok)
        if not os.path.isdir(c_sub_dir):
            continue
        c_tr = clients.get(c_name, {})
        c_dl = int(c_tr.get("awg_month_dl", 0) or 0) + int(c_tr.get("naive_month_dl", 0) or 0) + int(c_tr.get("xray_month_dl", 0) or 0) + int(c_tr.get("of_month_dl", 0) or 0)
        c_ul = int(c_tr.get("awg_month_ul", 0) or 0) + int(c_tr.get("naive_month_ul", 0) or 0) + int(c_tr.get("xray_month_ul", 0) or 0) + int(c_tr.get("of_month_ul", 0) or 0)
        c_ls = int(c_tr.get("last_seen", 0) or 0)
        c_paused = c_name in paused_clients
        c_online = (not c_paused) and c_ls > 0 and (now_ts - c_ls) <= 180
        c_ar = str((m_rec or {}).get("auto_paused_reason", "") or "")
        c_ara = int((m_rec or {}).get("auto_resume_at", 0) or 0)
        st_obj = {
            "client": c_name,
            "status": "paused" if c_paused else ("online" if c_online else "active"),
            "paused": c_paused,
            "pause_reason": _live_pause_ru(c_ar, c_ara) if c_paused else "",
            "auto_resume_at": c_ara if c_paused else 0,
            "online": c_online,
            "last_seen": c_ls,
            "dl_bytes": c_dl,
            "ul_bytes": c_ul,
            "total_bytes": c_dl + c_ul,
            "limit_gb": float((m_rec or {}).get("limit_gb", 0) or 0),
            "expire_date": str((m_rec or {}).get("expire_date", "") or ""),
            "updated_at": now_ts,
        }
        try:
            tmp_st_f = os.path.join(c_sub_dir, f".status.json.tmp.{os.getpid()}")
            with open(tmp_st_f, "w", encoding="utf-8") as sf:
                json.dump(st_obj, sf, ensure_ascii=False, separators=(",", ":"))
            os.chmod(tmp_st_f, 0o644)
            os.replace(tmp_st_f, os.path.join(c_sub_dir, "status.json"))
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
            /usr/local/bin/angum --unpause-auto "$_cn" "$_rsn" >/dev/null 2>&1 || true
        elif [ "$_act" = "warn_quota" ]; then
            /usr/local/bin/angum --notify-event "client_quota_warn" "$_cn" "$_rsn" >/dev/null 2>&1 || true
        elif [ "$_act" = "warn_expire" ]; then
            /usr/local/bin/angum --notify-event "client_expire_warn" "$_cn" "$_rsn" >/dev/null 2>&1 || true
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
import sys, os, json, secrets, tempfile, uuid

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
if not rec.get("xray_uuid"):
    rec["xray_uuid"] = str(uuid.uuid4())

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

reissue_client_keys() {
    local target="$1"
    [ -n "$target" ] || return 1
    load_settings 2>/dev/null || true
    ensure_vpn_gen

    local proto_b state_b has_a has_n has_o has_x
    IFS='|' read -r proto_b state_b has_a has_n has_o has_x <<< "$(get_client_proto_and_state "$target")"

    # 1. Rotate subscription token (invalidates old /s/<token> & web portal immediately)
    ensure_client_meta_record "$target" "1" >/dev/null

    # 2. AmneziaWG 3.1: new PrivateKey/PublicKey + PresharedKey, preserving IP & paused state (zero-downtime syncconf)
    if [ "$has_a" -eq 1 ] && [ -f "$WG_CONF" ]; then
        local c_ip="" c_priv c_pub c_psk srv_priv srv_pub
        c_ip=$(gawk -v client="$target" '
            $0 == ("# Client: " client) || $0 == ("# Client: " client " [PAUSED]") { in_b=1; next }
            in_b {
                if ($0 ~ "^# Client:" || $0 ~ "^\\[Interface\\]") exit
                if (match($0, /AllowedIPs[[:space:]]*=[[:space:]]*([0-9.]+)\/32/, m)) { print m[1]; exit }
            }
        ' "$WG_CONF")
        if [ -z "$c_ip" ] && [ -f "$CLIENTS_DIR/${target}.conf" ]; then
            c_ip=$(grep -m1 "^Address" "$CLIENTS_DIR/${target}.conf" | cut -d'=' -f2 | cut -d'/' -f1 | tr -d ' \t\r\n')
        fi
        srv_priv=$(grep -m1 "^[[:space:]]*PrivateKey" "$WG_CONF" | cut -d '=' -f 2- | tr -d ' \t\r\n')
        if [ -n "$c_ip" ] && [ -n "$srv_priv" ] && command -v awg >/dev/null 2>&1; then
            c_priv=$(awg genkey)
            c_pub=$(echo "$c_priv" | awg pubkey)
            c_psk=$(awg genpsk)
            srv_pub=$(echo "$srv_priv" | awg pubkey)

            local c_conf="$CLIENTS_DIR/${target}.conf" tmp_c
            mkdir -p "$CLIENTS_DIR"
            tmp_c=$(mktemp "${c_conf}.tmp.$$.XXXXXX")
            if python3 "$WORKDIR/vpn_gen.py" --render "$SETTINGS_CONF" \
                "$c_ip" "$c_priv" "$srv_pub" "$c_psk" "0.0.0.0/0" > "$tmp_c"; then
                chmod 600 "$tmp_c"
                mv -f "$tmp_c" "$c_conf"
                local tmp_wg
                tmp_wg=$(mktemp "${WG_CONF}.tmp.$$.XXXXXX")
                gawk -v client="$target" -v pub="$c_pub" -v psk="$c_psk" '
                    $0 == ("# Client: " client) { in_b=1; pfx=""; print; next }
                    $0 == ("# Client: " client " [PAUSED]") { in_b=1; pfx="#PAUSED# "; print; next }
                    in_b {
                        if ($0 ~ "^# Client:" || $0 ~ "^\\[Interface\\]") { in_b=0; print; next }
                        if ($0 ~ /^(#PAUSED# )?PublicKey[[:space:]]*=/) { print pfx "PublicKey = " pub; next }
                        if ($0 ~ /^(#PAUSED# )?PresharedKey[[:space:]]*=/) { print pfx "PresharedKey = " psk; next }
                        print; next
                    }
                    { print }
                ' "$WG_CONF" > "$tmp_wg"
                chmod 600 "$tmp_wg"
                mv -f "$tmp_wg" "$WG_CONF"
                check_file_permissions
                sync_wg_config
            else
                rm -f "$tmp_c"
            fi
        fi
    fi

    # 3. NaiveProxy: new password for this client only + zero-downtime Caddy reload
    if [ "$has_n" -eq 1 ] && [ -f "$NAIVE_USERS" ]; then
        local new_npass
        new_npass=$(head -c 18 /dev/urandom | base64 | tr -dc 'a-zA-Z0-9' | head -c 20)
        sed -i -E "s|^((#PAUSED#)?${target}):.*|\1:${new_npass}|" "$NAIVE_USERS"
        rebuild_naive_caddyfile >/dev/null 2>&1 || true
        reload_or_restart_naive >/dev/null 2>&1 || true
    fi

    # 4. Xray VLESS XHTTP: new UUID + hot rmu/adu sync without restarting xray
    if [ -f "$XRAY_CONF" ] && declare -F _xray_hot_sync_client >/dev/null 2>&1; then
        local new_xuuid
        new_xuuid=$(python3 -c 'import uuid; print(str(uuid.uuid4()))')
        _set_client_meta_field "$target" "xray_uuid" "$new_xuuid" >/dev/null 2>&1 || true
        if [ "$state_b" = "PAUSED" ]; then
            rebuild_xray_config >/dev/null 2>&1 || true
        else
            _xray_hot_sync_client "add" "$target" "$new_xuuid" >/dev/null 2>&1 || true
        fi
    fi

    # 5. OpenFlux: rotate encryption key if client has an OpenFlux channel
    if [ "$has_o" -eq 1 ] && [ -f "$OPENFLUX_CLIENTS_DIR/$target/client.conf" ]; then
        local of_cdir="$OPENFLUX_CLIENTS_DIR/$target"
        rm -f "$of_cdir/share.link" 2>/dev/null || true
        head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n' | write_atomic "$of_cdir/encryption.key" 600
        chown "$OPENFLUX_USER:$OPENFLUX_USER" "$of_cdir/encryption.key" 2>/dev/null || true
        if systemctl is-active --quiet "angum-openflux@${target}.service" 2>/dev/null; then
            systemctl restart "angum-openflux@${target}.service" >/dev/null 2>&1 || true
        fi
        declare -F _of_refresh_client_link >/dev/null 2>&1 && _of_refresh_client_link "$target" >/dev/null 2>&1 || true
    fi

    _modify_client_traffic_db "clear_ips" "$target" >/dev/null 2>&1 || true
    rebuild_client_subscriptions >/dev/null 2>&1 || true
    _angum_emit_event "client_keys_reissued" "$target" "all_protocols"
    return 0
}

ensure_client_routing_rules() {
    local force="${1:-0}"
    mkdir -p "$CLIENT_ROUTING_DIR" && chmod 700 "$CLIENT_ROUTING_DIR"
    local bundled_dir="${ANGUM_ROOT}/client-routing"

    if [ "$force" != "1" ] && [ -f "$CLIENT_ROUTING_DIR/throne/rules.json" ] && [ -f "$CLIENT_ROUTING_DIR/incy/rules.json" ]; then
        return 0
    fi

    if [ "$force" = "1" ]; then
        python3 "${ANGUM_ROOT}/py/angum/routing_rules.py" --sync \
            --repo "${ANGUM_REPO:-Cloudsvin/angum}" \
            --dst "$CLIENT_ROUTING_DIR" \
            --bundled "$bundled_dir" >/dev/null 2>&1 || true
    fi

    # Seed from bundled templates if still missing (offline / tests)
    local rel
    for rel in "manifest.json" "throne/rules.json" "incy/rules.json"; do
        if [ ! -f "$CLIENT_ROUTING_DIR/$rel" ] && [ -f "$bundled_dir/$rel" ]; then
            mkdir -p "$(dirname "$CLIENT_ROUTING_DIR/$rel")"
            cp -f "$bundled_dir/$rel" "$CLIENT_ROUTING_DIR/$rel"
            chmod 600 "$CLIENT_ROUTING_DIR/$rel"
        fi
    done
    return 0
}

rebuild_client_subscriptions() {
    load_settings 2>/dev/null || true
    ensure_vpn_gen
    ensure_client_routing_rules "0"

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

    ensure_server_country "0" >/dev/null 2>&1 || true
    local _bot_uname=""
    if [ -f "${BOT_CONF:-}" ]; then
        _bot_uname=$(python3 -c 'import json,sys; print(str(json.load(open(sys.argv[1])).get("bot_username","") or ""))' "$BOT_CONF" 2>/dev/null || true)
    fi

    python3 "${ANGUM_ROOT}/py/angum/subs.py" \
        --workdir "$WORKDIR" \
        --wg-conf "$WG_CONF" \
        --clients-dir "$CLIENTS_DIR" \
        --naive-users "$NAIVE_USERS" \
        --of-dir "$OPENFLUX_CLIENTS_DIR" \
        --meta "$CLIENT_META" \
        --traffic "$WORKDIR/client_traffic.json" \
        --subs-dir "$SUBS_DIR" \
        --nginx-inc "$NGINX_SUBS_INC" \
        --nginx-map "${NGINX_SUBS_MAP:-}" \
        --domain "${NAIVE_DOMAIN}" \
        --port "${NAIVE_PORT:-443}" \
        --node-label "${NODE_LABEL:-}" \
        --client-routing-dir "$CLIENT_ROUTING_DIR" \
        --bundled-routing-dir "${ANGUM_ROOT}/client-routing" \
        --xray-conf "${XRAY_CONF:-}" \
        --xray-domain "${XRAY_DOMAIN:-}" \
        --xray-cdn-domain "${XRAY_CDN_DOMAIN:-}" \
        --xray-path "${XRAY_PATH:-}" \
        --xray-cdn-path "${XRAY_CDN_PATH:-}" \
        --xray-mode "${XRAY_MODE:-packet-up}" \
            --xray-fp "${XRAY_FP:-chrome}" \
        --xray-xmux "${XRAY_XMUX:-on}" \
        --server-country "${SERVER_COUNTRY:-}" \
        --bot-username "${_bot_uname:-}"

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
    if [ -f "$XRAY_CONF" ] && declare -F _xray_hot_sync_client >/dev/null 2>&1; then
        _xray_hot_sync_client "remove" "$target" >/dev/null 2>&1 || true
    fi
    rebuild_client_subscriptions >/dev/null 2>&1 || true
}

_maybe_refresh_traffic_stats() {
    local max_age="${1:-15}"
    [ "${ANGUM_TESTING:-0}" = "1" ] && return 0
    [ "$EUID" -eq 0 ] || return 0
    if [ -f /etc/systemd/system/angum-traffic.timer ]; then
        if [ ! -x "$WORKDIR/traffic_flush.sh" ] || ! grep -q "sharing_guard_v5" "$WORKDIR/traffic_flush.sh" 2>/dev/null; then
            setup_traffic_accounting "1" >/dev/null 2>&1 || true
        fi
    fi
    if [ -x "$WORKDIR/traffic_flush.sh" ]; then
        local now_ts mtime=0
        now_ts=$(date +%s)
        [ -f "$TRAFFIC_STATE" ] && mtime=$(stat -c %Y "$TRAFFIC_STATE" 2>/dev/null || echo 0)
        if [ ! -f "$TRAFFIC_STATE" ] || (( now_ts - mtime >= max_age )); then
            "$WORKDIR/traffic_flush.sh" >/dev/null 2>&1 || true
        fi
    fi
    return 0
}

get_monthly_traffic() {
    local force="${1:-0}"
    local dl=0 ul=0 total=0
    local cur_ym now_ts file_mtime=0
    cur_ym=$(date +"%Y-%m")
    now_ts=$(date +%s)

    if [ ! -x "$WORKDIR/traffic_flush.sh" ] || ! grep -q "sharing_guard_v5" "$WORKDIR/traffic_flush.sh" 2>/dev/null; then
        setup_traffic_accounting "1"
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
    local xray_direct_link="${6:-}"
    local xray_cdn_link="${7:-}"

    local has_awg=0 has_naive=0 has_xray_d=0 has_xray_c=0 has_of=0 has_sub=0
    [ -n "$conf_file" ] && [ -f "$conf_file" ] && has_awg=1
    [ -n "$naive_link" ] && has_naive=1
    [ -n "$xray_direct_link" ] && has_xray_d=1
    [ -n "$xray_cdn_link" ] && has_xray_c=1
    [ -n "$of_link" ] && has_of=1
    [ -n "$sub_link" ] && has_sub=1

    (( has_awg + has_naive + has_xray_d + has_xray_c + has_of + has_sub == 0 )) && return 0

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
    if [ "$has_xray_d" -eq 1 ]; then
        qr_actions+=("xray");     echo -e " ${YELLOW}${#qr_actions[@]}.${NC} QR ссылки Xray XHTTP Direct (vless://)"
    fi
    if [ "$has_xray_c" -eq 1 ]; then
        qr_actions+=("xray_cdn"); echo -e " ${YELLOW}${#qr_actions[@]}.${NC} QR ссылки Xray XHTTP CDN (vless://)"
    fi
    if [ "$has_of" -eq 1 ]; then
        qr_actions+=("openflux"); echo -e " ${YELLOW}${#qr_actions[@]}.${NC} QR ссылки OpenFlux (openflux://)"
    fi
    if (( has_awg + has_naive + has_xray_d + has_xray_c + has_of + has_sub >= 2 )); then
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
        xray)
            echo -e "\n${CYAN}--- QR-код Xray VLESS + XHTTP (Direct) ---${NC}"
            printf '%s' "$xray_direct_link" | qrencode -8 -l L -m 2 -t ansiutf8
            ;;
        xray_cdn)
            echo -e "\n${CYAN}--- QR-код Xray VLESS + XHTTP (CDN) ---${NC}"
            printf '%s' "$xray_cdn_link" | qrencode -8 -l L -m 2 -t ansiutf8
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
            if [ "$has_xray_d" -eq 1 ]; then
                echo -e "\n${CYAN}--- QR-код Xray VLESS + XHTTP (Direct) ---${NC}"
                printf '%s' "$xray_direct_link" | qrencode -8 -l L -m 2 -t ansiutf8
            fi
            if [ "$has_xray_c" -eq 1 ]; then
                echo -e "\n${CYAN}--- QR-код Xray VLESS + XHTTP (CDN) ---${NC}"
                printf '%s' "$xray_cdn_link" | qrencode -8 -l L -m 2 -t ansiutf8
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
    local FORCED_PASS="${2:-}"
    [ ! -f "$NAIVE_CADDYFILE" ] && return 1
    load_settings
    mkdir -p "$NAIVE_DIR" && chmod 700 "$NAIVE_DIR"
    touch "$NAIVE_USERS" && chmod 600 "$NAIVE_USERS"

    if grep -qE "^(#PAUSED#)?${CLIENT_NAME}:" "$NAIVE_USERS" 2>/dev/null; then
        if [ -n "$FORCED_PASS" ] && [[ "$FORCED_PASS" =~ ^[a-zA-Z0-9_-]{8,64}$ ]]; then
            sed -i -E "s|^((#PAUSED#)?${CLIENT_NAME}):.*|\1:${FORCED_PASS}|" "$NAIVE_USERS"
            rebuild_naive_caddyfile
            reload_or_restart_naive
        fi
        return 0
    fi

    local u_pass="$FORCED_PASS"
    if [ -z "$u_pass" ] || [[ ! "$u_pass" =~ ^[a-zA-Z0-9_-]{8,64}$ ]]; then
        u_pass=$(head -c 18 /dev/urandom | base64 | tr -dc 'a-zA-Z0-9' | head -c 20)
    fi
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

    local has_awg=0 has_naive=0 has_xray=0 has_of=0
    local CLIENT_CONF="$CLIENTS_DIR/${CLIENT_NAME}.conf"
    local AWG_LINK="" NAIVE_LINK="" NAIVE_PASS="" XRAY_UUID="" XRAY_DIRECT_LINK="" XRAY_CDN_LINK="" OF_LINK=""

    if [ -f "$WG_CONF" ] && [ -f "$CLIENT_CONF" ]; then
        has_awg=1
        if [ -f "$WORKDIR/vpn_gen.py" ]; then
            local _awg_lbl=""
        if [ -n "${SERVER_COUNTRY:-}" ] && [ -n "${NAIVE_DOMAIN:-}" ]; then
            _awg_lbl="${SERVER_COUNTRY} - ${NAIVE_DOMAIN}"
        elif [ -n "${SERVER_COUNTRY:-}" ]; then
            _awg_lbl="${SERVER_COUNTRY}"
        elif [ -n "${NAIVE_DOMAIN:-}" ]; then
            _awg_lbl="${NAIVE_DOMAIN}"
        fi
        if ! AWG_LINK=$(python3 "$WORKDIR/vpn_gen.py" "$CLIENT_CONF" "$_awg_lbl" 2>/dev/null) || [ -z "$AWG_LINK" ]; then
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
            NAIVE_LINK="naive+https://${CLIENT_NAME}:${NAIVE_PASS}@${NAIVE_DOMAIN}:${NAIVE_PORT:-443}?padding=true#Naive%20-%20${NAIVE_DOMAIN}"
        fi
    fi

    if [ -f "$XRAY_CONF" ] && [ -n "${XRAY_DOMAIN:-}" ] && [ -n "${XRAY_PATH:-}" ]; then
        XRAY_UUID=$(python3 - "$CLIENT_META" "$CLIENT_NAME" << 'PY_DUC_XR' 2>/dev/null || true
import json, sys
try:
    print(json.load(open(sys.argv[1], "r", encoding="utf-8")).get("clients", {}).get(sys.argv[2], {}).get("xray_uuid", ""))
except Exception:
    pass
PY_DUC_XR
)
        if [ -n "$XRAY_UUID" ] && declare -F _xray_build_client_uri >/dev/null 2>&1; then
            has_xray=1
            XRAY_DIRECT_LINK=$(_xray_build_client_uri "$CLIENT_NAME" "$XRAY_UUID" "$XRAY_DOMAIN" "${NAIVE_PORT:-443}" "$XRAY_PATH" "${XRAY_MODE:-packet-up}" "${XRAY_XMUX:-on}" "direct" "${NODE_LABEL:-}" "${XRAY_FP:-chrome}")
            if [ -n "${XRAY_CDN_DOMAIN:-}" ] && [ -n "${XRAY_CDN_PATH:-}" ]; then
                XRAY_CDN_LINK=$(_xray_build_client_uri "$CLIENT_NAME" "$XRAY_UUID" "$XRAY_CDN_DOMAIN" "443" "$XRAY_CDN_PATH" "packet-up" "${XRAY_XMUX:-on}" "cdn" "${NODE_LABEL:-}" "${XRAY_FP:-chrome}")
            fi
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

    if [ "$has_xray" -eq 1 ]; then
        local xr_svc_st="${RED}ОСТАНОВЛЕН${NC}"
        systemctl is-active --quiet angum-xray.service 2>/dev/null && xr_svc_st="${GREEN}РАБОТАЕТ${NC}"
        echo -e "\n ${GREEN}Протокол Xray (VLESS + XHTTP)${NC} — $xr_svc_st"
        if [ -n "$XRAY_DIRECT_LINK" ]; then
            echo -e " Direct (${CYAN}${XRAY_DOMAIN}${NC}, режим: ${XRAY_MODE:-packet-up}):"
            echo -e " ${CYAN}••••••${NC}"
            echo -e " ${YELLOW}${XRAY_DIRECT_LINK}${NC}"
            echo -e " ${CYAN}••••••${NC}"
        fi
        if [ -n "$XRAY_CDN_LINK" ]; then
            echo -e " CDN (${CYAN}${XRAY_CDN_DOMAIN}${NC}, режим: packet-up):"
            echo -e " ${CYAN}••••••${NC}"
            echo -e " ${YELLOW}${XRAY_CDN_LINK}${NC}"
            echo -e " ${CYAN}••••••${NC}"
        fi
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
    show_client_qr "${CLIENT_CONF}" "${AWG_LINK}" "${NAIVE_LINK}" "${OF_LINK}" "${SUB_LINK}" "${XRAY_DIRECT_LINK}" "${XRAY_CDN_LINK}"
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
    [ -f "$XRAY_CONF" ]       && p_list+=("Xray XHTTP")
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

    if [ -f "$XRAY_CONF" ] && declare -F _provision_xray_for_client >/dev/null 2>&1; then
        _provision_xray_for_client "$CLIENT_NAME" || true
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
        if [ -f "$XRAY_CONF" ] && declare -F _xray_list_clients >/dev/null 2>&1; then
            _xray_list_clients
        fi
        if [ -f "$OPENFLUX_CONF" ]; then
            _of_list_clients
        fi
    } | sort -u
}

get_client_proto_and_state() {
    local c_name="$1"
    local has_awg=0 has_naive=0 has_xray=0 has_of=0 paused=0

    if [ -f "$WG_CONF" ] && (grep -qE "^# Client: ${c_name}( \[PAUSED\])?$" "$WG_CONF" 2>/dev/null || [ -f "$CLIENTS_DIR/${c_name}.conf" ]); then
        has_awg=1
        grep -qFx "# Client: $c_name [PAUSED]" "$WG_CONF" 2>/dev/null && paused=1
    fi
    if [ -f "$NAIVE_CADDYFILE" ] && [ -f "$NAIVE_USERS" ] && grep -qE "^(#PAUSED#)?${c_name}:" "$NAIVE_USERS" 2>/dev/null; then
        has_naive=1
        grep -qE "^#PAUSED#${c_name}:" "$NAIVE_USERS" 2>/dev/null && paused=1
    fi
    if [ -f "$XRAY_CONF" ] && [ -f "$CLIENT_META" ]; then
        local _xr_st
        _xr_st=$(python3 - "$CLIENT_META" "$c_name" << 'PY_XR_ST' 2>/dev/null || echo "0|0"
import json, sys
try:
    rec = json.load(open(sys.argv[1], "r", encoding="utf-8")).get("clients", {}).get(sys.argv[2], {})
    has_u = 1 if rec.get("xray_uuid") else 0
    is_p = 1 if rec.get("xray_paused") else 0
    print(f"{has_u}|{is_p}")
except Exception:
    print("0|0")
PY_XR_ST
)
        if [[ "$_xr_st" == "1|"* ]]; then
            has_xray=1
            [[ "$_xr_st" == "1|1" ]] && paused=1
        fi
    fi
    if [ -f "$OPENFLUX_CONF" ] && [ -f "$OPENFLUX_CLIENTS_DIR/${c_name}/client.conf" ]; then
        has_of=1
        _of_read_client_conf "$c_name" && [ "$OF_C_PAUSED" = "1" ] && paused=1
    fi

    local p_arr=()
    [ "$has_awg" -eq 1 ]   && p_arr+=("AWG")
    [ "$has_naive" -eq 1 ] && p_arr+=("Naive")
    [ "$has_xray" -eq 1 ]  && p_arr+=("Xray")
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
    echo "${p_str}|${st_str}|${has_awg}|${has_naive}|${has_of}|${has_xray}"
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

        local i=1 c_name proto_b state_b has_a has_n has_o has_x st_label
        local states=()
        local protos=()
        local has_a_arr=()
        local has_n_arr=()
        local has_o_arr=()
        local m_lim m_exp m_tok m_rsn meta_badge
        for c_name in "${ALL_CLIENTS[@]}"; do
            IFS='|' read -r proto_b state_b has_a has_n has_o has_x <<< "$(get_client_proto_and_state "$c_name")"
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
                    echo " 5. Настройки OpenFlux клиента"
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
    local proto_b state_b has_a has_n has_o has_x
    IFS='|' read -r proto_b state_b has_a has_n has_o has_x <<< "$(get_client_proto_and_state "$target")"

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
        if [ -f "$XRAY_CONF" ] && declare -F _xray_hot_sync_client >/dev/null 2>&1; then
            _xray_hot_sync_client "remove" "$target" >/dev/null 2>&1 || true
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
        _set_client_meta_field "$target" "auto_resume_at" "0" >/dev/null 2>&1 || true
        _modify_client_traffic_db "clear_ips" "$target" >/dev/null 2>&1 || true
        if [ -f "$XRAY_CONF" ] && declare -F _provision_xray_for_client >/dev/null 2>&1; then
            _provision_xray_for_client "$target" >/dev/null 2>&1 || true
        fi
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
        read -r -p "  AWG 3.1, NaiveProxy, Xray и OpenFlux? (y/n): " confirm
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
    if [ -f "$XRAY_CONF" ] && declare -F rebuild_xray_config >/dev/null 2>&1; then
        rebuild_xray_config >/dev/null 2>&1 || true
        _xray_restart_and_verify >/dev/null 2>&1 || true
    fi
    rebuild_client_subscriptions >/dev/null 2>&1 || true

    if [ "$silent" != "silent" ]; then
        echo -e "${GREEN}Все клиенты (AWG 3.1, NaiveProxy, Xray и OpenFlux) удалены!${NC}"
        read -r -p " Нажмите Enter, чтобы продолжить..."
    fi
}

sync_existing_clients_across_protocols() {
    mapfile -t ALL_CLIENTS < <(get_all_unified_clients)
    [ ${#ALL_CLIENTS[@]} -eq 0 ] && return 0
    local c_name proto_b state_b has_a has_n has_o has_x
    for c_name in "${ALL_CLIENTS[@]}"; do
        IFS='|' read -r proto_b state_b has_a has_n has_o has_x <<< "$(get_client_proto_and_state "$c_name")"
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
    if [ -f "$XRAY_CONF" ] && declare -F rebuild_xray_config >/dev/null 2>&1; then
        rebuild_xray_config >/dev/null 2>&1 || true
        systemctl is-active --quiet angum-xray.service 2>/dev/null && _xray_restart_and_verify >/dev/null 2>&1 || true
    fi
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
    xr_ts = int(c_rec.get("xray_last_seen", 0) or 0)
    of_ts = int(c_rec.get("of_last_seen", 0) or 0)
    naive_act = int(c_rec.get("naive_active", 0) or 0)
    of_act = int(c_rec.get("of_active", 0) or 0)

    awg_online = (awg_ts > 0 and (now_ts - awg_ts) <= 180)
    naive_online = (naive_act > 0 or (naive_ts > 0 and (now_ts - naive_ts) <= 180))
    xr_online = (xr_ts > 0 and (now_ts - xr_ts) <= 180)
    of_online = (of_act > 0 or (of_ts > 0 and (now_ts - of_ts) <= 180))

    if awg_online or naive_online or xr_online or of_online:
        srcs = []
        if awg_online:
            srcs.append("AWG")
        if naive_online:
            srcs.append(f"Naive:{naive_act}" if naive_act > 0 else "Naive")
        if xr_online:
            srcs.append("Xray")
        if of_online:
            srcs.append("OpenFlux")
        best_ts = max(awg_ts, naive_ts, xr_ts, of_ts, now_ts if (naive_act > 0 or of_act > 0) else 0)
        dt_s = datetime.datetime.fromtimestamp(best_ts).strftime("%d.%m.%Y %H:%M:%S")
        return f"{GREEN}ОНЛАЙН сейчас{NC} ({dt_s}, {' + '.join(srcs)})"

    best_ts = max(awg_ts, naive_ts, xr_ts, of_ts)
    if best_ts <= 0:
        return f"{YELLOW}Еще не подключался{NC}"
    if best_ts == awg_ts:
        proto_src = "AWG"
    elif best_ts == naive_ts:
        proto_src = "Naive"
    elif best_ts == xr_ts:
        proto_src = "Xray"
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

    xr_dl = int(c_rec.get("xray_month_dl", 0) or 0)
    xr_ul = int(c_rec.get("xray_month_ul", 0) or 0)
    xr_tot = xr_dl + xr_ul

    of_dl = int(c_rec.get("of_month_dl", 0) or 0)
    of_ul = int(c_rec.get("of_month_ul", 0) or 0)
    of_tot = of_dl + of_ul

    tot_dl = awg_dl + naive_dl + xr_dl + of_dl
    tot_ul = awg_ul + naive_ul + xr_ul + of_ul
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
    print(f"    ├─ Xray:     ↓ {fmt_b(xr_dl)} | ↑ {fmt_b(xr_ul)} | ↓↑ {fmt_b(xr_tot)}")
    print(f"    └─ OpenFlux: ↓ {fmt_b(of_dl)} | ↑ {fmt_b(of_ul)} | ↓↑ {fmt_b(of_tot)}\n")
PY_EOF

    echo -e "${CYAN}=========================================================${NC}"
    read -r -p " Нажмите Enter для возврата в меню..."
}
