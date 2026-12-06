# Angum — AmneziaWG 3.1 / NaiveProxy / OpenFlux / Sing-box Manager

Модульный менеджер self-hosted VPN-инфраструктуры для **Ubuntu** с поддержкой AmneziaWG 3.1, NaiveProxy (HTTP/2 TCP:443 + уникализируемая Nginx-заглушка), OpenFlux (резерв под белые списки), центрального маршрутизатора Sing-box (пулы Основной / Сайты: WARP, Opera, Psiphon, WG1/WG2), единых подписок с SVG QR-кодами, квот трафика и базового SSH-харденинга VPS.

## Быстрая установка на VPS

```bash
curl -fsSL https://raw.githubusercontent.com/Cloudsvin/angum/main/install.sh | sudo bash
angum
```

## Обновление и откат

* Из интерактивного меню: **Обслуживание сервера → Обновление компонентов → п. 2 (Обновить Angum)**
* Из командной строки:
  ```bash
  angum --check-update     # проверить наличие нового релиза
  angum --self-update      # обновить Angum и встроенную заглушку
  angum --rollback         # мгновенный откат на предыдущую версию
  ```

Пользовательские данные (`/opt/angum`, `/etc/amnezia/amneziawg`, `/etc/angum-naive`, `/var/lib/angum-*`) хранятся отдельно от кода (`/usr/local/lib/angum/releases/`) и не затрагиваются при обновлении.

## Структура проекта

* `angum.sh` — точка входа, загрузка модулей, блокировка, CLI и главное меню.
* `lib/` — 10 логических модулей (`core.sh`, `vps.sh`, `awg.sh`, `naive.sh`, `openflux.sh`, `routing.sh`, `clients.sh`, `ops.sh`, `api.sh`, `bot.sh`).
* `py/` — Python-модули (`vpn_gen.py`, `decoy_personalize.py`, `tg_bot.py`).
* `decoy/` — встроенный шаблон сайта-заглушки (автоматически уникализируется под домен при установке NaiveProxy).
* `install.sh` — однострочный установщик на VPS.
* `scripts/` — `preflight-check.sh` и `build-release.sh`.
* `tests/` — автотесты BATS.

## JSON API для Telegram-бота

Модуль `lib/api.sh` предоставляет неинтерактивный JSON-интерфейс для управления сервером из Telegram-бота или скриптов автоматизации:

```bash
angum api status
angum api clients
angum api client-info <name>
angum api client-create <name> [--limit-gb 100] [--expire +30d] [--tg-id 123456] [--note "iPhone"]
angum api client-pause <name>
angum api client-unpause <name>
angum api client-quota <name> <limit_gb>
angum api client-expire <name> <YYYY-MM-DD|+30d|0>
angum api client-set-meta <name> <tg_id|note> <value>
angum api client-rotate-sub <name>
angum api client-delete <name>
angum api routing-status
angum api routing-set <main_pool> [sites_pool]
angum api backup [full|net|clients]
angum api restart [all|awg|naive|singbox|openflux]
```

События автопаузы (квота/истечение срока), сброса квот и обновления Angum пишутся в `/run/angum-events.jsonl` и при наличии исполняемого `/opt/angum/bot_hook.sh` передаются в него в формате JSON.

## Telegram-бот управления (без внешних зависимостей)

Установка и настройка запускаются из меню **Обслуживание сервера → п. 7 (Telegram-бот управления)** или командой `angum --bot`:

* **Авто-привязка Владельца (Owner):** при установке скрипт запрашивает токен от `@BotFather`, генерирует одноразовую ссылку/код и ждёт ваше обращение в Telegram — после нажатия **Start** ваш Telegram ID записывается автоматически с правами Владельца.
* **Несколько администраторов:** поддерживается роль Владельца (`owner_id`) и неограниченное число администраторов (`admins`). Добавлять новых админов можно одноразовой invite-ссылкой прямо из бота (**👑 Админы → ➕ Пригласить админа**), через ожидание сообщения в консоли или по числовому ID.
* **Личный кабинет клиента:** привязанный по одноразовой ссылке пользователь видит в боте только свой профиль, квоту, QR-коды и ссылки.
* **Push-уведомления:** автоматические алерты админам и клиентам через `/opt/angum/bot_hook.sh` при исчерпании квоты, истечении срока, сбросе квот и обновлении Angum.
