#!/usr/bin/env python3
"""
Deterministic Procedural Domain Personalizer for Angum Cloud Gateway Decoy.
Generates a completely unique visual identity per domain using sha256(domain):
  - Brand name: first 5 letters of domain (replaces Angum / ANGUM / angum)
  - Domain & hostnames: replaces angum.cloud -> <domain>
  - Procedural HSL->RGB color theme across full 360° hue wheel (CSS + SVGs + JS + manifest)
  - Geometric shape profile (sharp-tech / bevel-chamfer / balanced-round / pill-fluid / frame-accent)
  - Ambient background pattern (grid / dot-matrix / diagonal-hatch / blueprint / radial-clean)
  - Procedural geometric SVG logo & favicon (6 distinct vector mark archetypes)
  - Cluster specs, 6-way section permutation on index.html, and hashed asset filenames
"""

import colorsys
import hashlib
import json
import os
import re
import sys

EDITIONS = ["Gold", "Enterprise", "Core", "Prime", "LTS", "Edge"]
NGINX_VERS = ["1.26.2", "1.26.3", "1.27.2", "1.27.4"]
DRIVES = ["Kioxia CM6", "Samsung PM9A3", "Micron 7450 PRO", "Solidigm D7-P5520", "WD Ultrastar SN840"]
REGION_SETS = [
    ("eu-west-1 (Frankfurt)", "eu-north-1 (Stockholm)", "eu-central-1 (Zurich)"),
    ("us-east-1 (Virginia)", "us-west-2 (Oregon)", "ca-central-1 (Toronto)"),
    ("eu-west-2 (London)", "eu-west-1 (Dublin)", "eu-west-3 (Amsterdam)"),
    ("eu-north-1 (Helsinki)", "eu-central-1 (Vienna)", "eu-west-1 (Frankfurt)"),
    ("ap-northeast-1 (Tokyo)", "ap-southeast-1 (Singapore)", "ap-east-1 (Seoul)"),
    ("us-central-1 (Chicago)", "us-east-2 (Boston)", "us-west-1 (Seattle)"),
]
CAPACITIES = [32.0, 48.0, 64.0, 96.0, 128.0]
LAYOUT_PERMS = [
    ("METRICS", "GALLERY", "CAPABILITIES"),
    ("GALLERY", "METRICS", "CAPABILITIES"),
    ("METRICS", "CAPABILITIES", "GALLERY"),
    ("CAPABILITIES", "METRICS", "GALLERY"),
    ("GALLERY", "CAPABILITIES", "METRICS"),
    ("CAPABILITIES", "GALLERY", "METRICS"),
]
SHAPE_PROFILES = ["sharp-tech", "bevel-chamfer", "balanced-round", "pill-fluid", "frame-accent"]
BG_PATTERNS = ["grid-36", "dot-matrix", "diag-hatch", "blueprint-48", "radial-clean"]
LOGO_ARCHETYPES = ["isometric-layers", "hex-shield", "orbital-rings", "prism-tri", "blade-stack", "diamond-grid"]


def h_int(domain: str, salt: str) -> int:
    return int(hashlib.sha256(f"{domain}::{salt}".encode("utf-8")).hexdigest()[:12], 16)


def h_short(domain: str, salt: str) -> str:
    return hashlib.sha256(f"{domain}::{salt}".encode("utf-8")).hexdigest()[:8]


def hsl_to_rgb_tuple(h_deg: float, s_pct: float, l_pct: float):
    r, g, b = colorsys.hls_to_rgb((h_deg % 360.0) / 360.0, l_pct / 100.0, s_pct / 100.0)
    return int(round(r * 255)), int(round(g * 255)), int(round(b * 255))


def hsl_to_hex(h_deg: float, s_pct: float, l_pct: float) -> str:
    r, g, b = hsl_to_rgb_tuple(h_deg, s_pct, l_pct)
    return f"#{r:02x}{g:02x}{b:02x}"


