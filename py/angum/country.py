#!/usr/bin/env python3
"""Angum Server Country Detection via Cloudflare Trace (v4.10.2)."""

from __future__ import annotations

import argparse
import json
import re
import shutil
import subprocess
import sys
import urllib.request

ISO2_COUNTRIES: dict[str, str] = {
    "AD": "Andorra", "AE": "UAE", "AF": "Afghanistan", "AG": "Antigua and Barbuda",
    "AI": "Anguilla", "AL": "Albania", "AM": "Armenia", "AO": "Angola",
    "AR": "Argentina", "AS": "American Samoa", "AT": "Austria", "AU": "Australia",
    "AW": "Aruba", "AX": "Aland Islands", "AZ": "Azerbaijan", "BA": "Bosnia",
    "BB": "Barbados", "BD": "Bangladesh", "BE": "Belgium", "BF": "Burkina Faso",
    "BG": "Bulgaria", "BH": "Bahrain", "BI": "Burundi", "BJ": "Benin",
    "BM": "Bermuda", "BN": "Brunei", "BO": "Bolivia", "BR": "Brazil",
    "BS": "Bahamas", "BT": "Bhutan", "BW": "Botswana", "BY": "Belarus",
    "BZ": "Belize", "CA": "Canada", "CD": "DR Congo", "CF": "Central African Republic",
    "CG": "Congo", "CH": "Switzerland", "CI": "Cote d'Ivoire", "CL": "Chile",
    "CM": "Cameroon", "CN": "China", "CO": "Colombia", "CR": "Costa Rica",
    "CU": "Cuba", "CV": "Cabo Verde", "CW": "Curacao", "CY": "Cyprus",
    "CZ": "Czechia", "DE": "Germany", "DJ": "Djibouti", "DK": "Denmark",
    "DM": "Dominica", "DO": "Dominican Republic", "DZ": "Algeria", "EC": "Ecuador",
    "EE": "Estonia", "EG": "Egypt", "ER": "Eritrea", "ES": "Spain",
    "ET": "Ethiopia", "FI": "Finland", "FJ": "Fiji", "FO": "Faroe Islands",
    "FR": "France", "GA": "Gabon", "GB": "United Kingdom", "GD": "Grenada",
    "GE": "Georgia", "GF": "French Guiana", "GG": "Guernsey", "GH": "Ghana",
    "GI": "Gibraltar", "GL": "Greenland", "GM": "Gambia", "GN": "Guinea",
    "GP": "Guadeloupe", "GQ": "Equatorial Guinea", "GR": "Greece", "GT": "Guatemala",
    "GU": "Guam", "GW": "Guinea-Bissau", "GY": "Guyana", "HK": "Hong Kong",
    "HN": "Honduras", "HR": "Croatia", "HT": "Haiti", "HU": "Hungary",
    "ID": "Indonesia", "IE": "Ireland", "IL": "Israel", "IM": "Isle of Man",
    "IN": "India", "IQ": "Iraq", "IR": "Iran", "IS": "Iceland",
    "IT": "Italy", "JE": "Jersey", "JM": "Jamaica", "JO": "Jordan",
    "JP": "Japan", "KE": "Kenya", "KG": "Kyrgyzstan", "KH": "Cambodia",
    "KI": "Kiribati", "KM": "Comoros", "KN": "Saint Kitts and Nevis", "KP": "North Korea",
    "KR": "South Korea", "KW": "Kuwait", "KY": "Cayman Islands", "KZ": "Kazakhstan",
    "LA": "Laos", "LB": "Lebanon", "LC": "Saint Lucia", "LI": "Liechtenstein",
    "LK": "Sri Lanka", "LR": "Liberia", "LS": "Lesotho", "LT": "Lithuania",
    "LU": "Luxembourg", "LV": "Latvia", "LY": "Libya", "MA": "Morocco",
    "MC": "Monaco", "MD": "Moldova", "ME": "Montenegro", "MG": "Madagascar",
    "MK": "North Macedonia", "ML": "Mali", "MM": "Myanmar", "MN": "Mongolia",
    "MO": "Macao", "MQ": "Martinique", "MR": "Mauritania", "MT": "Malta",
    "MU": "Mauritius", "MV": "Maldives", "MW": "Malawi", "MX": "Mexico",
    "MY": "Malaysia", "MZ": "Mozambique", "NA": "Namibia", "NC": "New Caledonia",
    "NE": "Niger", "NG": "Nigeria", "NI": "Nicaragua", "NL": "Netherlands",
    "NO": "Norway", "NP": "Nepal", "NZ": "New Zealand", "OM": "Oman",
    "PA": "Panama", "PE": "Peru", "PF": "French Polynesia", "PG": "Papua New Guinea",
    "PH": "Philippines", "PK": "Pakistan", "PL": "Poland", "PR": "Puerto Rico",
    "PS": "Palestine", "PT": "Portugal", "PY": "Paraguay", "QA": "Qatar",
    "RE": "Reunion", "RO": "Romania", "RS": "Serbia", "RU": "Russia",
    "RW": "Rwanda", "SA": "Saudi Arabia", "SB": "Solomon Islands", "SC": "Seychelles",
    "SD": "Sudan", "SE": "Sweden", "SG": "Singapore", "SI": "Slovenia",
    "SK": "Slovakia", "SL": "Sierra Leone", "SM": "San Marino", "SN": "Senegal",
    "SO": "Somalia", "SR": "Suriname", "SS": "South Sudan", "SV": "El Salvador",
    "SY": "Syria", "SZ": "Eswatini", "TD": "Chad", "TG": "Togo",
    "TH": "Thailand", "TJ": "Tajikistan", "TL": "Timor-Leste", "TM": "Turkmenistan",
    "TN": "Tunisia", "TO": "Tonga", "TR": "Turkey", "TT": "Trinidad and Tobago",
    "TW": "Taiwan", "TZ": "Tanzania", "UA": "Ukraine", "UG": "Uganda",
    "US": "United States", "UY": "Uruguay", "UZ": "Uzbekistan", "VA": "Vatican",
    "VC": "Saint Vincent", "VE": "Venezuela", "VG": "British Virgin Islands",
    "VI": "US Virgin Islands", "VN": "Vietnam", "VU": "Vanuatu", "WS": "Samoa",
    "XK": "Kosovo", "YE": "Yemen", "ZA": "South Africa", "ZM": "Zambia",
    "ZW": "Zimbabwe",
}


