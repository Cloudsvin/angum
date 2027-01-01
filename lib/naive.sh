#!/bin/bash
# Angum — NaiveProxy (Caddy TCP/443), TLS & Nginx Decoy Site

ensure_decoy_personalizer() {
    local helper="$WORKDIR/decoy_personalize.py"
    local src_py="${ANGUM_ROOT}/py/decoy_personalize.py"
    mkdir -p "$WORKDIR" && chmod 700 "$WORKDIR"
    if [ ! -f "$src_py" ]; then
        echo -e " ${RED}Ошибка: не найден модуль ${src_py}!${NC}" >&2
        return 1
    fi
    if [ ! -f "$helper" ] || ! cmp -s "$src_py" "$helper" 2>/dev/null; then
        cp -f "$src_py" "$helper"
    fi
    chmod 700 "$helper"
}

personalize_decoy_for_domain() {
    local site_dir="$1"
    local domain="${2:-${NAIVE_DOMAIN:-}}"
    [ -d "$site_dir" ] || return 1
    [ -z "$domain" ] && domain="angum.cloud"
    ensure_decoy_personalizer || return 1

    local info_json
    if ! info_json=$(python3 "$WORKDIR/decoy_personalize.py" "$site_dir" "$domain" 2>/dev/null); then
        return 1
    fi

    local p_brand p_pal p_shp p_ver p_lay p_css
    IFS='|' read -r p_brand p_pal p_shp p_ver p_lay p_css <<< "$(python3 -c '
import sys, json
d = json.loads(sys.stdin.read())
print("|".join(str(d.get(k, "")) for k in ("brand", "palette", "shape", "version", "layout", "css")))
' <<< "$info_json" 2>/dev/null)"

    echo -e " ${GREEN}Заглушка уникализирована под ${YELLOW}${domain}${GREEN}:${NC}"
    echo -e "   Бренд:    ${CYAN}${p_brand}${NC} (${p_ver})"
    echo -e "   Цвета:    ${CYAN}${p_pal}${NC}"
    echo -e "   Формы:    ${CYAN}${p_shp}${NC}"
    echo -e "   Секции:   ${CYAN}${p_lay}${NC}"
    echo -e "   Сборка:   ${CYAN}/${p_css}${NC}"
    return 0
}

_append_xray_nginx_servers() {
    local mode_arg="${1:-}"
    [ -n "${XRAY_DOMAIN:-}" ] || return 0

    if [ "$mode_arg" != "preserve" ] || [ ! -f "$NGINX_DECOY_XRAY_DIR/index.html" ] || \
       { [ -n "${XRAY_CDN_DOMAIN:-}" ] && [ ! -f "$NGINX_DECOY_CDN_DIR/index.html" ]; }; then
        declare -F deploy_xray_decoys >/dev/null 2>&1 && deploy_xray_decoys
    fi

    if [ -n "${XRAY_DOMAIN:-}" ] && [ -d "$NGINX_DECOY_XRAY_DIR" ]; then
        cat << EOF >> "$NGINX_DECOY_CONF"

server {
    listen 127.0.0.1:8480;
    server_name ${XRAY_DOMAIN};

    root ${NGINX_DECOY_XRAY_DIR};
    index index.html index.htm;

    server_tokens off;
    etag on;

    location /assets/ {
        expires 30d;
        add_header Cache-Control "public, immutable";
        try_files \$uri =404;
    }

    location / {
        try_files \$uri \$uri/ =404;
    }
}
EOF
    fi

    if [ -n "${XRAY_CDN_DOMAIN:-}" ] && [ -d "$NGINX_DECOY_CDN_DIR" ]; then
        cat << EOF >> "$NGINX_DECOY_CONF"

server {
    listen 127.0.0.1:8480;
    server_name ${XRAY_CDN_DOMAIN};

    root ${NGINX_DECOY_CDN_DIR};
    index index.html index.htm;

    server_tokens off;
    etag on;

    location /assets/ {
        expires 30d;
        add_header Cache-Control "public, immutable";
        try_files \$uri =404;
    }

    location / {
        try_files \$uri \$uri/ =404;
    }
}
EOF
    fi
}