def rel_luminance(rgb):
    def chan(c):
        v = c / 255.0
        return v / 12.92 if v <= 0.03928 else ((v + 0.055) / 1.055) ** 2.4
    return 0.2126 * chan(rgb[0]) + 0.7152 * chan(rgb[1]) + 0.0722 * chan(rgb[2])


def generate_palette(domain: str) -> dict:
    h1 = h_int(domain, "hue1") % 360
    shift = 20 + (h_int(domain, "hue_shift") % 44)
    if h_int(domain, "hue_dir") % 2 == 1:
        shift = -shift
    h2 = (h1 + shift) % 360

    sat = 68 + (h_int(domain, "sat") % 24)
    bg_sat = 14 + (h_int(domain, "bg_sat") % 15)

    rgb1 = hsl_to_rgb_tuple(h1, sat, 53)
    rgb2 = hsl_to_rgb_tuple(h2, min(94, sat + 4), 45)
    rgb400 = hsl_to_rgb_tuple(h1, min(95, sat + 4), 63)

    btn_fg = "#090b0f" if rel_luminance(rgb1) > 0.34 else "#f8fafc"

    return {
        "name": f"hsl({h1}°/{h2}°)",
        "h1": h1,
        "h2": h2,
        "bg_950": hsl_to_hex(h1, bg_sat, 3.4),
        "bg_900": hsl_to_hex(h1, bg_sat, 5.4),
        "bg_800": hsl_to_hex(h1, bg_sat, 8.8),
        "bg_700": hsl_to_hex(h1, bg_sat, 13.5),
        "bg_600": hsl_to_hex(h1, bg_sat, 19.5),
        "a100": hsl_to_hex(h1, min(95, sat), 92),
        "a200": hsl_to_hex(h1, min(95, sat), 83),
        "a300": hsl_to_hex(h1, min(95, sat), 73),
        "a400": f"#{rgb400[0]:02x}{rgb400[1]:02x}{rgb400[2]:02x}",
        "a500": f"#{rgb1[0]:02x}{rgb1[1]:02x}{rgb1[2]:02x}",
        "a600": f"#{rgb2[0]:02x}{rgb2[1]:02x}{rgb2[2]:02x}",
        "rgb1": f"{rgb1[0]}, {rgb1[1]}, {rgb1[2]}",
        "rgb2": f"{rgb2[0]}, {rgb2[1]}, {rgb2[2]}",
        "svg_hi": hsl_to_hex(h1, min(95, sat), 90),
        "tx_fill": f"rgba({rgb400[0]}, {rgb400[1]}, {rgb400[2]}, 0.30)",
        "iops_fill": f"rgba({rgb2[0]}, {rgb2[1]}, {rgb2[2]}, 0.28)",
        "grid": f"rgba({rgb400[0]}, {rgb400[1]}, {rgb400[2]}, 0.08)",
        "btn_fg": btn_fg,
    }