def iso_to_country_name(code: str) -> str:
    cc = (code or "").strip().upper()
    if not re.match(r"^[A-Z]{2}$", cc) or cc in ("XX", "T1"):
        return ""
    return ISO2_COUNTRIES.get(cc, cc)


def parse_cloudflare_trace(raw_text: str) -> tuple[str, str]:
    """Return (iso2_code, country_name) parsed from Cloudflare /cdn-cgi/trace."""
    for ln in (raw_text or "").splitlines():
        s = ln.strip()
        if s.startswith("loc="):
            cc = s.split("=", 1)[1].strip().upper()
            name = iso_to_country_name(cc)
            if name:
                return cc, name
    return "", ""


def detect_server_country(
    wan_iface: str = "",
    trace_urls: list[str] | None = None,
    timeout: float = 5.0,
) -> tuple[str, str]:
    """Query Cloudflare trace directly over WAN interface to accurately detect server country."""
    urls = trace_urls or [
        "https://1.1.1.1/cdn-cgi/trace",
        "https://cloudflare.com/cdn-cgi/trace",
    ]
    has_curl = shutil.which("curl") is not None

    for url in urls:
        if has_curl:
            cmd_variants = []
            if wan_iface:
                cmd_variants.append([
                    "curl", "-fsS", "--ipv4", "--interface", wan_iface,
                    "--connect-timeout", str(max(2, int(timeout - 1))),
                    "--max-time", str(max(3, int(timeout))),
                    url,
                ])
            cmd_variants.append([
                "curl", "-fsS", "--ipv4",
                "--connect-timeout", str(max(2, int(timeout - 1))),
                "--max-time", str(max(3, int(timeout))),
                url,
            ])
            for cmd in cmd_variants:
                try:
                    p = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout + 1.0)
                    if p.returncode == 0 and p.stdout:
                        cc, name = parse_cloudflare_trace(p.stdout)
                        if name:
                            return cc, name
                except Exception:
                    continue
        else:
            try:
                req = urllib.request.Request(url, headers={"User-Agent": "Angum/4.10.0"})
                with urllib.request.urlopen(req, timeout=timeout) as resp:
                    raw = resp.read().decode("utf-8", errors="ignore")
                cc, name = parse_cloudflare_trace(raw)
                if name:
                    return cc, name
            except Exception:
                continue
    return "", ""


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description="Angum Cloudflare Country Detector")
    ap.add_argument("--iface", default="", help="WAN interface for direct Cloudflare trace")
    ap.add_argument("--code", default="", help="Map an ISO-2 country code directly to country name")
    ap.add_argument("--trace-url", action="append", default=[], help="Override Cloudflare trace URL (for testing)")
    ap.add_argument("--json", action="store_true", help="Output JSON")
    args = ap.parse_args(argv)

    if args.code:
        cc = args.code.strip().upper()
        name = iso_to_country_name(cc)
    else:
        cc, name = detect_server_country(
            wan_iface=args.iface,
            trace_urls=args.trace_url or None,
        )

    if args.json:
        print(json.dumps({"ok": bool(name), "code": cc, "country": name}, ensure_ascii=False))
    elif name:
        print(f"{cc}|{name}")
    return 0 if name else 1


if __name__ == "__main__":
    sys.exit(main())
