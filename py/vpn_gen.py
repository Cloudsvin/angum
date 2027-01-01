import json
import zlib
import base64
import struct
import sys
import os
import configparser

def load_settings_dict(settings_path):
    cfg = {}
    if settings_path and os.path.exists(settings_path):
        with open(settings_path, "r", encoding="utf-8", errors="ignore") as f:
            for line in f:
                s = line.strip()
                if not s or s.startswith("#") or "=" not in s:
                    continue
                k, v = s.split("=", 1)
                cfg[k.strip()] = v.strip().strip('"')
    return cfg

def render_client_conf(cfg, client_ip, client_priv, srv_pub, client_psk="", allowed_ips="0.0.0.0/0"):
    addr_str = f"{client_ip}/32" if (client_ip and "/" not in client_ip) else (client_ip or "")
    lines = [
        "[Interface]",
        f"Address = {addr_str}",
        f"PrivateKey = {client_priv}",
        "MTU = 1280",
        f"Jc = {cfg.get('JC', '4')}",
        f"Jmin = {cfg.get('JMIN', '10')}",
        f"Jmax = {cfg.get('JMAX', '50')}",
        f"S1 = {cfg.get('S1', '145')}",
        f"S2 = {cfg.get('S2', '123')}",
        f"H1 = {cfg.get('H1', '1')}",
        f"H2 = {cfg.get('H2', '2')}",
        f"H3 = {cfg.get('H3', '3')}",
        f"H4 = {cfg.get('H4', '4')}",
        f"S3 = {cfg.get('S3', '20')}",
        f"S4 = {cfg.get('S4', '12')}",
        f"HeaderProtectionKey = {cfg.get('HEADER_KEY', '')}",
        f"ContentPaddingAddition = {cfg.get('CONTENT_PADDING', '10-100')}",
        f"RekeyAfterTime = {cfg.get('REKEY_AFTER_TIME', '100-120')}",
        f"RekeyTimeout = {cfg.get('REKEY_TIMEOUT', '3-7')}",
        f"RejectAfterTime = {cfg.get('REJECT_AFTER_TIME', '150-180')}",
        f"KeepaliveTimeout = {cfg.get('KEEPALIVE_TIMEOUT', '5-15')}",
        f"MaxHandshakeAttempts = {cfg.get('MAX_HANDSHAKE_ATTEMPTS', '15-20')}",
        f"RandomTrailers = {cfg.get('RANDOM_TRAILERS', 'on')}",
        f"DisableCookies = {cfg.get('DISABLE_COOKIES', 'on')}",
        f"DNS = {cfg.get('CLIENT_DNS', '1.1.1.1, 1.0.0.1')}",
    ]
    for idx in range(1, 6):
        ival = cfg.get(f"I{idx}", "").strip()
        if ival:
            lines.append(f"I{idx} = {ival}")
    lines += [
        "",
        "[Peer]",
        f"PublicKey = {srv_pub}",
    ]
    if client_psk:
        lines.append(f"PresharedKey = {client_psk}")
    lines += [
        f"Endpoint = {cfg.get('SERVER_IP', '')}:{cfg.get('SERVER_PORT', '51820')}",
        f"AllowedIPs = {allowed_ips or '0.0.0.0/0'}",
        f"PersistentKeepalive = {cfg.get('PERSISTENT_KEEPALIVE', '20-30')}",
    ]
    return "\n".join(lines) + "\n"