def generate_logo_svg(archetype: str, pal: dict, shape: str) -> str:
    rx = 4 if shape in ("sharp-tech", "frame-accent") else (20 if shape == "pill-fluid" else 14)
    c1, c2, c3, bg = pal["a400"], pal["a500"], pal["a600"], pal["bg_950"]
    if archetype == "hex-shield":
        inner = (
            f'<polygon points="32,11 50,21 50,43 32,53 14,43 14,21" fill="{c2}" fill-opacity="0.18" stroke="{c1}" stroke-width="2.5" stroke-linejoin="round"/>'
            f'<polygon points="32,20 42,26 42,38 32,44 22,38 22,26" fill="{c3}" fill-opacity="0.35" stroke="{c2}" stroke-width="2"/>'
            f'<circle cx="32" cy="32" r="4" fill="{pal["svg_hi"]}"/>'
        )
    elif archetype == "orbital-rings":
        inner = (
            f'<ellipse cx="32" cy="32" rx="20" ry="9" transform="rotate(-28 32 32)" stroke="{c1}" stroke-width="2.2"/>'
            f'<ellipse cx="32" cy="32" rx="20" ry="9" transform="rotate(28 32 32)" stroke="{c3}" stroke-width="2.2"/>'
            f'<circle cx="32" cy="32" r="6" fill="{c2}" stroke="{pal["svg_hi"]}" stroke-width="1.8"/>'
        )
    elif archetype == "prism-tri":
        inner = (
            f'<polygon points="32,12 51,47 13,47" fill="{c2}" fill-opacity="0.20" stroke="{c1}" stroke-width="2.5" stroke-linejoin="round"/>'
            f'<polygon points="32,24 42,43 22,43" fill="{c3}" fill-opacity="0.45" stroke="{pal["svg_hi"]}" stroke-width="1.8" stroke-linejoin="round"/>'
        )
    elif archetype == "blade-stack":
        inner = (
            f'<rect x="13" y="15" width="38" height="9" rx="3" fill="{c2}" fill-opacity="0.25" stroke="{c1}" stroke-width="2"/>'
            f'<rect x="13" y="28" width="38" height="9" rx="3" fill="{c3}" fill-opacity="0.25" stroke="{c2}" stroke-width="2"/>'
            f'<rect x="13" y="41" width="28" height="9" rx="3" fill="{c1}" fill-opacity="0.20" stroke="{c3}" stroke-width="2"/>'
            f'<circle cx="46" cy="45.5" r="3.5" fill="{pal["svg_hi"]}"/>'
        )
    elif archetype == "diamond-grid":
        inner = (
            f'<g transform="rotate(45 32 32)">'
            f'<rect x="17" y="17" width="12" height="12" rx="2.5" fill="{c1}"/>'
            f'<rect x="35" y="17" width="12" height="12" rx="2.5" fill="{c2}" fill-opacity="0.45" stroke="{c1}" stroke-width="1.8"/>'
            f'<rect x="17" y="35" width="12" height="12" rx="2.5" fill="{c3}" fill-opacity="0.55" stroke="{c2}" stroke-width="1.8"/>'
            f'<rect x="35" y="35" width="12" height="12" rx="2.5" fill="{pal["svg_hi"]}"/>'
            f'</g>'
        )
    else:
        inner = (
            f'<path d="M32 14L14 23l18 9 18-9-18-9z" fill="{c2}" fill-opacity="0.28" stroke="{c1}" stroke-width="2.5" stroke-linejoin="round"/>'
            f'<path d="M14 32l18 9 18-9" stroke="{c1}" stroke-width="2.5" stroke-linecap="round" stroke-linejoin="round"/>'
            f'<path d="M14 41l18 9 18-9" stroke="{c3}" stroke-width="2.5" stroke-linecap="round" stroke-linejoin="round"/>'
        )
    return (
        f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64" fill="none">\n'
        f'  <defs><linearGradient id="lg" x1="0" y1="0" x2="64" y2="64" gradientUnits="userSpaceOnUse">'
        f'<stop offset="0%" stop-color="{c1}"/><stop offset="55%" stop-color="{c2}"/><stop offset="100%" stop-color="{c3}"/>'
        f'</linearGradient></defs>\n'
        f'  <rect width="64" height="64" rx="{rx}" fill="{bg}" stroke="url(#lg)" stroke-width="2.5"/>\n'
        f'  {inner}\n'
        f'</svg>\n'
    )


