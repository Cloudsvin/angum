#!/bin/bash
# Angum — External Component Updates & Service Lifecycle

external_resources_menu() {
    while true; do
        clear
        echo -e "${CYAN}=========================================================${NC}"
        echo -e " Проверка и обновление всех внешних компонентов сервера"
        echo -e "${CYAN}=========================================================${NC}"
        echo -e " ${YELLOW}Опрос репозиториев Ubuntu APT, PPA и GitHub...${NC}\n"

        local tmp_upd
        tmp_upd=$(mktemp -d "$SESSION_TMP/upd.XXXXXX")
        ( get_latest_angum_release_tag > "$tmp_upd/angum" ) &
        ( apt_safe update -q >/dev/null 2>&1 || true ) &
        ( git ls-remote "https://github.com/klzgrad/forwardproxy.git" refs/heads/naive 2>/dev/null | awk '{print substr($1,1,7)}' | head -n1 > "$tmp_upd/naive" ) &
        ( get_remote_github_tag "Alexey71/opera-proxy" > "$tmp_upd/opera" ) &
        ( get_remote_git_sha "https://github.com/Psiphon-Labs/psiphon-tunnel-core-binaries.git" > "$tmp_upd/psi" ) &
        ( get_remote_github_tag "SagerNet/sing-box" > "$tmp_upd/sb" ) &
        ( get_remote_github_tag "vernette/warpscout" > "$tmp_upd/warpscout" ) &
    ( get_remote_github_tag "XTLS/Xray-core" > "$tmp_upd/xray" ) &
        (
            of_r=$(get_remote_github_tag "p1neappleXpress/OpenFlux")
            [ -z "$of_r" ] && of_r=$(get_remote_git_sha "https://github.com/p1neappleXpress/OpenFlux.git")
            echo "$of_r" > "$tmp_upd/openflux"
        ) &
        wait

        # 0. Angum (сам скрипт управления и встроенная заглушка)
        local loc_angum="${ANGUM_VERSION}" rem_angum st_angum prev_angum_rel=""
        rem_angum=$(< "$tmp_upd/angum")
        if [[ "$ANGUM_REPO" == *"YOUR_GITHUB_USER"* ]] || [ -z "$ANGUM_REPO" ]; then
            rem_angum="репозиторий не задан"
            st_angum="${YELLOW}[Укажите ANGUM_REPO]${NC}"
        elif [ -z "$rem_angum" ]; then
            rem_angum="недоступен"
            st_angum="${YELLOW}[Нет связи с GitHub]${NC}"
        elif [ "$loc_angum" = "$rem_angum" ]; then
            st_angum="${GREEN}[Актуально]${NC}"
        else
            st_angum="${YELLOW}[Доступно обновление]${NC}"
        fi
        prev_angum_rel=$(get_angum_previous_release 2>/dev/null || true)

        # 1. AWG Kernel Module (APT PPA)
        local loc_kmod rem_kmod st_kmod
        loc_kmod=$(dpkg-query -W -f='${Version}' amneziawg-dkms 2>/dev/null || echo "не установлен")
        rem_kmod=$(apt-cache policy amneziawg-dkms 2>/dev/null | awk '/Candidate:/ {print $2}')
        [[ -z "$rem_kmod" || "$rem_kmod" == "(none)" ]] && rem_kmod="$loc_kmod"
        if [ "$loc_kmod" = "не установлен" ]; then
            st_kmod="${CYAN}[Не установлен]${NC}"
        elif [ "$loc_kmod" = "$rem_kmod" ]; then
            st_kmod="${GREEN}[Актуально]${NC}"
        else
            st_kmod="${YELLOW}[Доступно обновление]${NC}"
        fi

        # 2. AWG Tools (APT PPA)
        local loc_tools rem_tools st_tools
        loc_tools=$(dpkg-query -W -f='${Version}' amneziawg-tools 2>/dev/null || echo "не установлен")
        rem_tools=$(apt-cache policy amneziawg-tools 2>/dev/null | awk '/Candidate:/ {print $2}')
        [[ -z "$rem_tools" || "$rem_tools" == "(none)" ]] && rem_tools="$loc_tools"
        if [ "$loc_tools" = "не установлен" ]; then
            st_tools="${CYAN}[Не установлен]${NC}"
        elif [ "$loc_tools" = "$rem_tools" ]; then
            st_tools="${GREEN}[Актуально]${NC}"
        else
            st_tools="${YELLOW}[Доступно обновление]${NC}"
        fi

        # 3. NaiveProxy (angum-naive / klzgrad ветка naive)
        local loc_naive rem_naive st_naive
        if [ -x "$NAIVE_BIN" ]; then
            loc_naive=$(get_resource_version "NAIVE_SRV_VER" "")
            [ -z "$loc_naive" ] && loc_naive="установлен"
        else
            loc_naive="не скачан"
        fi
        rem_naive=$(< "$tmp_upd/naive")
        rem_naive="${rem_naive:-недоступен}"
        if [ "$loc_naive" = "$rem_naive" ]; then
            st_naive="${GREEN}[Актуально]${NC}"
        elif [ "$loc_naive" = "не скачан" ]; then
            st_naive="${CYAN}[Не скачан]${NC}"
        elif [ "$rem_naive" = "недоступен" ]; then
            st_naive="${YELLOW}[Нет связи с GitHub]${NC}"
        else
            st_naive="${YELLOW}[Доступно обновление]${NC}"
        fi

        # 3b. Xray-core (XTLS/Xray-core)
    local loc_xray="не установлен" rem_xray st_xray=""
    if [ -x "$XRAY_BIN" ]; then
        loc_xray=$(get_resource_version "XRAY_VER" "")
        [ -z "$loc_xray" ] && loc_xray="установлен"
    fi
    rem_xray=$(< "$tmp_upd/xray")
    [ -z "$rem_xray" ] && rem_xray="недоступен"
    if [ -x "$XRAY_BIN" ] || [ -f "$XRAY_CONF" ]; then
        if [ "$rem_xray" != "недоступен" ] && [ "$loc_xray" != "$rem_xray" ]; then
            st_xray="${YELLOW}[ДОСТУПНО ОБНОВЛЕНИЕ]${NC}"
        elif [ "$rem_xray" != "недоступен" ]; then
            st_xray="${GREEN}[Актуально]${NC}"
        fi
    fi

    # 4. OpenFlux (p1neappleXpress/OpenFlux)
        local loc_of rem_of st_of
        if [ -x "$OPENFLUX_BIN" ]; then
            loc_of=$(get_resource_version "OPENFLUX_VER" "")
            [ -z "$loc_of" ] && loc_of="установлен"
        else
            loc_of="не скачан"
        fi
        rem_of=$(< "$tmp_upd/openflux")
        rem_of="${rem_of:-недоступен}"
        if [ "$loc_of" = "$rem_of" ]; then
            st_of="${GREEN}[Актуально]${NC}"
        elif [ "$loc_of" = "не скачан" ]; then
            st_of="${CYAN}[Не скачан]${NC}"
        elif [ "$rem_of" = "недоступен" ]; then
            st_of="${YELLOW}[Нет связи с GitHub]${NC}"
        else
            st_of="${YELLOW}[Доступно обновление]${NC}"
        fi

        # 5. Opera Proxy (Alexey71/opera-proxy)
        local loc_opera rem_opera st_opera
        if [ -x "$OPERA_BIN" ]; then
            loc_opera=$(get_resource_version "OPERA_VER" "")
            [ -z "$loc_opera" ] && loc_opera=$("$OPERA_BIN" -version 2>&1 | grep -oE 'v?[0-9]+\.[0-9]+\.[0-9]+' | head -n1 || echo "установлен")
        else
            loc_opera="не скачан"
        fi
        rem_opera=$(< "$tmp_upd/opera")
        rem_opera="${rem_opera:-недоступен}"
        if [ "$loc_opera" = "$rem_opera" ]; then
            st_opera="${GREEN}[Актуально]${NC}"
        elif [ "$loc_opera" = "не скачан" ]; then
            st_opera="${CYAN}[Не скачан]${NC}"
        elif [ "$rem_opera" = "недоступен" ]; then
            st_opera="${YELLOW}[Нет связи с GitHub]${NC}"
        else
            st_opera="${YELLOW}[Доступно обновление]${NC}"
        fi

        # 6. Psiphon Tunnel Core + psiphon.config
        local loc_psi rem_psi st_psi
        if [ -x "$PSIPHON_BIN" ]; then
            loc_psi=$(get_resource_version "PSIPHON_SHA" "скачан")
        else
            loc_psi="не скачан"
        fi
        rem_psi=$(< "$tmp_upd/psi")
        rem_psi="${rem_psi:-недоступен}"
        if [ "$loc_psi" = "$rem_psi" ]; then
            st_psi="${GREEN}[Актуально]${NC}"
        elif [ "$loc_psi" = "не скачан" ]; then
            st_psi="${CYAN}[Не скачан]${NC}"
        elif [ "$rem_psi" = "недоступен" ]; then
            st_psi="${YELLOW}[Нет связи с GitHub]${NC}"
        else
            st_psi="${YELLOW}[Доступно обновление]${NC}"
        fi

        # 7. sing-box (SagerNet)
        local loc_sb rem_sb st_sb
        if [ -x "$SINGBOX_BIN" ]; then
            loc_sb=$(get_resource_version "SINGBOX_VER" "")
            [ -z "$loc_sb" ] && loc_sb=$("$SINGBOX_BIN" version 2>/dev/null | awk '/sing-box version/ {print "v"$3}' | head -n1 || echo "скачан")
        else
            loc_sb="не скачан"
        fi
        rem_sb=$(< "$tmp_upd/sb")
        rem_sb="${rem_sb:-недоступен}"
        if [ "$loc_sb" = "$rem_sb" ]; then
            st_sb="${GREEN}[Актуально]${NC}"
        elif [ "$loc_sb" = "не скачан" ]; then
            st_sb="${CYAN}[Не скачан]${NC}"
        elif [ "$rem_sb" = "недоступен" ]; then
            st_sb="${YELLOW}[Нет связи с GitHub]${NC}"
        else
            st_sb="${YELLOW}[Доступно обновление]${NC}"
        fi

        # 8. warpscout (vernette/warpscout)
        local loc_ws rem_ws st_ws
        if [ -x "$WARPSCOUT_BIN" ]; then
            loc_ws=$(get_resource_version "WARPSCOUT_VER" "скачан")
        else
            loc_ws="не скачан"
        fi
        rem_ws=$(< "$tmp_upd/warpscout")
        rem_ws="${rem_ws:-недоступен}"
        if [ "$loc_ws" = "$rem_ws" ]; then
            st_ws="${GREEN}[Актуально]${NC}"
        elif [ "$loc_ws" = "не скачан" ]; then
            st_ws="${CYAN}[Не скачан]${NC}"
        elif [ "$rem_ws" = "недоступен" ]; then
            st_ws="${YELLOW}[Нет связи с GitHub]${NC}"
        else
            st_ws="${YELLOW}[Доступно обновление]${NC}"
        fi
        rm -rf "$tmp_upd"

        # 9. Speedtest CLI (Ookla)
        local loc_spd rem_spd="1.2.0" st_spd
        if [ -x "/usr/local/bin/speedtest" ]; then
            loc_spd=$(/usr/local/bin/speedtest --version 2>/dev/null | head -n1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n1)
            loc_spd="${loc_spd:-1.2.0}"
            if [ "$loc_spd" = "$rem_spd" ]; then
                st_spd="${GREEN}[Актуально]${NC}"
            else
                st_spd="${YELLOW}[Доступно обновление]${NC}"
            fi
        else
            loc_spd="не установлен"
            st_spd="${CYAN}[Не установлен]${NC}"
        fi

        # 10. Системные пакеты Ubuntu (APT)
        local upg_count st_apt cur_k latest_k
        cur_k=$(uname -r)
        latest_k=$(find /boot -maxdepth 1 -name "vmlinuz-*" 2>/dev/null | sed 's|/boot/vmlinuz-||' | sort -V | tail -n 1)
        latest_k="${latest_k:-$cur_k}"
        upg_count=$(apt list --upgradable 2>/dev/null | awk 'NR>1 && /\// {c++} END {print c+0}')
        if [ "${upg_count:-0}" -eq 0 ]; then
            st_apt="${GREEN}[Актуально]${NC}"
        else
            st_apt="${YELLOW}[Доступно обновлений APT: ${upg_count} шт.]${NC}"
        fi

        echo -e " ${CYAN}Angum (Скрипт и заглушка)${NC} $st_angum\n Установлено [${YELLOW}${loc_angum}${NC}]\n GitHub      [${GREEN}${rem_angum}${NC}]\n"
        echo -e " ${CYAN}AWG 3.1 Kernel Module${NC} $st_kmod\n Установлено [${YELLOW}${loc_kmod}${NC}]\n PPA         [${GREEN}${rem_kmod}${NC}]\n"
        echo -e " ${CYAN}AWG 3.1 Tools (awg)${NC} $st_tools\n Установлено [${YELLOW}${loc_tools}${NC}]\n PPA         [${GREEN}${rem_tools}${NC}]\n"
        echo -e " ${CYAN}NaiveProxy (Caddy)${NC} $st_naive\n Установлено [${YELLOW}${loc_naive}${NC}]\n GitHub      [${GREEN}${rem_naive}${NC}]\n"
        echo -e " ${CYAN}Xray-core (VLESS XHTTP)${NC} $st_xray\n Установлено [${YELLOW}${loc_xray}${NC}]\n GitHub      [${GREEN}${rem_xray}${NC}]\n"
    echo -e " ${CYAN}OpenFlux (Белые списки)${NC} $st_of\n Установлено [${YELLOW}${loc_of}${NC}]\n GitHub      [${GREEN}${rem_of}${NC}]\n"
        echo -e " ${CYAN}Opera Proxy (Alexey71)${NC} $st_opera\n Установлено [${YELLOW}${loc_opera}${NC}]\n GitHub      [${GREEN}${rem_opera}${NC}]\n"
        echo -e " ${CYAN}Psiphon Core + Config${NC} $st_psi\n Установлено [${YELLOW}${loc_psi}${NC}]\n GitHub      [${GREEN}${rem_psi}${NC}]\n"
        echo -e " ${CYAN}Sing-box (SagerNet)${NC} $st_sb\n Установлено [${YELLOW}${loc_sb}${NC}]\n GitHub      [${GREEN}${rem_sb}${NC}]\n"
        echo -e " ${CYAN}WARP Scanner (warpscout)${NC} $st_ws\n Установлено [${YELLOW}${loc_ws}${NC}]\n GitHub      [${GREEN}${rem_ws}${NC}]\n"
        echo -e " ${CYAN}Ookla Speedtest CLI${NC} $st_spd\n Установлено [${YELLOW}${loc_spd}${NC}]\n Официально  [${GREEN}${rem_spd}${NC}]\n"
        echo -e " ${CYAN}Пакеты ОС Ubuntu/Ядро${NC} $st_apt\n Установлено [${YELLOW}${cur_k}${NC}]\n В системе   [${GREEN}${latest_k} (обновлений: ${upg_count})${NC}]"
        echo -e "${CYAN}=========================================================${NC}"
        echo " 1. Обновить ВСЕ установленные компоненты и пакеты"
        echo " 2. Обновить Angum скрипт"
        echo " 3. Обновить модуль ядра и утилиты AWG 3.1"
        echo " 4. Скачать / Обновить сервер NaiveProxy"
        echo " 5. Скачать / Обновить Opera Proxy"
        echo " 6. Скачать / Обновить PsiphonVPN"
        echo " 7. Скачать / Обновить ядро маршрутизации Sing-box"
        echo " 8. Скачать / Обновить сканер WARP"
        echo " 9. Установить / Переустановить Ookla Speedtest CLI"
        echo " 10. Обновить системные пакеты Ubuntu и ядра"
        echo " 11. Скачать / Обновить OpenFlux"
        echo " 12. Скачать / Обновить Xray-core (XHTTP)"
        [ -n "$prev_angum_rel" ] && echo " R. Откатить Angum на предыдущую версию (${prev_angum_rel})"
        echo " 0. Назад"
        echo -e "${CYAN}=========================================================${NC}"

        local u_opt
        read -r -p " Выберите действие (0-12${prev_angum_rel:+, R}): " u_opt
        case "${u_opt:-0}" in
            1)
                echo -e "\n${CYAN} Обновление всех установленных компонентов${NC}"
                if [ "${upg_count:-0}" -gt 0 ]; then
                    echo -e " ${CYAN}Обновление системных пакетов Ubuntu (APT)...${NC}"
                    apt_safe upgrade -y --with-new-pkgs >> "$LOG_FILE" 2>&1 || true
                    ensure_kernel_dkms_sync
                fi
                if [ -f "$WG_CONF" ]; then
                    if [ "$loc_kmod" != "$rem_kmod" ] || [ "$loc_tools" != "$rem_tools" ]; then
                        update_system "nopause"
                    else
                        ensure_kernel_dkms_sync
                        echo -e " ${GREEN}[OK]${NC} Модуль ядра и утилиты AWG 3.1 актуальны."
                    fi
                fi
                if [ -x "$NAIVE_BIN" ] || [ -f "$NAIVE_CADDYFILE" ]; then
                    if [ "$rem_naive" = "недоступен" ] && [ -x "$NAIVE_BIN" ]; then
                        echo -e " ${YELLOW}[WARN]${NC} NaiveProxy: нет связи с GitHub, обновление пропущено."
                    elif [ "$loc_naive" != "$rem_naive" ] || [ ! -x "$NAIVE_BIN" ]; then
                        if ensure_caddy_naive_bin "1"; then
                            rebuild_naive_caddyfile
                            systemctl is-active --quiet angum-naive.service && systemctl restart angum-naive.service
                        fi
                    else
                        echo -e " ${GREEN}[OK]${NC} NaiveProxy (angum-naive) актуален."
                    fi
                fi
                if [ -x "$XRAY_BIN" ] || [ -f "$XRAY_CONF" ]; then
                    if [ "$rem_xray" = "недоступен" ] && [ -x "$XRAY_BIN" ]; then
                        echo -e " ${YELLOW}[WARN]${NC} Xray-core: нет связи с GitHub, обновление пропущено."
                    elif [ "$loc_xray" != "$rem_xray" ] || [ ! -x "$XRAY_BIN" ]; then
                        if ensure_xray_bin "1" && [ -f "$XRAY_CONF" ]; then
                            rebuild_xray_config >/dev/null 2>&1 || true
                            _xray_restart_and_verify || echo -e " ${RED}[FAIL] Xray-core обновлён, но служба не запустилась!${NC}"
                        fi
                    else
                        echo -e " ${GREEN}[OK]${NC} Xray-core актуален."
                    fi
                fi
                if [ -x "$OPENFLUX_BIN" ] || [ -f "$OPENFLUX_CONF" ]; then
                    if [ "$rem_of" = "недоступен" ] && [ -x "$OPENFLUX_BIN" ]; then
                        echo -e " ${YELLOW}[WARN]${NC} OpenFlux: нет связи с GitHub, обновление пропущено."
                    elif [ "$loc_of" != "$rem_of" ] || [ ! -x "$OPENFLUX_BIN" ]; then
                        if ensure_openflux_bin "1" && [ -f "$OPENFLUX_CONF" ]; then
                            rebuild_openflux_template
                            if [ "${OPENFLUX_ENABLED:-off}" = "on" ]; then
                                setup_singbox_service >/dev/null 2>&1 || true
                                local _c_of
                                while IFS= read -r _c_of; do
                                    [ -n "$_c_of" ] && systemctl is-active --quiet "angum-openflux@${_c_of}.service" &&                                         systemctl restart "angum-openflux@${_c_of}.service" 2>/dev/null || true
                                done < <(_of_list_clients)
                                sleep 2
                                while IFS= read -r _c_of; do
                                    [ -n "$_c_of" ] && systemctl is-active --quiet "angum-openflux@${_c_of}.service" && \
                                        _of_refresh_client_link "$_c_of" >/dev/null 2>&1 || true
                                done < <(_of_list_clients)
                            fi
                        fi
                    else
                        echo -e " ${GREEN}[OK]${NC} OpenFlux актуален."
                    fi
                fi
                if [ -x "$OPERA_BIN" ] || [ -f "$OPERA_CONF" ]; then
                    if [ "$rem_opera" = "недоступен" ] && [ -x "$OPERA_BIN" ]; then
                        echo -e " ${YELLOW}[WARN]${NC} Opera Proxy: нет связи с GitHub, обновление пропущено."
                    elif [ "$loc_opera" != "$rem_opera" ] || [ ! -x "$OPERA_BIN" ]; then
                        if download_opera_proxy_bin "1" && systemctl is-active --quiet angum-opera.service; then
                            apply_opera_config
                            systemctl restart angum-opera.service
                            sleep 1
                            reload_active_singbox >/dev/null 2>&1 || true
                        fi
                    else
                        echo -e " ${GREEN}[OK]${NC} Opera Proxy актуален."
                    fi
                fi
                if [ -x "$PSIPHON_BIN" ] || [ -f "$PSIPHON_CONF" ]; then
                    if [ "$rem_psi" = "недоступен" ] && [ -x "$PSIPHON_BIN" ]; then
                        echo -e " ${YELLOW}[WARN]${NC} Psiphon Tunnel Core: нет связи с GitHub, обновление пропущено."
                    elif [ "$loc_psi" != "$rem_psi" ] || [ ! -x "$PSIPHON_BIN" ]; then
                        update_psiphon_resources
                    else
                        echo -e " ${GREEN}[OK]${NC} Psiphon Tunnel Core актуален."
                    fi
                fi
                if [ "$rem_sb" = "недоступен" ] && [ -x "$SINGBOX_BIN" ]; then
                    echo -e " ${YELLOW}[WARN]${NC} Sing-box: нет связи с GitHub, обновление пропущено."
                elif [ "$loc_sb" != "$rem_sb" ] || [ ! -x "$SINGBOX_BIN" ]; then
                    if ensure_singbox_bin "1"; then
                        ensure_sb_geo_resources "1"
                        reload_active_singbox >/dev/null 2>&1 || true
                    fi
                else
                    ensure_sb_geo_resources "1"
                    reload_active_singbox >/dev/null 2>&1 || true
                    echo -e " ${GREEN}[OK]${NC} Sing-box и базы GeoIP/Geosite (.srs) актуальны."
                fi
                if [ -x "$WARPSCOUT_BIN" ] || [ -s "$WARP_CONF" ]; then
                    if [ "$rem_ws" = "недоступен" ] && [ -x "$WARPSCOUT_BIN" ]; then
                        echo -e " ${YELLOW}[WARN]${NC} warpscout: нет связи с GitHub, обновление пропущено."
                    elif [ "$loc_ws" != "$rem_ws" ] || [ ! -x "$WARPSCOUT_BIN" ]; then
                        ensure_warpscout_bin "1"
                    else
                        echo -e " ${GREEN}[OK]${NC} Сканер WARP (warpscout) актуален."
                    fi
                fi
                if [ ! -x "/usr/local/bin/speedtest" ] || [ "$loc_spd" != "$rem_spd" ]; then
                    ensure_speedtest_cli "1"
                fi
                local angum_was_updated=0
                if [[ "$ANGUM_REPO" != *"YOUR_GITHUB_USER"* ]] && [ -n "$rem_angum" ] && [ "$rem_angum" != "недоступен" ] && [ "$loc_angum" != "$rem_angum" ]; then
                    if self_update_angum "$rem_angum" "menu"; then
                        angum_was_updated=1
                    fi
                fi
                invalidate_exit_ip_cache
                echo -e " ${GREEN}Проверка и обновление всех компонентов завершены!${NC}"
                read -r -p " Нажмите Enter..."
                if [ "$angum_was_updated" -eq 1 ]; then
                    _angum_reexec_after_update
                fi
                ;;
            2)
                if self_update_angum "" "menu"; then
                    read -r -p " Нажмите Enter для перезапуска Angum..."
                    _angum_reexec_after_update
                else
                    read -r -p " Нажмите Enter..."
                fi
                ;;
            3) update_system ;;
            4)
                if ensure_caddy_naive_bin "1"; then
                    rebuild_naive_caddyfile
                    systemctl is-active --quiet angum-naive.service && systemctl restart angum-naive.service
                fi
                read -r -p " Нажмите Enter..."
                ;;
            5)
                if download_opera_proxy_bin "1"; then
                    if systemctl is-active --quiet angum-opera.service; then
                        apply_opera_config
                        systemctl restart angum-opera.service
                        sleep 1
                        reload_active_singbox >/dev/null 2>&1 || true
                        invalidate_exit_ip_cache
                    fi
                    echo -e " ${GREEN}Opera Proxy успешно обновлен!${NC}"
                fi
                read -r -p " Нажмите Enter..."
                ;;
            6) update_psiphon_resources; read -r -p " Нажмите Enter..." ;;
            7)
                if ensure_singbox_bin "1"; then
                    reload_active_singbox >/dev/null 2>&1 || true
                    echo -e " ${GREEN}Sing-box успешно обновлен!${NC}"
                fi
                read -r -p " Нажмите Enter..."
                ;;
            8) ensure_warpscout_bin "1"; read -r -p " Нажмите Enter..." ;;
            9) ensure_speedtest_cli "1"; read -r -p " Нажмите Enter..." ;;
            10)
                echo -e " ${CYAN}Обновление системных пакетов Ubuntu и проверка DKMS...${NC}"
                apt_safe update -q && apt_safe upgrade -y --with-new-pkgs
                ensure_kernel_dkms_sync
                echo -e " ${GREEN}Системные пакеты Ubuntu успешно обновлены!${NC}"
                read -r -p " Нажмите Enter..."
                ;;
            11)
                if ensure_openflux_bin "1" && [ -f "$OPENFLUX_CONF" ]; then
                    rebuild_openflux_template
                    if [ "${OPENFLUX_ENABLED:-off}" = "on" ]; then
                        setup_singbox_service >/dev/null 2>&1 || true
                        local _c_of
                        while IFS= read -r _c_of; do
                            [ -n "$_c_of" ] && systemctl is-active --quiet "angum-openflux@${_c_of}.service" && \
                                systemctl restart "angum-openflux@${_c_of}.service" 2>/dev/null || true
                        done < <(_of_list_clients)
                        sleep 2
                        while IFS= read -r _c_of; do
                            [ -n "$_c_of" ] && systemctl is-active --quiet "angum-openflux@${_c_of}.service" && \
                                _of_refresh_client_link "$_c_of" >/dev/null 2>&1 || true
                        done < <(_of_list_clients)
                    fi
                fi
                read -r -p " Нажмите Enter..."
                ;;
            12)
                if ensure_xray_bin "1" && [ -f "$XRAY_CONF" ]; then
                    rebuild_xray_config >/dev/null 2>&1 || true
                    if _xray_restart_and_verify; then
                        echo -e " ${GREEN}Xray-core обновлён и успешно перезапущен!${NC}"
                    else
                        echo -e " ${RED}Ошибка запуска Xray после обновления! Проверьте journalctl -u angum-xray -n 30${NC}"
                    fi
                fi
                read -r -p " Нажмите Enter..."
                ;;
            [rR])
                if rollback_angum "menu"; then
                    read -r -p " Нажмите Enter для перезапуска Angum..."
                    _angum_reexec_after_update
                else
                    read -r -p " Нажмите Enter..."
                fi
                ;;
            0) return ;;
            *) echo -e " ${RED}Неверный выбор!${NC}"; sleep 1 ;;
        esac
    done
}