def parse_and_generate_link(config_text, client_name="Client", label=""):
    config = configparser.ConfigParser(inline_comment_prefixes=('#', ';'), strict=False)
    config.optionxform = str
    config.read_string(config_text)

    iface = config['Interface'] if 'Interface' in config else {}
    peer = config['Peer'] if 'Peer' in config else {}

    endpoint = peer.get('Endpoint', '')
    if ":" in endpoint:
        host_part, port_part = endpoint.rsplit(":", 1)
        host = host_part.strip("[]")
        port = int(port_part)
    else:
        host = endpoint
        port = 46145

    dns_line = iface.get('DNS', '1.1.1.1')
    dns_servers = [d.strip() for d in dns_line.split(",")]
    dns1 = dns_servers[0] if len(dns_servers) > 0 else "1.1.1.1"
    dns2 = dns_servers[1] if len(dns_servers) > 1 else "1.0.0.1"

    client_ip_full = iface.get('Address', '10.90.0.2/32')
    addrs = [a.strip() for a in client_ip_full.split(',')]
    client_ip = "10.90.0.2"
    for a in addrs:
        ip_only = a.split('/')[0].strip()
        if "." in ip_only:
            client_ip = ip_only
            break

    subnet_address = ".".join(client_ip.split(".")[:2]) + ".0.0"

    allowed_ips_raw = peer.get('AllowedIPs', '0.0.0.0/0')
    allowed_ips = [a.strip() for a in allowed_ips_raw.split(',') if a.strip() and ":" not in a]
    if not allowed_ips:
        allowed_ips = ["0.0.0.0/0"]

    last_config_dict = {
        "ContentPaddingAddition": iface.get('ContentPaddingAddition', '10-100'),
        "DisableCookies": iface.get('DisableCookies', 'on'),
        "H1": iface.get('H1', '1'),
        "H2": iface.get('H2', '2'),
        "H3": iface.get('H3', '3'),
        "H4": iface.get('H4', '4'),
        "HeaderProtectionKey": iface.get('HeaderProtectionKey', ''),
        "Jc": iface.get('Jc', '4'),
        "Jmax": iface.get('Jmax', '50'),
        "Jmin": iface.get('Jmin', '10'),
        "KeepaliveTimeout": iface.get('KeepaliveTimeout', '5-15'),
        "MaxHandshakeAttempts": iface.get('MaxHandshakeAttempts', '15-20'),
        "RandomTrailers": iface.get('RandomTrailers', 'on'),
        "RejectAfterTime": iface.get('RejectAfterTime', '150-180'),
        "RekeyAfterTime": iface.get('RekeyAfterTime', '100-120'),
        "RekeyTimeout": iface.get('RekeyTimeout', '3-7'),
        "S1": iface.get('S1', '145'),
        "S2": iface.get('S2', '123'),
        "S3": iface.get('S3', '20'),
        "S4": iface.get('S4', '12'),
        "I1": iface.get('I1', ''),
        "I2": iface.get('I2', ''),
        "I3": iface.get('I3', ''),
        "I4": iface.get('I4', ''),
        "I5": iface.get('I5', ''),
        "allowed_ips": allowed_ips,
        "client_ip": client_ip,
        "client_priv_key": iface.get('PrivateKey', ''),
        "config": config_text.strip() + "\n",
        "hostName": host,
        "mtu": iface.get('MTU', '1280'),
        "persistent_keep_alive": peer.get('PersistentKeepalive', '20-30'),
        "port": port,
        "psk_key": peer.get('PresharedKey', ''),
        "server_pub_key": peer.get('PublicKey', '')
    }

    last_config_dict = {k: v for k, v in last_config_dict.items() if v != ""}
    eff_lbl = (label or "").strip()
    if not eff_lbl and client_name and str(client_name).strip() != "Client":
        eff_lbl = str(client_name).strip()
    if eff_lbl:
        desc = eff_lbl if eff_lbl.upper().startswith("AWG") else f"AWG - {eff_lbl}"
    else:
        desc = f"AWG - {host}" if host else "AWG - Client"

    amnezia_json = {
        "containers": [{
            "awg": {
                **{k: v for k, v in last_config_dict.items() if k not in ["allowed_ips", "client_ip", "client_priv_key", "config", "mtu", "persistent_keep_alive", "psk_key", "server_pub_key"]},
                "last_config": json.dumps(last_config_dict, separators=(',', ':')),
                "port": str(port),
                "protocol_version": "3.1",
                "subnet_address": subnet_address,
                "transport_proto": "udp"
            },
            "container": "amnezia-awg2"
        }],
        "defaultContainer": "amnezia-awg2",
        "description": desc,
        "dns1": dns1,
        "dns2": dns2,
        "hostName": host
    }

    json_bytes = json.dumps(amnezia_json, separators=(',', ':')).encode('utf-8')
    compressed_data = zlib.compress(json_bytes, level=9)
    size_header = struct.pack('>I', len(json_bytes))
    payload = size_header + compressed_data
    b64_encoded = base64.urlsafe_b64encode(payload).decode('utf-8').rstrip('=')
    return f"vpn://{b64_encoded}"

if __name__ == "__main__":
    if len(sys.argv) < 2:
        sys.exit(1)
    if sys.argv[1] == "--render":
        if len(sys.argv) < 6:
            sys.exit(1)
        cfg = load_settings_dict(sys.argv[2])
        c_ip, c_priv, s_pub = sys.argv[3], sys.argv[4], sys.argv[5]
        c_psk = sys.argv[6] if len(sys.argv) > 6 else ""
        c_allowed = sys.argv[7] if len(sys.argv) > 7 else "0.0.0.0/0"
        sys.stdout.write(render_client_conf(cfg, c_ip, c_priv, s_pub, c_psk, c_allowed))
        sys.exit(0)
    filepath = sys.argv[1]
    c_name = os.path.splitext(os.path.basename(filepath))[0]
    cli_lbl = sys.argv[2].strip() if len(sys.argv) > 2 else ""
    with open(filepath, 'r', encoding='utf-8') as f:
        raw_config = f.read()
    print(parse_and_generate_link(raw_config, client_name="Client", label=cli_lbl))