def build_shape_and_bg_css(domain: str, pal: dict, shape: str, bg_pat: str) -> str:
    x1 = 12 + (h_int(domain, "gx1") % 24)
    y1 = 10 + (h_int(domain, "gy1") % 22)
    x2 = 66 + (h_int(domain, "gx2") % 24)
    y2 = 62 + (h_int(domain, "gy2") % 26)
    hero_flip = (h_int(domain, "hero_flip") % 3 == 0)

    parts = [
        "\n/* Domain-Unique Procedural Geometry & Surface Layer */",
        f".btn-gold, .auth-tab.active {{ color: {pal['btn_fg']}; }}",
        f".ambient-glow {{ background: radial-gradient(circle at {x1}% {y1}%, rgba({pal['rgb1']}, 0.16) 0%, rgba({pal['rgb2']}, 0.08) 30%, transparent 65%), radial-gradient(circle at {x2}% {y2}%, rgba({pal['rgb1']}, 0.12) 0%, rgba({pal['rgb2']}, 0.06) 35%, transparent 70%); }}",
    ]

    if bg_pat == "dot-matrix":
        parts.append(f".ambient-grid {{ background-size: 24px 24px; background-image: radial-gradient(rgba({pal['rgb1']}, 0.13) 1px, transparent 1px); }}")
    elif bg_pat == "diag-hatch":
        parts.append(f".ambient-grid {{ background-size: 28px 28px; background-image: repeating-linear-gradient(45deg, rgba({pal['rgb1']}, 0.04) 0px, rgba({pal['rgb1']}, 0.04) 1px, transparent 1px, transparent 14px); }}")
    elif bg_pat == "blueprint-48":
        parts.append(f".ambient-grid {{ background-size: 48px 48px; background-image: linear-gradient(to right, rgba({pal['rgb1']}, 0.045) 1px, transparent 1px), linear-gradient(to bottom, rgba({pal['rgb1']}, 0.045) 1px, transparent 1px); }}")
    elif bg_pat == "radial-clean":
        parts.append(".ambient-grid { background-image: none; }")

    if shape == "sharp-tech":
        parts.append(
            ".glass-card, .auth-card, .panel-box, .modal-box { border-radius: 4px; }\n"
            ".btn, .input, .select, .textarea, .nav-pills, .nav-link, .cli-box, .icon-pill, .brand-logo { border-radius: 3px; }\n"
            ".pill-tag, .hero-badge, .port-badge { border-radius: 3px; }"
        )
    elif shape == "bevel-chamfer":
        parts.append(
            ".glass-card, .auth-card { border-radius: 2px; clip-path: polygon(0 12px, 12px 0, 100% 0, 100% calc(100% - 12px), calc(100% - 12px) 100%, 0 100%); }\n"
            ".btn { border-radius: 4px; }\n"
            ".pill-tag, .hero-badge { border-radius: 4px; }"
        )
    elif shape == "pill-fluid":
        parts.append(
            ".glass-card, .auth-card, .panel-box, .modal-box { border-radius: 26px; }\n"
            ".btn, .nav-pills, .nav-link, .auth-tabs, .auth-tab { border-radius: 999px; }\n"
            ".input, .select, .cli-box { border-radius: 16px; }\n"
            ".brand-logo, .icon-pill { border-radius: 18px; }"
        )
    elif shape == "frame-accent":
        parts.append(
            ".glass-card, .auth-card, .panel-box { border-radius: 8px; border-top: 2px solid var(--accent-500); }\n"
            ".btn, .input, .select, .cli-box { border-radius: 7px; }\n"
            ".stat-card { border-top: none; border-left: 3px solid var(--accent-500); }"
        )
    else:
        parts.append(
            ".glass-card { border-radius: 16px; }\n"
            ".auth-card { border-radius: 20px; }"
        )

    if hero_flip:
        parts.append("@media (min-width: 1025px) { .hero-grid { grid-template-columns: 5fr 7fr; } .hero-grid > :first-child { order: 2; } .hero-grid > :last-child { order: 1; } }")

    return "\n".join(parts) + "\n"


def brand_from_domain(domain: str) -> str:
    d = domain.lower().strip()
    d = re.sub(r"^https?://", "", d).split("/")[0].split(":")[0]
    if d.startswith("www."):
        d = d[4:]
    first_label = d.split(".")[0]
    letters = "".join(ch for ch in first_label if ch.isalpha())
    if len(letters) < 5:
        letters = "".join(ch for ch in d.replace(".", "") if ch.isalpha())
    if len(letters) < 3:
        letters = "".join(ch for ch in d.replace(".", "") if ch.isalnum())
    return (letters[:5] or "cloud").lower()