restart_server() {
    if [ ! -f "$WG_CONF" ]; then
        echo -e " ${RED}Сервер не установлен!${NC}"
        sleep 2
        return
    fi
    echo -e " ${YELLOW}Перезапуск службы протокола AWG...${NC}"
    [ -x "$WORKDIR/traffic_flush.sh" ] && "$WORKDIR/traffic_flush.sh" 2>/dev/null || true
    if systemctl restart awg-quick@wg0; then
        setup_traffic_accounting
        invalidate_exit_ip_cache
        echo -e " ${GREEN}Успешно!${NC}"
    else
        echo -e " ${RED}Ошибка при перезапуске! Проверьте: journalctl -u awg-quick@wg0 -e${NC}"
    fi
    read -r -p " Нажмите Enter, чтобы продолжить..."
}

update_system() {
    local pause_mode="${1:-interactive}"
    if [ ! -f "$WG_CONF" ]; then
        echo -e " ${RED}Сервер не установлен!${NC}"
        sleep 2
        return
    fi

    echo -e " ${CYAN}Проверка обновлений модуля ядра и утилит AWG 3.1...${NC}"
    apt_safe update -q >> "$LOG_FILE" 2>&1 || true

    local old_dkms old_tools new_dkms new_tools
    old_dkms=$(dpkg-query -W -f='${Version}' amneziawg-dkms 2>/dev/null || echo "")
    old_tools=$(dpkg-query -W -f='${Version}' amneziawg-tools 2>/dev/null || echo "")

    if ! check_awg31_support; then
        install_deps "force" || return 1
    else
        apt_safe install -y --only-upgrade amneziawg amneziawg-dkms amneziawg-tools >> "$LOG_FILE" 2>&1 || true
        ensure_kernel_dkms_sync
    fi

    new_dkms=$(dpkg-query -W -f='${Version}' amneziawg-dkms 2>/dev/null || echo "")
    new_tools=$(dpkg-query -W -f='${Version}' amneziawg-tools 2>/dev/null || echo "")

    ensure_vpn_gen "force"
    apply_sysctl_tuning

    if [ "$old_dkms" = "$new_dkms" ] && [ "$old_tools" = "$new_tools" ] && lsmod 2>/dev/null | grep -q "^amneziawg"; then
        echo -e " ${GREEN}Уже установлена последняя версия AWG 3.1 (${new_tools:-актуально}). Перезапуск туннелей не требуется.${NC}"
        [[ "$pause_mode" != "nopause" && "$pause_mode" != "noninteractive" ]] && read -r -p " Нажмите Enter, чтобы продолжить..."
        return 0
    fi

    echo -e " ${GREEN}Обнаружено и установлено обновление AWG 3.1 (${old_tools:-нет} -> ${new_tools}).${NC}"
    echo -e " ${YELLOW}Перезагрузка модуля ядра amneziawg...${NC}"
    [ -x "$WORKDIR/traffic_flush.sh" ] && "$WORKDIR/traffic_flush.sh" 2>/dev/null || true

    local extwg1_was_active=0 extwg2_was_active=0
    if systemctl is-active --quiet awg-quick@extwg1 2>/dev/null || ip link show extwg1 >/dev/null 2>&1; then
        extwg1_was_active=1
        systemctl stop awg-quick@extwg1 2>/dev/null || true
        ip link delete extwg1 2>/dev/null || true
    fi
    if systemctl is-active --quiet awg-quick@extwg2 2>/dev/null || ip link show extwg2 >/dev/null 2>&1; then
        extwg2_was_active=1
        systemctl stop awg-quick@extwg2 2>/dev/null || true
        ip link delete extwg2 2>/dev/null || true
    fi

    systemctl stop awg-quick@wg0 2>/dev/null || true
    ip link delete wg0 2>/dev/null || true

    local wait_count=0
    while lsmod 2>/dev/null | grep -q "^amneziawg"; do
        modprobe -r amneziawg 2>/dev/null && break
        sleep 1
        ((wait_count++))
        [ "$wait_count" -ge 5 ] && break
    done
    modprobe amneziawg 2>/dev/null || true

    systemctl start awg-quick@wg0 2>/dev/null || true
    [ "$extwg1_was_active" -eq 1 ] && systemctl start awg-quick@extwg1 2>/dev/null || true
    [ "$extwg2_was_active" -eq 1 ] && systemctl start awg-quick@extwg2 2>/dev/null || true
    [ -x "$SINGBOX_UP" ] && systemctl is-active --quiet angum-singbox.service && "$SINGBOX_UP" >/dev/null 2>&1 || true
    setup_traffic_accounting

    if systemctl is-active --quiet awg-quick@wg0; then
        echo -e " ${GREEN}Служба перезапущена на обновленном модуле AWG 3.1${NC}"
    else
        echo -e " ${RED}Внимание: Служба не запустилась автоматически.${NC}"
        echo -e " ${RED}Проверьте логи или выполните reboot.${NC}"
    fi
    [[ "$pause_mode" != "nopause" && "$pause_mode" != "noninteractive" ]] && read -r -p " Нажмите Enter, чтобы продолжить..."
}