deploy_nginx_decoy() {
    local mode_arg="${1:-}"
    load_settings 2>/dev/null || true
    echo -e " Настройка веб-сервера Nginx и сайта-заглушки..."
    apt_safe install -y nginx >> "$LOG_FILE" 2>&1 || return 1

    rm -f /etc/nginx/sites-enabled/default 2>/dev/null || true
    touch "$NGINX_SUBS_INC" 2>/dev/null || true
    chown root:www-data "$NGINX_SUBS_INC" 2>/dev/null || true
    chmod 640 "$NGINX_SUBS_INC" 2>/dev/null || true

    if [ "${NAIVE_DECOY_MODE:-builtin}" = "proxy" ] && [ -n "${NAIVE_DECOY_SRC:-}" ]; then
        local target_url="${NAIVE_DECOY_SRC%/}"
        local target_host
        target_host=$(echo "$target_url" | sed -E 's|^https?://||; s|/.*$||')
        cat << EOF > "$NGINX_DECOY_CONF"
server {
    listen 127.0.0.1:8480 default_server;
    server_name _;
    server_tokens off;

    include $NGINX_SUBS_INC;

    location / {
        proxy_pass $target_url;
        proxy_ssl_server_name on;
        proxy_ssl_protocols TLSv1.2 TLSv1.3;
        proxy_set_header Host $target_host;
        proxy_set_header Accept-Encoding "";
        proxy_redirect off;
        proxy_hide_header X-Frame-Options;
        proxy_hide_header Content-Security-Policy;
    }
}
EOF
        _append_xray_nginx_servers "$mode_arg"
        ln -sf "$NGINX_DECOY_CONF" /etc/nginx/sites-enabled/angum-decoy.conf
        systemctl enable --now nginx >> "$LOG_FILE" 2>&1 || true
        systemctl reload nginx >> "$LOG_FILE" 2>&1 || systemctl restart nginx >> "$LOG_FILE" 2>&1
        return 0
    fi

    mkdir -p "$NGINX_DECOY_DIR"

    # Не перезаписываем существующий index.html в режиме custom_dir или при восстановлении бэкапа (preserve)
    if { [ "${NAIVE_DECOY_MODE:-builtin}" != "custom_dir" ] && [ "$mode_arg" != "preserve" ]; } || [ ! -f "$NGINX_DECOY_DIR/index.html" ]; then
        if [ -d "${ANGUM_ROOT}/decoy" ] && [ -f "${ANGUM_ROOT}/decoy/index.html" ]; then
            rm -rf "$NGINX_DECOY_DIR" && mkdir -p "$NGINX_DECOY_DIR"
            cp -a "${ANGUM_ROOT}/decoy"/. "$NGINX_DECOY_DIR/"
            if [ -f "$NGINX_DECOY_DIR/.decoy-template.json" ]; then
                personalize_decoy_for_domain "$NGINX_DECOY_DIR" "${NAIVE_DOMAIN:-}" || true
            fi
        else
        rm -f "$NGINX_DECOY_DIR/about.html" "$NGINX_DECOY_DIR/assets/style.css" 2>/dev/null || true
        mkdir -p "$NGINX_DECOY_DIR/assets"
        cat << 'EOF' > "$NGINX_DECOY_DIR/index.html"
<!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    <meta name="robots" content="noindex, nofollow">
    <meta name="color-scheme" content="light dark">
    <title>Loading...</title>
    <style>html,body{margin:0;background:#f8fafc}@media(prefers-color-scheme:dark){html,body{background:#0b0f19}}</style>
    <link rel="stylesheet" href="/assets/app.css">
</head>
<body>
    <main class="viewport" role="status" aria-live="polite" aria-label="Loading">
        <div class="spinner" aria-hidden="true"></div>
    </main>
</body>
</html>
EOF
        cat << 'EOF' > "$NGINX_DECOY_DIR/404.html"
<!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    <meta name="color-scheme" content="light dark">
    <title>404</title>
    <style>html,body{margin:0;background:#f8fafc}@media(prefers-color-scheme:dark){html,body{background:#0b0f19}}</style>
    <link rel="stylesheet" href="/assets/app.css">
</head>
<body>
    <main class="viewport">
        <div class="code">404</div>
    </main>
</body>
</html>
EOF
        cat << 'EOF' > "$NGINX_DECOY_DIR/assets/app.css"
:root {
    color-scheme: light dark;
    --bg: #f8fafc;
    --track: rgba(15, 23, 42, 0.12);
    --arc: #0f172a;
    --muted: #64748b;
}
@media (prefers-color-scheme: dark) {
    :root {
        --bg: #0b0f19;
        --track: rgba(248, 250, 252, 0.14);
        --arc: #e2e8f0;
        --muted: #94a3b8;
    }
}
*, *::before, *::after { box-sizing: border-box; }
html, body {
    margin: 0;
    padding: 0;
    width: 100%;
    height: 100%;
    background: var(--bg);
    font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
}
.viewport {
    min-height: 100vh;
    display: flex;
    align-items: center;
    justify-content: center;
}
.spinner {
    width: 44px;
    height: 44px;
    border-radius: 50%;
    border: 3px solid var(--track);
    border-top-color: var(--arc);
    animation: spin 0.85s linear infinite;
}
.code {
    font-size: 1.5rem;
    font-weight: 500;
    letter-spacing: 0.08em;
    color: var(--muted);
}
@keyframes spin {
    to { transform: rotate(360deg); }
}
EOF
        cat << 'EOF' > "$NGINX_DECOY_DIR/robots.txt"
User-agent: *
Disallow: /
EOF
        fi
    fi

    # Авто-фикс FOUC для уже развернутого шаблона Cloud Gateway (если еще без anti-fouc)
    if [ -f "$NGINX_DECOY_DIR/index.html" ] && ! grep -q 'id="anti-fouc"' "$NGINX_DECOY_DIR/index.html" 2>/dev/null; then
        python3 - "$NGINX_DECOY_DIR" << 'PY_DECOY_FOUC_FIX' 2>/dev/null || true
import sys, os, glob, re
site = sys.argv[1]
css_files = glob.glob(os.path.join(site, "assets/css/cloud*.css"))
if not css_files:
    sys.exit(0)
css_txt = open(css_files[0], encoding="utf-8", errors="ignore").read()
m = re.search(r"--bg-950\s*:\s*([^;]+);", css_txt)
if not m:
    sys.exit(0)
bg = m.group(1).strip()
crit = (
    f'<meta name="color-scheme" content="dark">\n'
    f'  <meta name="theme-color" content="{bg}">\n'
    f'  <style id="anti-fouc">'
    f'html,body{{margin:0;background:{bg};color:#f5f5f4}}'
    f'a{{color:inherit;text-decoration:none}}'
    f'svg.ic{{width:16px;height:16px;display:inline-block}}'
    f'svg.ic-sm{{width:14px;height:14px}}'
    f'svg.ic-lg{{width:20px;height:20px}}'
    f'svg.ic-xl{{width:24px;height:24px}}'
    f'</style>'
)
def _add_wh(mm):
    cls = mm.group(1)
    sz = "14" if "ic-sm" in cls else ("24" if "ic-xl" in cls else ("20" if "ic-lg" in cls else "16"))
    return f'<svg class="{cls}" width="{sz}" height="{sz}"'
for fp in glob.glob(os.path.join(site, "*.html")):
    txt = open(fp, encoding="utf-8", errors="ignore").read()
    txt = re.sub(r'<meta name="color-scheme"[^>]*>\s*', "", txt)
    txt = re.sub(r'<meta name="theme-color"[^>]*>\s*', "", txt)
    txt = re.sub(r'<style id="anti-fouc">.*?</style>\s*', "", txt, flags=re.DOTALL)
    if '<link rel="stylesheet"' in txt:
        txt = txt.replace('<link rel="stylesheet"', crit + '\n  <link rel="stylesheet"', 1)
    elif '</head>' in txt:
        txt = txt.replace('</head>', '  ' + crit + '\n</head>', 1)
    txt = re.sub(r'<svg class="(ic[^"]*)"(?![^>]*\swidth=)', _add_wh, txt)
    with open(fp, "w", encoding="utf-8", newline="\n") as f:
        f.write(txt)
PY_DECOY_FOUC_FIX
    fi

    chown -R www-data:www-data "$NGINX_DECOY_DIR" 2>/dev/null || true
    chmod -R 755 "$NGINX_DECOY_DIR"

    cat << EOF > "$NGINX_DECOY_CONF"
server {
    listen 127.0.0.1:8480 default_server;
    server_name _;

    root $NGINX_DECOY_DIR;
    index index.html index.htm;

    server_tokens off;
    etag on;

    include $NGINX_SUBS_INC;

    location /assets/ {
        expires 30d;
        add_header Cache-Control "public, immutable";
        try_files \$uri =404;
    }

    location / {
        try_files \$uri \$uri/ =404;
    }
}
EOF
    _append_xray_nginx_servers "$mode_arg"
    ln -sf "$NGINX_DECOY_CONF" /etc/nginx/sites-enabled/angum-decoy.conf
    systemctl enable --now nginx >> "$LOG_FILE" 2>&1 || true
    systemctl reload nginx >> "$LOG_FILE" 2>&1 || systemctl restart nginx >> "$LOG_FILE" 2>&1
    rebuild_client_subscriptions >/dev/null 2>&1 || true
}

configure_naive_decoy_menu() {
    load_settings 2>/dev/null || true
    while true; do
        clear
        local d_desc="Встроенный"
        [ "${NAIVE_DECOY_MODE:-builtin}" = "custom_dir" ] && d_desc="Свой сайт ${NAIVE_DECOY_SRC:-/var/www/angum-decoy}"
        [ "${NAIVE_DECOY_MODE:-builtin}" = "proxy" ] && d_desc="Проксирование ${NAIVE_DECOY_SRC}"

        echo -e "${CYAN}=========================================================${NC}"
        echo -e " Настройка сайта-заглушки для NaiveProxy"
        echo -e "${CYAN}=========================================================${NC}"
        echo -e " Текущий режим: ${GREEN}${d_desc}${NC}"
        echo -e " Папка статики: ${YELLOW}${NGINX_DECOY_DIR}${NC}"
        echo -e "${CYAN}=========================================================${NC}"
        echo " 1. Встроенная заглушка релиза"
        echo " 2. Загрузить свой сайт из папки или архива"
        echo " 3. Клонировать сайт из Git-репозитория"
        echo " 4. Проксировать внешний сайт по URL"
        echo " 0. Назад"
        echo -e "${CYAN}=========================================================${NC}"
        local dec_opt
        read -r -p " Выберите вариант (0-4): " dec_opt
        case "${dec_opt:-0}" in
            0) return ;;
            1)
                NAIVE_DECOY_MODE="builtin"
                NAIVE_DECOY_SRC=""
                save_settings
                rm -rf "$NGINX_DECOY_DIR"
                deploy_nginx_decoy
                echo -e "${GREEN}Встроенный сайт-заглушка активирован!${NC}"
                sleep 1
                ;;
            2)
                local src_path tmp_decoy
                read -r -p " Укажите путь к папке с сайтом или архиву (.zip/.tar.gz): " src_path
                src_path=$(echo "$src_path" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
                if [ ! -e "$src_path" ]; then
                    echo -e " ${RED}Ошибка: Путь '$src_path' не найден!${NC}"
                    sleep 2
                    continue
                fi

                tmp_decoy=$(mktemp -d "$SESSION_TMP/decoy-stage.XXXXXX") || continue
                if [ -d "$src_path" ]; then
                    if ! cp -a "$src_path"/. "$tmp_decoy/" 2>/dev/null; then
                        rm -rf "$tmp_decoy"
                        echo -e " ${RED}Ошибка копирования папки '$src_path'!${NC}"
                        sleep 2
                        continue
                    fi
                elif [[ "$src_path" == *.tar.gz || "$src_path" == *.tgz ]]; then
                    if ! _is_safe_tar_archive "$src_path" "strict"; then
                        rm -rf "$tmp_decoy"
                        echo -e " ${RED}Ошибка: Небезопасный (Path Traversal) или поврежденный TAR-архив!${NC}"
                        sleep 2
                        continue
                    fi
                    if ! tar -xzf "$src_path" -C "$tmp_decoy" --no-same-owner 2>/dev/null; then
                        rm -rf "$tmp_decoy"
                        echo -e " ${RED}Ошибка распаковки TAR-архива!${NC}"
                        sleep 2
                        continue
                    fi
                elif [[ "$src_path" == *.zip ]]; then
                    if ! python3 - "$src_path" "$tmp_decoy" << 'PY_ZIP' 2>/dev/null
import zipfile, sys, os, stat
dst = os.path.realpath(sys.argv[2])
max_files, max_bytes = 5000, 100 * 1024 * 1024
with zipfile.ZipFile(sys.argv[1], "r") as z:
    infos = z.infolist()
    if not infos or len(infos) > max_files:
        raise RuntimeError("Unsafe zip member count")
    tot = 0
    for m in infos:
        if stat.S_ISLNK((m.external_attr >> 16) & 0o170000):
            raise RuntimeError("Zip symlink forbidden")
        fn = m.filename.replace("\\", "/")
        if fn.startswith("/") or ".." in fn.split("/"):
            raise RuntimeError("Unsafe zip path")
        target = os.path.realpath(os.path.join(dst, fn))
        if target != dst and not target.startswith(dst + os.sep):
            raise RuntimeError("Unsafe zip path")
        tot += max(0, int(m.file_size or 0))
        if tot > max_bytes:
            raise RuntimeError("Zip bomb size limit exceeded")
    z.extractall(dst)
PY_ZIP
                    then
                        rm -rf "$tmp_decoy"
                        echo -e " ${RED}Ошибка: Небезопасный или поврежденный ZIP-архив!${NC}"
                        sleep 2
                        continue
                    fi
                else
                    cp -f "$src_path" "$tmp_decoy/index.html"
                fi

                rm -rf "$NGINX_DECOY_DIR" && mkdir -p "$NGINX_DECOY_DIR"
                cp -a "$tmp_decoy"/. "$NGINX_DECOY_DIR/"
                rm -rf "$tmp_decoy"

                # Если архив распаковался во вложенную папку, поднимаем index.html в корень
                if [ ! -f "$NGINX_DECOY_DIR/index.html" ]; then
                    local found_idx
                    found_idx=$(find "$NGINX_DECOY_DIR" -maxdepth 2 -name "index.html" | head -n 1)
                    if [ -n "$found_idx" ]; then
                        cp -a "$(dirname "$found_idx")"/. "$NGINX_DECOY_DIR/" 2>/dev/null || true
                    fi
                fi
                if [ -f "$NGINX_DECOY_DIR/.decoy-template.json" ]; then
                    if [[ "$src_path" == *.tar.gz || "$src_path" == *.tgz ]]; then
                        cp -f "$src_path" "$DECOY_TEMPLATE_BAK" 2>/dev/null && chmod 600 "$DECOY_TEMPLATE_BAK" || true
                    else
                        tar -czf "$DECOY_TEMPLATE_BAK" -C "$NGINX_DECOY_DIR" . 2>/dev/null && chmod 600 "$DECOY_TEMPLATE_BAK" || true
                    fi
                    personalize_decoy_for_domain "$NGINX_DECOY_DIR" "${NAIVE_DOMAIN:-}"
                fi
                NAIVE_DECOY_MODE="custom_dir"
                NAIVE_DECOY_SRC="$src_path"
                save_settings
                deploy_nginx_decoy
                echo -e " ${GREEN}Пользовательский сайт установлен в $NGINX_DECOY_DIR!${NC}"
                read -r -p " Нажмите Enter..."
                ;;
            3)
                local git_url
                read -r -p " Введите URL Git-репозитория с HTML-сайтом: " git_url
                git_url=$(echo "$git_url" | tr -d ' \t\r\n')
                [ -z "$git_url" ] && continue
                if [[ ! "$git_url" =~ ^https?://[a-zA-Z0-9._-]+(:[0-9]{1,5})?/[a-zA-Z0-9._/@-]+$ ]] || [[ "$git_url" == *".."* ]]; then
                    echo -e " ${RED}Некорректный Git URL (ожидается https://host/org/repo)!${NC}"
                    sleep 2
                    continue
                fi
                rm -rf "$NGINX_DECOY_DIR"
                if git clone --depth 1 -- "$git_url" "$NGINX_DECOY_DIR" >> "$LOG_FILE" 2>&1; then
                    rm -rf "$NGINX_DECOY_DIR/.git"
                    NAIVE_DECOY_MODE="custom_dir"
                    NAIVE_DECOY_SRC="$git_url"
                    save_settings
                    deploy_nginx_decoy
                    echo -e " ${GREEN}Сайт из репозитория развернут!${NC}"
                else
                    echo -e " ${RED}Не удалось клонировать репозиторий!${NC}"
                    echo -e " ${RED}Возвращаем стандартный сайт.${NC}"
                    NAIVE_DECOY_MODE="builtin"
                    save_settings
                    deploy_nginx_decoy
                fi
                sleep 2
                ;;
            4)
                local proxy_url
                read -r -p " Введите URL сайта для маскировки (например, https://example.com): " proxy_url
                proxy_url=$(echo "$proxy_url" | tr -d ' \t\r\n')
                if [[ "$proxy_url" =~ ^https?://[a-zA-Z0-9.-]+(:[0-9]{1,5})?(/[a-zA-Z0-9._/-]*)?$ ]]; then
                    NAIVE_DECOY_MODE="proxy"
                    NAIVE_DECOY_SRC="$proxy_url"
                    save_settings
                    deploy_nginx_decoy
                    echo -e " ${GREEN}Включено проксирование под сайт: $proxy_url${NC}"
                else
                    echo -e " ${RED}Некорректный URL (допустим формат https://domain[:port][/path])!${NC}"
                fi
                sleep 2
                ;;
        esac
    done
}

install_naive_server() {
    load_settings 2>/dev/null || true
    echo "=== Установка NaiveProxy: $(date) ===" >> "$LOG_FILE"

    local detected_ip
    detected_ip=$(curl -s --connect-timeout 3 --max-time 5 --ipv4 https://api.ipify.org 2>/dev/null || \
                  curl -s --connect-timeout 3 --max-time 5 --ipv4 https://ifconfig.me 2>/dev/null)

    local input_domain=""
    while true; do
        echo -e "\n${CYAN}=========================================================${NC}"
        echo -e " Установка NaiveProxy (TCP 443 + Заглушка Nginx)"
        echo -e "${CYAN}=========================================================${NC}"
        echo -e " Протокол:   ${GREEN}TCP порт 443 (HTTP/2 TLS), без UDP/QUIC${NC}"
        echo -e " Маскировка: ${GREEN}Веб-сервер Nginx (127.0.0.1:8480)${NC}"
        echo -e " IP сервера: ${YELLOW}${detected_ip:-Не определен}${NC}"
        echo -e "${CYAN}=========================================================${NC}"

        echo -e " Введите домен для NaiveProxy (или 0 для отмены)"
        read -r -p " Ваш домен: " input_domain
        input_domain=$(echo "$input_domain" | tr -d ' \t\r\n"'\''')

        if [[ "$input_domain" == "0" ]]; then
            echo -e " ${YELLOW}Установка NaiveProxy отменена.${NC}"
            return 0
        fi

        if [[ -z "$input_domain" || ! "$input_domain" =~ ^[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}$ ]]; then
            echo -e " ${RED}Ошибка: Некорректный формат домена '${input_domain}'!${NC}"
            local retry_fmt
            read -r -p " Попробовать ввести домен снова? (y/n, Enter - y): " retry_fmt
            if [[ -z "$retry_fmt" || "$retry_fmt" =~ ^[yY]$ ]]; then
                continue
            else
                return 1
            fi
        fi

        if { [ -n "${XRAY_DOMAIN:-}" ] && [ "${input_domain,,}" = "${XRAY_DOMAIN,,}" ]; } ||            { [ -n "${XRAY_CDN_DOMAIN:-}" ] && [ "${input_domain,,}" = "${XRAY_CDN_DOMAIN,,}" ]; }; then
            echo -e " ${RED}Ошибка: Домен NaiveProxy не может совпадать с субдоменом Xray (${XRAY_DOMAIN:-}${XRAY_CDN_DOMAIN:+ / $XRAY_CDN_DOMAIN})!${NC}"
            continue
        fi

        echo -e " Проверка DNS A-записи для ${YELLOW}${input_domain}${NC}..."
        local resolved_ip
        resolved_ip=$(getent ahostsv4 "$input_domain" 2>/dev/null | awk '{ print $1 }' | head -n 1)

        if [ -z "$resolved_ip" ]; then
            echo -e " ${RED}Ошибка DNS: Домен '${input_domain}' не имеет A-записи!${NC}"
        elif [ -n "$detected_ip" ] && [ "$resolved_ip" != "$detected_ip" ]; then
            echo -e " ${RED}Несовпадение DNS!${NC} Домен: ${RED}${resolved_ip}${NC} | IP VPS: ${GREEN}${detected_ip}${NC}"
        else
            echo -e " DNS-запись проверена ${GREEN}$input_domain -> $resolved_ip${NC}"
            break
        fi

        echo " 1. Ввести другой домен или перепроверить DNS"
        echo " 2. Всё равно продолжить установку с доменом ${input_domain}"
        echo " 0. Отменить установку"
        local dns_act
        read -r -p " Ваш выбор (0-2, Enter - 1): " dns_act
        case "${dns_act:-1}" in
            1) continue ;;
            2) break ;;
            *) return 1 ;;
        esac
    done

    NAIVE_DOMAIN="$input_domain"
    NAIVE_PORT="443"
    NAIVE_PROBE_HOST="probe-$(head -c 6 /dev/urandom | od -An -tx1 | tr -d ' \n').localhost"
    NAIVE_ENABLED="on"
    OPERA_COUNTRY="${OPERA_COUNTRY:-EU}"
    PSIPHON_COUNTRY="${PSIPHON_COUNTRY:-CZ}"
    SB_SITES_PRESETS="${SB_SITES_PRESETS:-google,youtube,ai,apple,spotify,telegram,geoblock}"
    save_settings

    if [ -d "/var/lib/angum-certs" ] && find /var/lib/angum-certs -name "*${NAIVE_DOMAIN}*" 2>/dev/null | grep -q .; then
        echo -e " ${GREEN}Найден сохраненный TLS-сертификат для ${NAIVE_DOMAIN}!${NC}"
    fi

    if [ "${NAIVE_DECOY_MODE:-builtin}" = "custom_dir" ] && [ -f "$DECOY_TEMPLATE_BAK" ]; then
        rm -rf "$NGINX_DECOY_DIR" && mkdir -p "$NGINX_DECOY_DIR"
        if tar -xzf "$DECOY_TEMPLATE_BAK" -C "$NGINX_DECOY_DIR" --no-same-owner 2>/dev/null; then
            personalize_decoy_for_domain "$NGINX_DECOY_DIR" "$NAIVE_DOMAIN"
        fi
    elif [ "${NAIVE_DECOY_MODE:-builtin}" = "builtin" ] && [ -d "${ANGUM_ROOT}/decoy" ] && [ -f "${ANGUM_ROOT}/decoy/index.html" ]; then
        rm -rf "$NGINX_DECOY_DIR" && mkdir -p "$NGINX_DECOY_DIR"
        cp -a "${ANGUM_ROOT}/decoy"/. "$NGINX_DECOY_DIR/"
        if [ -f "$NGINX_DECOY_DIR/.decoy-template.json" ]; then
            personalize_decoy_for_domain "$NGINX_DECOY_DIR" "$NAIVE_DOMAIN" || true
        fi
    fi
    deploy_nginx_decoy "preserve" || return 1
    ensure_caddy_naive_bin "0" || return 1

    mkdir -p "$NAIVE_DIR" && chmod 700 "$NAIVE_DIR"
    touch "$NAIVE_USERS" && chmod 600 "$NAIVE_USERS"
    setup_traffic_accounting
    rebuild_naive_caddyfile
    sync_existing_clients_across_protocols
    rebuild_naive_caddyfile

    cat << EOF > "$NAIVE_SVC"
[Unit]
Description=NaiveProxy Server (TCP-only Caddy with Nginx Camouflage)
After=network-online.target nginx.service angum-singbox.service
Wants=network-online.target nginx.service angum-singbox.service
StartLimitIntervalSec=0

[Service]
Type=simple
User=root
Environment=GOMEMLIMIT=$(_angum_go_memlimit naive)
ExecStart=$NAIVE_BIN run --config $NAIVE_CADDYFILE --adapter caddyfile
ExecStopPost=-/bin/bash -c '[ -x /opt/angum/traffic_flush.sh ] && /opt/angum/traffic_flush.sh >/dev/null 2>&1 || true'
TimeoutStopSec=10
Restart=always
RestartSec=3
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF

    if command -v ufw >/dev/null 2>&1; then
        echo " Открытие TCP-портов 80 и 443 в UFW..."
        ufw allow 80/tcp >> "$LOG_FILE" 2>&1 || true
        ufw allow 443/tcp >> "$LOG_FILE" 2>&1 || true
        if [ "443" != "${SERVER_PORT:-}" ]; then
            ufw --force delete allow 443/udp >/dev/null 2>&1 || true
        fi
    fi

    prompt_default_tunnels_on_install

    systemctl daemon-reload
    systemctl enable --now angum-naive.service >> "$LOG_FILE" 2>&1
    systemctl restart angum-naive.service 2>/dev/null || true

    sleep 2
    if systemctl is-active --quiet angum-naive.service; then
        NAIVE_ENABLED="on"
        save_settings
        echo -e " ${GREEN}Сервер NaiveProxy (TCP:443) и Nginx успешно запущены!${NC}"
        echo -e " Сайт-заглушка: ${YELLOW}https://${NAIVE_DOMAIN}${NC}"
        if [ ! -f "$XRAY_CONF" ] && declare -F install_xray_server >/dev/null 2>&1; then
            echo ""
            local xr_ans
            read -r -p " Установить Xray (VLESS + XHTTP) на отдельный субдомен поверх Caddy? (Y/n): " xr_ans
            if [[ -z "$xr_ans" || "$xr_ans" =~ ^[yY]$ ]]; then
                install_xray_server "chained"
            fi
        fi
    else
        echo -e " ${RED}Ошибка запуска angum-naive! Проверьте журнал.${NC}"
    fi
    read -r -p " Нажмите Enter..."
}

_naive_bin_has_ip_tracking() {
    [ -x "${NAIVE_BIN:-}" ] || return 1
    grep -qaE 'touchIP|recentIPs' "$NAIVE_BIN" 2>/dev/null
}

ensure_caddy_naive_bin() {
    local force="${1:-0}"
    if [ -x "$NAIVE_BIN" ] && [ "$force" != "1" ] && [ "$force" != "force" ]; then
        local mods
        mods=$("$NAIVE_BIN" list-modules 2>/dev/null || true)
        if echo "$mods" | grep -q "http.handlers.forward_proxy" && \
           echo "$mods" | grep -q "http.handlers.naive_stats" && \
           _naive_bin_has_ip_tracking; then
            return 0
        fi
    fi

    echo -e " Сборка бинарника angum-naive с плагином naive_stats..."
    apt_safe install -y golang-go git ca-certificates >> "$LOG_FILE" 2>&1 || {
        echo -e " ${RED}Ошибка установки пакетов golang-go / git!${NC}"
        return 1
    }

    local build_base free_disk_mb
    build_base=$(_get_disk_build_base)
    free_disk_mb=$(df -Pm "$build_base" 2>/dev/null | awk 'NR==2 {print $4}' || echo 0)
    if (( free_disk_mb < 2200 )); then
        echo -e " ${RED}Недостаточно места на диске в ${build_base}: свободно ${free_disk_mb} МБ (нужно от 2200 МБ для сборки Go/Caddy).${NC}"
        return 1
    fi

    local temp_swap=""
    temp_swap=$(_setup_build_swap_if_needed "$build_base" 1800 1536)

    local tmp_dir
    tmp_dir=$(mktemp -d "${build_base}/angum-naive-build.XXXXXX") || {
        _cleanup_build_env "" "$temp_swap"
        return 1
    }
    chmod 700 "$tmp_dir"
    mkdir -p "$tmp_dir/tmp" "$tmp_dir/go" "$tmp_dir/gocache" "$tmp_dir/cache"
    ANGUM_BUILD_DIR="$tmp_dir"

    mkdir -p "$tmp_dir/naive_stats"
    cat << 'GO_MOD_EOF' > "$tmp_dir/naive_stats/go.mod"
module angum.local/naive_stats

go 1.22

require github.com/caddyserver/caddy/v2 v2.8.4
GO_MOD_EOF

    cat << 'GO_EOF' > "$tmp_dir/naive_stats/naive_stats.go"
package naivestats

import (
	"bufio"
	"encoding/base64"
	"encoding/json"
	"io"
	"net"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"github.com/caddyserver/caddy/v2"
	"github.com/caddyserver/caddy/v2/caddyconfig/caddyfile"
	"github.com/caddyserver/caddy/v2/caddyconfig/httpcaddyfile"
	"github.com/caddyserver/caddy/v2/modules/caddyhttp"
)

var cachedNow atomic.Int64

func init() {
	cachedNow.Store(time.Now().Unix())
	caddy.RegisterModule(NaiveStats{})
	httpcaddyfile.RegisterHandlerDirective("naive_stats", parseCaddyfile)
}

type userStats struct {
	dl       atomic.Int64
	ul       atomic.Int64
	active   atomic.Int64
	lastSeen atomic.Int64
	ipMu     sync.Mutex
	ips      map[string]int64
}

func (us *userStats) touchIP(ip string, now int64) {
	if ip == "" {
		return
	}
	us.ipMu.Lock()
	if us.ips == nil {
		us.ips = make(map[string]int64)
	}
	if _, exists := us.ips[ip]; !exists && len(us.ips) >= 64 {
		for k, ts := range us.ips {
			if now-ts > 150 {
				delete(us.ips, k)
			}
		}
		if len(us.ips) >= 64 {
			us.ipMu.Unlock()
			return
		}
	}
	us.ips[ip] = now
	us.ipMu.Unlock()
}

func (us *userStats) recentIPs(now int64, windowSec int64) []string {
	us.ipMu.Lock()
	defer us.ipMu.Unlock()
	if len(us.ips) == 0 {
		return nil
	}
	var out []string
	for ip, ts := range us.ips {
		if now-ts <= windowSec {
			out = append(out, ip)
		} else {
			delete(us.ips, ip)
		}
	}
	return out
}

func extractRemoteIP(r *http.Request) string {
	host, _, err := net.SplitHostPort(strings.TrimSpace(r.RemoteAddr))
	if err != nil {
		host = strings.TrimSpace(r.RemoteAddr)
	}
	return strings.Trim(host, "[]")
}

type statsStore struct {
	mu          sync.RWMutex
	writeMu     sync.Mutex
	users       map[string]*userStats
	pid         int
	startTS     int64
	hasActivity atomic.Bool
}

var globalStore = &statsStore{
	users:   make(map[string]*userStats),
	pid:     os.Getpid(),
	startTS: time.Now().Unix(),
}

func (s *statsStore) getOrCreate(user string) *userStats {
	s.mu.RLock()
	us, ok := s.users[user]
	s.mu.RUnlock()
	if ok {
		return us
	}
	s.mu.Lock()
	defer s.mu.Unlock()
	if us, ok = s.users[user]; ok {
		return us
	}
	us = &userStats{}
	s.users[user] = us
	return us
}

type userSnapshot struct {
	DL       int64    `json:"dl"`
	UL       int64    `json:"ul"`
	Active   int64    `json:"active"`
	LastSeen int64    `json:"last_seen"`
	IPs      []string `json:"ips,omitempty"`
}

type fileSnapshot struct {
	PID       int                     `json:"pid"`
	StartTS   int64                   `json:"start_ts"`
	UpdatedAt int64                   `json:"updated_at"`
	Users     map[string]userSnapshot `json:"users"`
}

func (s *statsStore) dump(path string) {
	if path == "" {
		return
	}
	snap := fileSnapshot{
		PID:       s.pid,
		StartTS:   s.startTS,
		UpdatedAt: time.Now().Unix(),
		Users:     make(map[string]userSnapshot),
	}

	s.mu.RLock()
	for u, us := range s.users {
		act := us.active.Load()
		if act < 0 {
			act = 0
		}
		snap.Users[u] = userSnapshot{
			DL:       us.dl.Load(),
			UL:       us.ul.Load(),
			Active:   act,
			LastSeen: us.lastSeen.Load(),
			IPs:      us.recentIPs(snap.UpdatedAt, 150),
		}
	}
	s.mu.RUnlock()

	data, err := json.Marshal(snap)
	if err != nil {
		return
	}

	s.writeMu.Lock()
	defer s.writeMu.Unlock()

	dir := filepath.Dir(path)
	tmp, err := os.CreateTemp(dir, ".naive-stats-*.tmp")
	if err != nil {
		return
	}
	tmpName := tmp.Name()
	if _, err := tmp.Write(data); err != nil {
		tmp.Close()
		os.Remove(tmpName)
		return
	}
	if err := tmp.Close(); err != nil {
		os.Remove(tmpName)
		return
	}
	_ = os.Chmod(tmpName, 0600)
	if err := os.Rename(tmpName, path); err != nil {
		os.Remove(tmpName)
	}
}

type NaiveStats struct {
	StatsFile string `json:"stats_file,omitempty"`
	stopCh    chan struct{}
	stopOnce  sync.Once
}

func (NaiveStats) CaddyModule() caddy.ModuleInfo {
	return caddy.ModuleInfo{
		ID:  "http.handlers.naive_stats",
		New: func() caddy.Module { return new(NaiveStats) },
	}
}

func (ns *NaiveStats) Provision(ctx caddy.Context) error {
	if ns.StatsFile == "" {
		ns.StatsFile = "/run/angum-naive-stats.json"
	}
	ns.stopCh = make(chan struct{})
	stopCh := ns.stopCh
	target := ns.StatsFile

	cachedNow.Store(time.Now().Unix())
	go func() {
		secTick := time.NewTicker(1 * time.Second)
		dumpTick := time.NewTicker(3 * time.Second)
		defer secTick.Stop()
		defer dumpTick.Stop()
		for {
			select {
			case t := <-secTick.C:
				cachedNow.Store(t.Unix())
			case <-dumpTick.C:
				cachedNow.Store(time.Now().Unix())
				globalStore.dump(target)
			case <-stopCh:
				return
			}
		}
	}()
	return nil
}

func (ns *NaiveStats) Cleanup() error {
	ns.stopOnce.Do(func() {
		if ns.stopCh != nil {
			close(ns.stopCh)
		}
		// Не перезаписываем рабочий файл при кратковременных запусках caddy validate
		if globalStore.hasActivity.Load() {
			globalStore.dump(ns.StatsFile)
		}
	})
	return nil
}

func extractProxyUser(r *http.Request) string {
	auth := r.Header.Get("Proxy-Authorization")
	if len(auth) <= 6 || !strings.EqualFold(auth[:6], "Basic ") {
		return ""
	}
	raw, err := base64.StdEncoding.DecodeString(strings.TrimSpace(auth[6:]))
	if err != nil {
		return ""
	}
	s := string(raw)
	idx := strings.IndexByte(s, ':')
	if idx <= 0 {
		return ""
	}
	return s[:idx]
}

func (ns *NaiveStats) ServeHTTP(w http.ResponseWriter, r *http.Request, next caddyhttp.Handler) error {
	if r.Method != http.MethodConnect {
		return next.ServeHTTP(w, r)
	}
	user := extractProxyUser(r)
	if user == "" || user == "__angum_probe__" || user == "__angum_guard__" {
		return next.ServeHTTP(w, r)
	}

	sw := &statsResponseWriter{
		ResponseWriter: w,
		user:           user,
		remoteIP:       extractRemoteIP(r),
	}
	if r.Body != nil {
		r.Body = &statsReadCloser{
			ReadCloser: r.Body,
			sw:         sw,
		}
	}
	defer sw.finish()

	return next.ServeHTTP(sw, r)
}

type statsResponseWriter struct {
	http.ResponseWriter
	user         string
	remoteIP     string
	us           atomic.Pointer[userStats]
	lastTouch    atomic.Int64
	activateOnce sync.Once
	wroteHeader  bool
	hijacked     atomic.Bool
}

func (sw *statsResponseWriter) activate() {
	sw.activateOnce.Do(func() {
		us := globalStore.getOrCreate(sw.user)
		now := cachedNow.Load()
		if now == 0 {
			now = time.Now().Unix()
		}
		us.active.Add(1)
		us.lastSeen.Store(now)
		us.touchIP(sw.remoteIP, now)
		sw.lastTouch.Store(now)
		globalStore.hasActivity.Store(true)
		sw.us.Store(us)
	})
}

func (sw *statsResponseWriter) finish() {
	if sw.hijacked.Load() {
		return
	}
	if us := sw.us.Load(); us != nil {
		us.active.Add(-1)
		us.lastSeen.Store(cachedNow.Load())
	}
}

func (sw *statsResponseWriter) WriteHeader(code int) {
	if !sw.wroteHeader {
		sw.wroteHeader = true
		if code == http.StatusOK {
			sw.activate()
		}
	}
	sw.ResponseWriter.WriteHeader(code)
}

func (sw *statsResponseWriter) maybeTouch(us *userStats) {
	now := cachedNow.Load()
	prev := sw.lastTouch.Load()
	if now-prev >= 2 && sw.lastTouch.CompareAndSwap(prev, now) {
		us.lastSeen.Store(now)
		us.touchIP(sw.remoteIP, now)
	}
}

func (sw *statsResponseWriter) Write(p []byte) (int, error) {
	if !sw.wroteHeader {
		sw.wroteHeader = true
		sw.activate()
	}
	n, err := sw.ResponseWriter.Write(p)
	if n > 0 {
		if us := sw.us.Load(); us != nil {
			us.dl.Add(int64(n))
			sw.maybeTouch(us)
		}
	}
	return n, err
}

func (sw *statsResponseWriter) Flush() {
	_ = http.NewResponseController(sw.ResponseWriter).Flush()
}

func (sw *statsResponseWriter) FlushError() error {
	return http.NewResponseController(sw.ResponseWriter).Flush()
}

func (sw *statsResponseWriter) Unwrap() http.ResponseWriter {
	return sw.ResponseWriter
}

func (sw *statsResponseWriter) Hijack() (net.Conn, *bufio.ReadWriter, error) {
	conn, rw, err := http.NewResponseController(sw.ResponseWriter).Hijack()
	if err != nil {
		return nil, nil, err
	}
	sw.activate()
	sw.hijacked.Store(true)
	return &statsConn{Conn: conn, us: sw.us.Load(), remoteIP: sw.remoteIP}, rw, nil
}

type statsReadCloser struct {
	io.ReadCloser
	sw *statsResponseWriter
}

func (sr *statsReadCloser) Read(p []byte) (int, error) {
	n, err := sr.ReadCloser.Read(p)
	if n > 0 {
		if us := sr.sw.us.Load(); us != nil {
			us.ul.Add(int64(n))
			sr.sw.maybeTouch(us)
		}
	}
	return n, err
}

type statsConn struct {
	net.Conn
	us        *userStats
	remoteIP  string
	lastTouch atomic.Int64
	closeOnce sync.Once
}

func (sc *statsConn) maybeTouch() {
	now := cachedNow.Load()
	prev := sc.lastTouch.Load()
	if now-prev >= 2 && sc.lastTouch.CompareAndSwap(prev, now) {
		sc.us.lastSeen.Store(now)
		sc.us.touchIP(sc.remoteIP, now)
	}
}

func (sc *statsConn) Read(p []byte) (int, error) {
	n, err := sc.Conn.Read(p)
	if n > 0 && sc.us != nil {
		sc.us.ul.Add(int64(n))
		sc.maybeTouch()
	}
	return n, err
}

func (sc *statsConn) Write(p []byte) (int, error) {
	n, err := sc.Conn.Write(p)
	if n > 0 && sc.us != nil {
		sc.us.dl.Add(int64(n))
		sc.maybeTouch()
	}
	return n, err
}

func (sc *statsConn) Close() error {
	sc.closeOnce.Do(func() {
		if sc.us != nil {
			sc.us.active.Add(-1)
			sc.us.lastSeen.Store(cachedNow.Load())
		}
	})
	return sc.Conn.Close()
}

func (ns *NaiveStats) UnmarshalCaddyfile(d *caddyfile.Dispenser) error {
	for d.Next() {
		if d.NextArg() {
			ns.StatsFile = d.Val()
		}
		if d.NextArg() {
			return d.ArgErr()
		}
	}
	return nil
}

func parseCaddyfile(h httpcaddyfile.Helper) (caddyhttp.MiddlewareHandler, error) {
	var m NaiveStats
	err := m.UnmarshalCaddyfile(h.Dispenser)
	return &m, err
}

var (
	_ caddy.Provisioner           = (*NaiveStats)(nil)
	_ caddy.CleanerUpper          = (*NaiveStats)(nil)
	_ caddyhttp.MiddlewareHandler = (*NaiveStats)(nil)
	_ caddyfile.Unmarshaler       = (*NaiveStats)(nil)
)
GO_EOF

    local go_proxy_val="${GOPROXY:-https://proxy.golang.org|https://goproxy.io|direct}"
    local go_env=(
        "TMPDIR=$tmp_dir/tmp"
        "GOTMPDIR=$tmp_dir/tmp"
        "GOPATH=$tmp_dir/go"
        "GOMODCACHE=$tmp_dir/go/pkg/mod"
        "GOCACHE=$tmp_dir/gocache"
        "XDG_CACHE_HOME=$tmp_dir/cache"
        "GOPROXY=$go_proxy_val"
        "GOTOOLCHAIN=auto"
        "GOGC=50"
    )
    local _sb_proxy_ok=0
    if ss -tln 2>/dev/null | grep -qE '127\.0\.0\.1:10881([[:space:]]|$)'; then
        _sb_proxy_ok=1
    fi

    echo -e "${CYAN} [1/2]${NC} Установка xcaddy (${build_base})..."
    if ! ( cd "$tmp_dir" && env "${go_env[@]}" go install github.com/caddyserver/xcaddy/cmd/xcaddy@latest >> "$LOG_FILE" 2>&1 ); then
        if [ "$_sb_proxy_ok" -eq 1 ] && ( cd "$tmp_dir" && env "${go_env[@]}" ALL_PROXY="socks5h://127.0.0.1:10881" HTTPS_PROXY="socks5h://127.0.0.1:10881" go install github.com/caddyserver/xcaddy/cmd/xcaddy@latest >> "$LOG_FILE" 2>&1 ); then
            go_env+=("ALL_PROXY=socks5h://127.0.0.1:10881" "HTTPS_PROXY=socks5h://127.0.0.1:10881")
        else
            _cleanup_build_env "$tmp_dir" "$temp_swap"
            echo -e "${RED} Ошибка установки xcaddy! Лог: $LOG_FILE${NC}"
            return 1
        fi
    fi

    echo -e "${CYAN} [2/2]${NC} Компиляция Caddy + forwardproxy + naive_stats..."
    echo -e "       (обычно занимает 1–3 мин)..."
    local _xc_ok=0
    if ( cd "$tmp_dir" && env "${go_env[@]}" "$tmp_dir/go/bin/xcaddy" build \
        --with github.com/caddyserver/forwardproxy@caddy2=github.com/klzgrad/forwardproxy@naive \
        --with angum.local/naive_stats="$tmp_dir/naive_stats" \
        --output "${NAIVE_BIN}.tmp.$$" >> "$LOG_FILE" 2>&1 ); then
        _xc_ok=1
    elif [ "$_sb_proxy_ok" -eq 1 ]; then
        echo -e " ${YELLOW}Повтор сборки через локальный Sing-box (:10881)...${NC}"
        if ( cd "$tmp_dir" && env "${go_env[@]}" ALL_PROXY="socks5h://127.0.0.1:10881" HTTPS_PROXY="socks5h://127.0.0.1:10881" "$tmp_dir/go/bin/xcaddy" build \
            --with github.com/caddyserver/forwardproxy@caddy2=github.com/klzgrad/forwardproxy@naive \
            --with angum.local/naive_stats="$tmp_dir/naive_stats" \
            --output "${NAIVE_BIN}.tmp.$$" >> "$LOG_FILE" 2>&1 ); then
            _xc_ok=1
        fi
    fi
    if [ "$_xc_ok" -eq 1 ]; then
        chmod 755 "${NAIVE_BIN}.tmp.$$"
        mv -f "${NAIVE_BIN}.tmp.$$" "$NAIVE_BIN"
        _cleanup_build_env "$tmp_dir" "$temp_swap"
        local built_sha
        built_sha=$(git ls-remote "https://github.com/klzgrad/forwardproxy.git" refs/heads/naive 2>/dev/null | awk '{print substr($1,1,7)}' | head -n1)
        set_resource_version "NAIVE_SRV_VER" "${built_sha:-source-built}"
        echo -e " ${GREEN}Naive-proxy успешно собран!${NC}"
        return 0
    fi

    _cleanup_build_env "$tmp_dir" "$temp_swap"
    echo -e " ${RED}Ошибка сборки angum-naive из исходников! Проверьте $LOG_FILE${NC}"
    return 1
}

reload_or_restart_naive() {
    if systemctl is-active --quiet angum-naive.service 2>/dev/null; then
        if ! "$NAIVE_BIN" reload --config "$NAIVE_CADDYFILE" --adapter caddyfile --address unix//run/angum-naive.sock >/dev/null 2>&1; then
            systemctl restart angum-naive.service 2>/dev/null || true
        fi
    else
        systemctl restart angum-naive.service 2>/dev/null || true
    fi
}

rebuild_naive_caddyfile() {
    load_settings
    [ -z "$NAIVE_DOMAIN" ] && return 1

    local cert_store="${NAIVE_CERT_STORE:-/var/lib/angum-certs}"
    mkdir -p "$NAIVE_CADDY_DIR" "$NAIVE_DIR" "$cert_store"
    chmod 700 "$NAIVE_CADDY_DIR" "$NAIVE_DIR" "$cert_store"
    touch "$NAIVE_USERS" && chmod 600 "$NAIVE_USERS"

    if [ -z "$NAIVE_PROBE_HOST" ]; then
        NAIVE_PROBE_HOST="probe-$(head -c 6 /dev/urandom | od -An -tx1 | tr -d ' \n').localhost"
        save_settings
    fi

    NAIVE_PORT="443"

    # Dedicated internal healthcheck credential (never pollutes client traffic/online/anti-sharing stats)
    local probe_auth_file="$NAIVE_DIR/.probe_auth"
    local probe_pass=""
    if [ -s "$probe_auth_file" ]; then
        probe_pass=$(cut -d':' -f2- "$probe_auth_file" 2>/dev/null | tr -d ' \t\r\n')
    fi
    if [ -z "$probe_pass" ] || [[ ! "$probe_pass" =~ ^[A-Za-z0-9]{16,64}$ ]]; then
        probe_pass=$(head -c 24 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 28)
        printf '__angum_probe__:%s\n' "$probe_pass" | write_atomic "$probe_auth_file" 600
    fi

    local auth_lines=""
    while IFS=':' read -r u_name u_pass; do
        [[ -z "$u_name" || "$u_name" =~ ^# ]] && continue
        auth_lines+="            basic_auth ${u_name} ${u_pass}"$'\n'
    done < "$NAIVE_USERS"
    auth_lines+="            basic_auth __angum_probe__ ${probe_pass}"$'\n'

    local stats_directive=""
    if [ -x "$NAIVE_BIN" ] && "$NAIVE_BIN" list-modules 2>/dev/null | grep -q "http.handlers.naive_stats"; then
        stats_directive="        naive_stats"$'\n'
    fi

    local has_xray_blk=0 has_cdn_blk=0
    local _x_path="" _c_path="" _okey_line=""
    if [ -n "${XRAY_DOMAIN:-}" ] && [ -n "${XRAY_PATH:-}" ] && { [ -f "$XRAY_CONF" ] || [ "${XRAY_ENABLED:-off}" = "on" ]; }; then
        has_xray_blk=1
        _x_path="${XRAY_PATH%/}"
        [[ "$_x_path" != /* ]] && _x_path="/$_x_path"
        if [ -n "${XRAY_CDN_DOMAIN:-}" ] && [ -n "${XRAY_CDN_PATH:-}" ]; then
            has_cdn_blk=1
            _c_path="${XRAY_CDN_PATH%/}"
            [[ "$_c_path" != /* ]] && _c_path="/$_c_path"
            [ -n "${XRAY_ORIGIN_KEY:-}" ] && _okey_line="        header X-Origin-Key ${XRAY_ORIGIN_KEY}"$'\n'
        fi
    fi

    # Build entire Caddyfile atomically in a single stream (no partial writes via cat >>)
    # Architecture:
    #   1) Snippet (angum_naive_route) holds naive_stats + forward_proxy + Nginx decoy fallback
    #   2) Explicit ${NAIVE_DOMAIN}:443 block guarantees automatic Let's Encrypt TLS renewal + decoy + CONNECT to self
    #   3) Catch-all :443 block ALWAYS present so HTTP/2 & HTTP/1.1 `CONNECT <target>:<port>` (where Host != NAIVE_DOMAIN)
    #      hits forward_proxy (and CDN @xray_cdn_host when CDN is enabled)
    {
        cat <<EOF
{
    admin unix//run/angum-naive.sock
    persist_config off
    grace_period 5s
    storage file_system $cert_store
    servers :443 {
        protocols h1 h2
    }
}

(angum_naive_route) {
    route {
${stats_directive}        forward_proxy {
${auth_lines}            hide_ip
            hide_via
            probe_resistance ${NAIVE_PROBE_HOST}
            upstream http://127.0.0.1:10881
        }
        header {
            -Via
            defer
        }
        reverse_proxy 127.0.0.1:8480 {
            header_up Host {host}
            header_up X-Real-IP {remote_host}
            header_up -Via
            header_up -X-Forwarded-For
            header_up -X-Forwarded-Proto
            header_up -X-Forwarded-Host
            header_down -Via
        }
    }
}

${NAIVE_DOMAIN}:443 {
    tls {
        protocols tls1.2 tls1.3
    }
    import angum_naive_route
}
EOF
        if [ "$has_cdn_blk" -eq 1 ]; then
            cat <<EOF

:443 {
    tls {
        protocols tls1.2 tls1.3
    }
    @xray_cdn_host {
        host ${XRAY_CDN_DOMAIN}
        path ${_c_path} ${_c_path}/*
${_okey_line}    }
    handle @xray_cdn_host {
        request_body {
            max_size 2MB
        }
        reverse_proxy h2c://127.0.0.1:${XRAY_CDN_PORT:-10444} {
            flush_interval -1
            header_up X-Real-IP {remote_host}
            transport http {
                versions h2c 2
                read_timeout 0
                write_timeout 0
            }
        }
    }
    handle {
        import angum_naive_route
    }
}
EOF
        else
            cat <<EOF

:443 {
    tls {
        protocols tls1.2 tls1.3
    }
    import angum_naive_route
}
EOF
        fi

        if [ "$has_xray_blk" -eq 1 ]; then
            cat <<EOF

${XRAY_DOMAIN}:443 {
    tls {
        protocols tls1.2 tls1.3
    }
    @naive_connect {
        method CONNECT
    }
    handle @naive_connect {
        import angum_naive_route
    }
    @xray_direct {
        path ${_x_path} ${_x_path}/*
    }
    handle @xray_direct {
        reverse_proxy h2c://127.0.0.1:${XRAY_DIRECT_PORT:-10443} {
            flush_interval -1
            header_up X-Real-IP {remote_host}
            transport http {
                versions h2c 2
                read_timeout 0
                write_timeout 0
            }
        }
    }
EOF
            if [ "$has_cdn_blk" -eq 1 ]; then
                cat <<EOF
    @xray_cdn_via_origin {
        path ${_c_path} ${_c_path}/*
${_okey_line}    }
    handle @xray_cdn_via_origin {
        request_body {
            max_size 2MB
        }
        reverse_proxy h2c://127.0.0.1:${XRAY_CDN_PORT:-10444} {
            flush_interval -1
            header_up X-Real-IP {remote_host}
            transport http {
                versions h2c 2
                read_timeout 0
                write_timeout 0
            }
        }
    }
EOF
            fi
            cat <<EOF
    handle {
        reverse_proxy 127.0.0.1:8480 {
            header_up Host {host}
            header_up X-Real-IP {remote_host}
            header_up -Via
            header_up -X-Forwarded-For
            header_up -X-Forwarded-Proto
            header_up -X-Forwarded-Host
            header_down -Via
        }
    }
}
EOF
        fi
    } | write_atomic "$NAIVE_CADDYFILE" 600
}
_core_uninstall_naive() {
    [ -f "$NAIVE_CADDYFILE" ] || return 1
    load_settings 2>/dev/null || true
    if [ -f "$XRAY_CONF" ] && declare -F _core_uninstall_xray >/dev/null 2>&1; then
        _core_uninstall_xray >/dev/null 2>&1 || true
    fi
    systemctl disable --now angum-naive.service >/dev/null 2>&1 || true
    rm -f "$NAIVE_SVC" /run/angum-naive-stats.json /run/angum-naive.sock
    rm -rf "$NAIVE_CADDY_DIR" "$NAIVE_DIR" "$NGINX_DECOY_DIR" "$SUBS_DIR"
    rm -f "$NGINX_DECOY_CONF" /etc/nginx/sites-enabled/angum-decoy.conf "$NGINX_SUBS_INC"
    systemctl reload nginx >/dev/null 2>&1 || true

    if command -v ufw >/dev/null 2>&1 && [ -n "${NAIVE_PORT:-}" ]; then
        ufw --force delete allow "${NAIVE_PORT}/tcp" >/dev/null 2>&1 || true
        ufw --force delete allow 80/tcp >/dev/null 2>&1 || true
    fi

    _modify_client_traffic_db "clear_naive"
    [ -x "$WORKDIR/traffic_flush.sh" ] && "$WORKDIR/traffic_flush.sh" >/dev/null 2>&1 || true

    NAIVE_ENABLED="off"
    NAIVE_DOMAIN=""
    save_settings
    systemctl daemon-reload >/dev/null 2>&1 || true
    invalidate_exit_ip_cache
    return 0
}

uninstall_naive_server() {
    if [ ! -f "$NAIVE_CADDYFILE" ]; then
        echo -e " ${RED}NaiveProxy не установлен!${NC}"
        sleep 2
        return 1
    fi

    if [ ! -f "$WG_CONF" ] && [ ! -f "$OPENFLUX_CONF" ]; then
        echo -e " ${YELLOW}Внимание: другие протоколы (AmneziaWG 3.1 / OpenFlux) не установлены.${NC}"
        echo -e " ${YELLOW}Удаление NaiveProxy приведет к полному удалению VPN-сервера.${NC}"
        uninstall
        return $?
    fi

    local rem_protos=()
    [ -f "$WG_CONF" ]       && rem_protos+=("AWG 3.1")
    [ -f "$OPENFLUX_CONF" ] && rem_protos+=("OpenFlux")
    local rem_str="${rem_protos[0]}"
    [ ${#rem_protos[@]} -gt 1 ] && rem_str="${rem_protos[0]} и ${rem_protos[1]}"

    warn_if_ssh_over_vpn
    local confirm
    echo -e " Удалить сервер NaiveProxy и сайт-заглушку Nginx?"
    read -r -p "  (работа ${rem_str} останется нетронутой) (y/N): " confirm
    [[ ! "$confirm" =~ ^[yY]$ ]] && return 0

    echo -e " ${YELLOW}Остановка и удаление NaiveProxy сервера и сайта-заглушки...${NC}"
    _core_uninstall_naive
    echo -e " ${GREEN}NaiveProxy отключен и удален.${NC}"
    echo -e " ${GREEN}Сервер продолжает работу (${rem_str}).${NC}"
    sleep 1
}

get_naive_cert_status() {
    local domain="${1:-$NAIVE_DOMAIN}"
    local cert_store="${NAIVE_CERT_STORE:-/var/lib/angum-certs}"
    if [ -z "$domain" ] || [ ! -d "$cert_store" ]; then
        echo "MISSING|Ожидает выпуска"
        return 0
    fi

    local cert_file
    cert_file=$(find "$cert_store" -type f -name "${domain}.crt" 2>/dev/null | head -n 1)
    if [ -z "$cert_file" ]; then
        cert_file=$(find "$cert_store" -type f -name "*${domain}*.crt" 2>/dev/null | head -n 1)
    fi

    if [ -z "$cert_file" ] || [ ! -s "$cert_file" ]; then
        echo "MISSING|Ожидает выпуска"
        return 0
    fi

    if ! command -v openssl >/dev/null 2>&1; then
        echo "OK|Сохранен ($cert_file)"
        return 0
    fi

    local end_raw end_ts now_ts days_left exp_date
    end_raw=$(openssl x509 -in "$cert_file" -noout -enddate 2>/dev/null | cut -d'=' -f2-)
    if [ -z "$end_raw" ]; then
        echo "ERR|Поврежденный сертификат"
        return 0
    fi

    end_ts=$(date -d "$end_raw" +%s 2>/dev/null || echo 0)
    now_ts=$(date +%s)
    exp_date=$(date -d "@$end_ts" +"%d.%m.%Y" 2>/dev/null || echo "$end_raw")
    days_left=$(( (end_ts - now_ts) / 86400 ))

    if (( days_left <= 0 )); then
        echo "EXPIRED|ИСТЕК (${exp_date})"
    elif (( days_left <= 14 )); then
        echo "WARN|Истекает ${exp_date} (осталось ${days_left} дн.)"
    else
        echo "OK|Валиден до ${exp_date} (осталось ${days_left} дн.)"
    fi
}

naive_server_menu() {
    while true; do
        load_settings
        clear
        local n_port="${NAIVE_PORT:-443}"
        local nv_st="${RED}НЕ УСТАНОВЛЕН${NC}"
        if systemctl is-active --quiet angum-naive.service 2>/dev/null; then
            nv_st="${GREEN}РАБОТАЕТ${NC} (TCP ${n_port} | ${NAIVE_DOMAIN})"
        elif [ -f "$NAIVE_CADDYFILE" ]; then
            nv_st="${YELLOW}ОСТАНОВЛЕН${NC} (${NAIVE_DOMAIN}:${n_port})"
        fi

        local decoy_label="Встроенный"
        [ "${NAIVE_DECOY_MODE:-builtin}" = "custom_dir" ] && decoy_label="Свой сайт ${NAIVE_DECOY_SRC:-локальный}"
        [ "${NAIVE_DECOY_MODE:-builtin}" = "proxy" ] && decoy_label="Прокси (${NAIVE_DECOY_SRC})"

        local ngx_st="${RED}ОСТАНОВЛЕН${NC}"
        if systemctl is-active --quiet nginx 2>/dev/null && [ -f "$NGINX_DECOY_CONF" ]; then
            ngx_st="${GREEN}РАБОТАЕТ (${decoy_label})${NC}"
        fi

        local cert_code cert_msg cert_st
        IFS='|' read -r cert_code cert_msg <<< "$(get_naive_cert_status "$NAIVE_DOMAIN")"
        case "$cert_code" in
            OK)          cert_st="${GREEN}${cert_msg}${NC}" ;;
            WARN)        cert_st="${YELLOW}${cert_msg}${NC}" ;;
            EXPIRED|ERR) cert_st="${RED}${cert_msg}${NC}" ;;
            *)           cert_st="${YELLOW}${cert_msg}${NC}" ;;
        esac

        local up_st="${RED}Не настроен${NC}"
        if [ -f "$NAIVE_CADDYFILE" ] && grep -q "upstream http://127.0.0.1:10881" "$NAIVE_CADDYFILE" 2>/dev/null; then
            if ss -tln 2>/dev/null | grep -qE "127\.0\.0\.1:10881([[:space:]]|$)"; then
                up_st="${GREEN}Upstream -> Sing-box${NC} (127.0.0.1:10881)"
            else
                up_st="${RED}Upstream готов, но Sing-box(:10881) ОСТАНОВЛЕН${NC}"
            fi
        fi

        echo -e "${CYAN}=========================================================${NC}"
        echo -e " Настройки NaiveProxy (TCP:${n_port}) и Заглушки Nginx"
        echo -e "${CYAN}=========================================================${NC}"
        echo -e " Статус Naive:   $nv_st"
        echo -e " Заглушка Nginx: $ngx_st"
        echo -e " TLS-сертификат: $cert_st"
        echo -e " Маршрут:        $up_st"
        echo -e " ACME продление: ${GREEN}Прямое${NC} (мимо клиентских туннелей)"
        echo -e "${CYAN}=========================================================${NC}"
        echo " 1. Изменить домен NaiveProxy"
        echo " 2. Настроить сайт-заглушку (Встроенный / Свой сайт)"
        echo " 3. Перезапустить службы NaiveProxy и Nginx"
        echo " 4. Пересобрать бинарник angum-naive из исходников"
        echo -e " 5. ${RED}Удалить NaiveProxy (сертификат сохранится на VPS)${NC}"
        echo " 0. Назад в главное меню"
        echo -e "${CYAN}=========================================================${NC}"
        local nv_opt
        read -r -p " Выберите действие (0-5): " nv_opt
        case "${nv_opt:-0}" in
            1) install_naive_server ;;
            2) configure_naive_decoy_menu ;;
            3)
                deploy_nginx_decoy "preserve" >/dev/null 2>&1 || true
                rebuild_naive_caddyfile
                systemctl restart nginx 2>/dev/null || true
                systemctl restart angum-naive.service 2>/dev/null || true
                echo -e " ${GREEN}Конфиги обновлены, службы Nginx и NaiveProxy перезапущены!${NC}"
                sleep 1
                ;;
            4)
                ensure_caddy_naive_bin "1"
                rebuild_naive_caddyfile
                systemctl is-active --quiet angum-naive.service && systemctl restart angum-naive.service
                read -r -p " Нажмите Enter..."
                ;;
            5) uninstall_naive_server; [ ! -f "$NAIVE_CADDYFILE" ] && return ;;
            0) return ;;
            *) echo -e " ${RED}Неверный выбор!${NC}"; sleep 1 ;;
        esac
    done
}