def personalize_dir(site_dir: str, domain: str) -> dict:
    clean_dom = domain.lower().strip()
    clean_dom = re.sub(r"^https?://", "", clean_dom).split("/")[0].split(":")[0]
    if not clean_dom:
        clean_dom = "angum.cloud"

    slug = brand_from_domain(clean_dom)
    brand_cap = slug.capitalize()
    brand_up = slug.upper()

    pal = generate_palette(clean_dom)
    shape = SHAPE_PROFILES[h_int(clean_dom, "shape") % len(SHAPE_PROFILES)]
    bg_pat = BG_PATTERNS[h_int(clean_dom, "bg_pat") % len(BG_PATTERNS)]
    logo_arch = LOGO_ARCHETYPES[h_int(clean_dom, "logo") % len(LOGO_ARCHETYPES)]

    edition = EDITIONS[h_int(clean_dom, "edition") % len(EDITIONS)]
    minor = 1 + (h_int(clean_dom, "minor") % 6)
    patch = h_int(clean_dom, "patch") % 9
    ver_short = f"v4.{minor}.{patch}"
    ver_full = f"{ver_short}-{edition}"
    ngx_ver = NGINX_VERS[h_int(clean_dom, "ngx") % len(NGINX_VERS)]
    drive = DRIVES[h_int(clean_dom, "drive") % len(DRIVES)]
    regs = REGION_SETS[h_int(clean_dom, "regs") % len(REGION_SETS)]
    cap_total = CAPACITIES[h_int(clean_dom, "cap") % len(CAPACITIES)]
    pct_used = 28.0 + (h_int(clean_dom, "pct") % 350) / 10.0
    cap_used = round(cap_total * pct_used / 100.0, 1)
    cap_free = round(cap_total - cap_used, 1)
    objects_cnt = 720000 + (h_int(clean_dom, "obj") % 1850000)
    base_iops = 62000 + (h_int(clean_dom, "iops") % 58000)
    base_bw = round(9.4 + (h_int(clean_dom, "bw") % 140) / 10.0, 1)
    pool_name = f"nvme-raidz2-{slug}"
    perm = LAYOUT_PERMS[h_int(clean_dom, "layout") % len(LAYOUT_PERMS)]

    # 1. Compute hashed asset filenames
    h_css = h_short(clean_dom, "css")
    h_jsd = h_short(clean_dom, "js-data")
    h_jsa = h_short(clean_dom, "js-app")
    h_svg = h_short(clean_dom, "svg")

    rename_map = {
        "assets/css/cloud.css": f"assets/css/cloud.{h_css}.css",
        "assets/js/cloud-data.js": f"assets/js/cloud-data.{h_jsd}.js",
        "assets/js/cloud-app.js": f"assets/js/cloud-app.{h_jsa}.js",
        "assets/svg/logo.svg": f"assets/svg/logo.{h_svg}.svg",
        "assets/svg/topology.svg": f"assets/svg/topology.{h_svg}.svg",
        "assets/svg/rack-42u.svg": f"assets/svg/rack-42u.{h_svg}.svg",
        "assets/svg/kms-vault.svg": f"assets/svg/kms-vault.{h_svg}.svg",
        "assets/svg/geo-raft.svg": f"assets/svg/geo-raft.{h_svg}.svg",
    }
    for old_rel, new_rel in rename_map.items():
        old_p = os.path.join(site_dir, old_rel)
        new_p = os.path.join(site_dir, new_rel)
        if os.path.exists(old_p) and old_p != new_p:
            os.replace(old_p, new_p)

    # 2. Generate procedural geometric logo.svg & favicon.svg
    unique_logo = generate_logo_svg(logo_arch, pal, shape)
    for logo_target in (os.path.join(site_dir, "favicon.svg"), os.path.join(site_dir, rename_map["assets/svg/logo.svg"])):
        if os.path.exists(logo_target):
            with open(logo_target, "w", encoding="utf-8", newline="\n") as f:
                f.write(unique_logo)

    # 3. Rewrite CSS palette variables & append unique shape/background CSS
    css_file = os.path.join(site_dir, rename_map["assets/css/cloud.css"])
    if os.path.exists(css_file):
        with open(css_file, "r", encoding="utf-8") as f:
            css = f.read()
        css_vars = {
            "--bg-950": pal["bg_950"], "--bg-900": pal["bg_900"], "--bg-800": pal["bg_800"],
            "--bg-700": pal["bg_700"], "--bg-600": pal["bg_600"],
            "--accent-100": pal["a100"], "--accent-200": pal["a200"], "--accent-300": pal["a300"],
            "--accent-400": pal["a400"], "--accent-500": pal["a500"], "--accent-600": pal["a600"],
            "--accent-rgb": pal["rgb1"], "--accent2-rgb": pal["rgb2"],
        }
        for k, v in css_vars.items():
            css = re.sub(rf"({re.escape(k)}\s*:\s*)[^;]+;", rf"\g<1>{v};", css)
        css += build_shape_and_bg_css(clean_dom, pal, shape, bg_pat)
        with open(css_file, "w", encoding="utf-8", newline="\n") as f:
            f.write(css)

    # 4. Rewrite SVG, JS data & manifest colors + global text replacements
    hex_map = [
        ("#090706", pal["bg_950"]),
        ("#1a1512", pal["bg_800"]),
        ("#27201c", pal["bg_700"]),
        ("#fef08a", pal["svg_hi"]),
        ("#fde68a", pal["a200"]),
        ("#fbbf24", pal["a400"]),
        ("#f59e0b", pal["a500"]),
        ("#ea580c", pal["a600"]),
        ("#f97316", pal["a500"]),
        ("rgba(251, 191, 36, 0.32)", pal["tx_fill"]),
        ("rgba(249, 115, 22, 0.30)", pal["iops_fill"]),
        ("rgba(251, 191, 36, 0.08)", pal["grid"]),
    ]

    text_exts = (".html", ".css", ".js", ".svg", ".xml", ".txt", ".webmanifest")
    spec_replacements = [
        ("angum.cloud", clean_dom),
        ("Cloud Angum", f"Cloud {brand_cap}"),
        ("CLOUD ANGUM", f"CLOUD {brand_up}"),
        ("Angum", brand_cap),
        ("ANGUM", brand_up),
        ("angum", slug),
        ("v4.2.0-Gold", ver_full),
        ("v4.2.0", ver_short),
        ("1.26.2", ngx_ver),
        ("nvme-raidz2-gold", pool_name),
        ("Kioxia CM6", drive),
        ("18.4 TB", f"{cap_used} TB"),
        ("48.0 TB", f"{cap_total} TB"),
        ("29.6 TB", f"{cap_free} TB"),
        ("38.3%", f"{pct_used:.1f}%"),
        ("width:38.3%;", f"width:{pct_used:.1f}%;"),
        ("1,294,810", f"{objects_cnt:,}"),
        ("84,210", f"{base_iops:,}"),
        ("14.8 Gbps", f"{base_bw} Gbps"),
        ("eu-west-1 (Frankfurt)", regs[0]),
        ("eu-north-1 (Stockholm)", regs[1]),
        ("eu-central-1 (Zurich)", regs[2]),
    ]

    svg_rx = "2" if shape in ("sharp-tech", "bevel-chamfer") else ("16" if shape == "pill-fluid" else "10")

    for root, _, files in os.walk(site_dir):
        for fn in files:
            if not fn.endswith(text_exts):
                continue
            fp = os.path.join(root, fn)
            with open(fp, "r", encoding="utf-8", errors="ignore") as f:
                txt = f.read()

            for old_rel, new_rel in rename_map.items():
                txt = txt.replace("/" + old_rel, "/" + new_rel)

            if fn.endswith((".svg", ".webmanifest")) or fn.startswith("cloud-data."):
                for old_c, new_c in hex_map:
                    txt = txt.replace(old_c, new_c)
                if fn.endswith(".svg") and not fn.startswith(("logo.", "favicon")):
                    txt = txt.replace('rx="10"', f'rx="{svg_rx}"').replace('rx="12"', f'rx="{svg_rx}"')

            for old_s, new_s in spec_replacements:
                txt = txt.replace(old_s, new_s)
            if fn.endswith(".js"):
                txt = re.sub(r"(\bbaseIops\s*(?::|\|\|)\s*)84200\b", rf"\g<1>{base_iops}", txt)
                txt = re.sub(r"(\bbaseBwGbps\s*(?::|\|\|)\s*)14\.8\b", rf"\g<1>{base_bw}", txt)

            if fn.endswith(".html"):
                crit_css = (
                    f'<meta name="color-scheme" content="dark">\n'
                    f'  <meta name="theme-color" content="{pal["bg_950"]}">\n'
                    f'  <style id="anti-fouc">'
                    f'html,body{{margin:0;background:{pal["bg_950"]};color:#f5f5f4}}'
                    f'a{{color:inherit;text-decoration:none}}'
                    f'svg.ic{{width:16px;height:16px;display:inline-block}}'
                    f'svg.ic-sm{{width:14px;height:14px}}'
                    f'svg.ic-lg{{width:20px;height:20px}}'
                    f'svg.ic-xl{{width:24px;height:24px}}'
                    f'</style>'
                )
                txt = re.sub(r'<meta name="color-scheme"[^>]*>\s*', "", txt)
                txt = re.sub(r'<meta name="theme-color"[^>]*>\s*', "", txt)
                txt = re.sub(r'<style id="anti-fouc">.*?</style>\s*', "", txt, flags=re.DOTALL)
                if '<link rel="stylesheet"' in txt:
                    txt = txt.replace('<link rel="stylesheet"', crit_css + '\n  <link rel="stylesheet"', 1)
                elif '</head>' in txt:
                    txt = txt.replace('</head>', '  ' + crit_css + '\n</head>', 1)

                def _add_svg_wh(m):
                    cls = m.group(1)
                    sz = "14" if "ic-sm" in cls else ("24" if "ic-xl" in cls else ("20" if "ic-lg" in cls else "16"))
                    return f'<svg class="{cls}" width="{sz}" height="{sz}"'

                txt = re.sub(r'<svg class="(ic[^"]*)"(?![^>]*\swidth=)', _add_svg_wh, txt)

            with open(fp, "w", encoding="utf-8", newline="\n") as f:
                f.write(txt)

    # 5. Permute sections on index.html and strip template markers
    idx_path = os.path.join(site_dir, "index.html")
    if os.path.exists(idx_path):
        with open(idx_path, "r", encoding="utf-8") as f:
            html_txt = f.read()
        blocks = {}
        for sec_name in ("METRICS", "GALLERY", "CAPABILITIES"):
            m = re.search(rf"<!-- SEC:{sec_name} -->(.*?)<!-- /SEC:{sec_name} -->", html_txt, re.DOTALL)
            if m:
                blocks[sec_name] = m.group(1).strip()
        if len(blocks) == 3:
            first_start = html_txt.index("<!-- SEC:METRICS -->")
            last_end = html_txt.index("<!-- /SEC:CAPABILITIES -->") + len("<!-- /SEC:CAPABILITIES -->")
            reordered = "\n\n        ".join(blocks[k] for k in perm)
            html_txt = html_txt[:first_start] + reordered + html_txt[last_end:]
            with open(idx_path, "w", encoding="utf-8", newline="\n") as f:
                f.write(html_txt)

    marker_p = os.path.join(site_dir, ".decoy-template.json")
    if os.path.exists(marker_p):
        os.remove(marker_p)

    return {
        "domain": clean_dom,
        "brand": f"Cloud {brand_cap}",
        "slug": slug,
        "palette": f"{pal['name']} ({pal['a500']})",
        "shape": f"{shape} / {bg_pat} / {logo_arch}",
        "version": ver_full,
        "layout": " -> ".join(perm),
        "css": rename_map["assets/css/cloud.css"],
    }


if __name__ == "__main__":
    if len(sys.argv) < 3:
        sys.stderr.write("Usage: decoy_personalize.py <site_dir> <domain>\n")
        sys.exit(1)
    info = personalize_dir(sys.argv[1], sys.argv[2])
    print(json.dumps(info, ensure_ascii=False))