stop_vpn_server() {
    if [ ! -f "$WG_CONF" ]; then
        echo -e " ${RED}Сервер не установлен!${NC}"; sleep 2; return
    fi
    if ! systemctl is-active --quiet awg-quick@wg0; then
        echo -e " ${YELLOW}Протокол AWG уже остановлен.${NC}"
        local start_ans
        read -r -p " Запустить протокол AWG сейчас? (y/n, Enter - y): " start_ans
        if [[ -z "$start_ans" || "$start_ans" =~ ^[yY]$ ]]; then
            systemctl start awg-quick@wg0 && setup_traffic_accounting && echo -e " ${GREEN}Протокол AWG запущен!${NC}"
        fi
        sleep 1
        return
    fi

    warn_if_ssh_over_vpn
    local confirm
	echo -e " Вы действительно хотите остановить протокол AWG?"
    read -r -p " (y/N): " confirm
    if [[ "$confirm" =~ ^[yY]$ ]]; then
        [ -x "$WORKDIR/traffic_flush.sh" ] && "$WORKDIR/traffic_flush.sh" 2>/dev/null || true
        systemctl stop awg-quick@wg0
        echo -e " ${YELLOW}Протокол AWG остановлен.${NC}"
    else
        echo -e " ${CYAN}Отменено.${NC}"
    fi
    read -r -p " Нажмите Enter, чтобы продолжить..."
}

reboot_vps_server() {
    warn_if_ssh_over_vpn
    echo -e " Сервер VPS будет полностью перезагружен."
	echo -e " Доступ вернется через 30-60 секунд."
    local confirm
    read -r -p " Выполнить перезагрузку VPS сейчас? (y/N): " confirm
    if [[ "$confirm" =~ ^[yY]$ ]]; then
        ensure_kernel_dkms_sync
        [ -x "$WORKDIR/traffic_flush.sh" ] && "$WORKDIR/traffic_flush.sh" 2>/dev/null || true
        echo -e " Перезагрузка сервера..."
        sleep 2
        reboot
        exit 0
    else
        echo -e " ${CYAN}Перезагрузка отменена.${NC}"
        sleep 1
    fi
}
