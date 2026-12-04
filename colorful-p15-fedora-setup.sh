#!/usr/bin/env bash
# COLORFUL P15 RGB helper for Fedora + optional Noctalia v5 wallpaper sync.
# This installer configures the RGB userspace integration only. It does NOT
# build/install the kernel driver; /sys/class/leds/rgb:kbdlight must exist.
set -Eeuo pipefail

APP_NAME='COLORFUL P15 RGB'
LED='/sys/class/leds/rgb:kbdlight'
HELPER='/usr/local/sbin/colorful-p15-rgb-apply'
STATE_DIR='/etc/colorful-p15-rgb'
DEFAULT_BRIGHTNESS="$STATE_DIR/default-brightness"
SUDOERS_FILE='/etc/sudoers.d/colorful-p15-rgb'
USER_BIN="$HOME/.local/bin"
CLI="$USER_BIN/p15-kbdlight"
CONFIG_HOME="${XDG_CONFIG_HOME:-$HOME/.config}"
CACHE_HOME="${XDG_CACHE_HOME:-$HOME/.cache}"
NOCTALIA_CONFIG_DIR="$CONFIG_HOME/noctalia"
TEMPLATE_DIR="$NOCTALIA_CONFIG_DIR/templates"
TEMPLATE_CONFIG="$NOCTALIA_CONFIG_DIR/colorful-p15-keyboard.toml"
TEMPLATE_INPUT="$TEMPLATE_DIR/colorful-p15-keyboard.txt"
TEMPLATE_OUTPUT="$CACHE_HOME/noctalia/colorful-p15-keyboard-color.txt"

say() { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
warn() { printf '\n\033[1;33mWARNING: %s\033[0m\n' "$*" >&2; }
die() { printf '\nERROR: %s\n' "$*" >&2; exit 1; }

check_user() {
    [[ "$EUID" -ne 0 ]] || die 'Запускай этот файл от обычного пользователя, НЕ через sudo.'
    command -v sudo >/dev/null 2>&1 || die 'Не найден sudo.'
    [[ -r /etc/fedora-release ]] || die 'Этот установщик рассчитан на Fedora.'
}

check_led() {
    [[ -d "$LED" ]] || die "Не найдено $LED. Сначала установи и загрузи рабочий драйвер tuxedo_keyboard с FORCE_TYPE=6."
    [[ -r "$LED/multi_intensity" && -r "$LED/brightness" ]] || die "У $LED отсутствуют RGB-атрибуты multi_intensity/brightness."
}

sudo_prepare() {
    say 'Проверка прав администратора'
    sudo -v
}

backup_if_exists() {
    local file="$1"
    if [[ -e "$file" ]]; then
        local stamp
        stamp="$(date +%Y%m%d-%H%M%S)"
        cp -a -- "$file" "$file.backup.$stamp"
        echo "Сделана резервная копия: $file.backup.$stamp"
    fi
}

install_root_helper() {
    local tmpdir user_name
    tmpdir="$(mktemp -d)"
    user_name="$(id -un)"

    cat > "$tmpdir/colorful-p15-rgb-apply" <<'ROOT_HELPER'
#!/usr/bin/bash
# Narrow, root-owned helper. Reads one validated request from stdin only.
set -Eeuo pipefail
LED='/sys/class/leds/rgb:kbdlight'
STATE_DIR='/etc/colorful-p15-rgb'
DEFAULT_BRIGHTNESS="$STATE_DIR/default-brightness"

fail() { printf 'colorful-p15-rgb-apply: %s\n' "$*" >&2; exit 1; }
[[ "$EUID" -eq 0 ]] || fail 'must run as root'
[[ "$#" -eq 0 ]] || fail 'arguments are not accepted; send a request on stdin'
[[ -d "$LED" ]] || fail "RGB LED is missing: $LED"
IFS= read -r request || fail 'expected one request on stdin'
if IFS= read -r extra; then
    fail 'only one input line is accepted'
fi

case "$request" in
    COLOR\ *)
        hex="${request#COLOR }"
        [[ "$hex" =~ ^[[:xdigit:]]{6}$ ]] || fail 'color must be exactly six hexadecimal digits (RRGGBB)'
        hex="${hex,,}"
        r=$((16#${hex:0:2}))
        g=$((16#${hex:2:2}))
        b=$((16#${hex:4:2}))
        if [[ -w "$LED/trigger" ]]; then
            printf 'none\n' > "$LED/trigger"
        fi
        printf '%d %d %d\n' "$r" "$g" "$b" > "$LED/multi_intensity"
        current="$(<"$LED/brightness")"
        if [[ "$current" =~ ^[0-9]+$ ]] && (( current == 0 )) && [[ -r "$DEFAULT_BRIGHTNESS" ]]; then
            default="$(<"$DEFAULT_BRIGHTNESS")"
            if [[ "$default" =~ ^[0-9]{1,3}$ ]] && (( default > 0 && default <= 255 )); then
                printf '%s\n' "$default" > "$LED/brightness"
            fi
        fi
        ;;
    BRIGHTNESS\ *)
        value="${request#BRIGHTNESS }"
        [[ "$value" =~ ^[0-9]{1,3}$ ]] || fail 'brightness must be an integer from 0 to 255'
        value=$((10#$value))
        (( value <= 255 )) || fail 'brightness must be from 0 to 255'
        [[ -w "$LED/brightness" ]] || fail 'LED brightness attribute is not writable'
        install -d -o root -g root -m 0755 "$STATE_DIR"
        tmp="$(mktemp "$STATE_DIR/.default-brightness.XXXXXX")"
        printf '%s\n' "$value" > "$tmp"
        chmod 0644 "$tmp"
        mv -f -- "$tmp" "$DEFAULT_BRIGHTNESS"
        printf '%s\n' "$value" > "$LED/brightness"
        ;;
    *)
        fail 'accepted requests: COLOR RRGGBB or BRIGHTNESS 0..255'
        ;;
esac
ROOT_HELPER

    cat > "$tmpdir/sudoers" <<EOF_SUDOERS
$user_name ALL=(root) NOPASSWD: $HELPER ""
EOF_SUDOERS

    sudo install -o root -g root -m 0755 "$tmpdir/colorful-p15-rgb-apply" "$HELPER"
    sudo install -d -o root -g root -m 0755 "$STATE_DIR"
    if ! sudo test -f "$DEFAULT_BRIGHTNESS"; then
        printf '255\n' > "$tmpdir/default-brightness"
        sudo install -o root -g root -m 0644 "$tmpdir/default-brightness" "$DEFAULT_BRIGHTNESS"
    fi
    sudo install -o root -g root -m 0440 "$tmpdir/sudoers" "$SUDOERS_FILE"
    if ! sudo visudo -cf "$SUDOERS_FILE" >/dev/null; then
        sudo rm -f "$SUDOERS_FILE"
        rm -rf "$tmpdir"
        die 'Проверка sudoers не прошла; небезопасное правило удалено.'
    fi
    if command -v restorecon >/dev/null 2>&1; then
        sudo restorecon -F "$HELPER" "$SUDOERS_FILE" "$DEFAULT_BRIGHTNESS" 2>/dev/null || true
    fi
    rm -rf "$tmpdir"
}

install_user_cli() {
    mkdir -p "$USER_BIN"
    cat > "$CLI" <<'USER_CLI'
#!/usr/bin/env bash
set -Eeuo pipefail
LED='/sys/class/leds/rgb:kbdlight'
HELPER='/usr/local/sbin/colorful-p15-rgb-apply'
usage() {
    cat <<'HELP'
Управление RGB-клавиатурой COLORFUL P15:
  p15-kbdlight status             показать текущий цвет и яркость
  p15-kbdlight color RRGGBB       установить HEX-цвет (можно с #)
  p15-kbdlight brightness 0..255  установить яркость; 0 выключает подсветку
  p15-kbdlight help               показать эту справку
Примеры:
  p15-kbdlight color A78BFA
  p15-kbdlight brightness 255
HELP
}
command_name="${1:-status}"
case "$command_name" in
    help|-h|--help)
        usage
        ;;
    status)
        [[ -d "$LED" ]] || { echo "LED не найден: $LED" >&2; exit 1; }
        read -r red green blue < "$LED/multi_intensity"
        brightness="$(<"$LED/brightness")"
        max="$(<"$LED/max_brightness")"
        printf 'Цвет: #%02X%02X%02X\nЯркость: %s/%s\n' "$red" "$green" "$blue" "$brightness" "$max"
        ;;
    color)
        [[ "$#" -eq 2 ]] || { usage >&2; exit 2; }
        color="${2#\#}"
        [[ "$color" =~ ^[[:xdigit:]]{6}$ ]] || { echo 'Цвет должен быть в формате RRGGBB, например A78BFA.' >&2; exit 2; }
        printf 'COLOR %s\n' "$color" | sudo -n "$HELPER"
        ;;
    brightness)
        [[ "$#" -eq 2 && "$2" =~ ^[0-9]{1,3}$ ]] || { usage >&2; exit 2; }
        value=$((10#$2))
        (( value <= 255 )) || { echo 'Яркость должна быть от 0 до 255.' >&2; exit 2; }
        printf 'BRIGHTNESS %s\n' "$value" | sudo -n "$HELPER"
        ;;
    *)
        usage >&2
        exit 2
        ;;
esac
USER_CLI
    chmod 0755 "$CLI"
}

remove_legacy_integration() {
    # Clean up the first prototype of this integration, if it was installed.
    rm -f "$NOCTALIA_CONFIG_DIR/keyboard-rgb-sync.toml"
    sudo rm -f /etc/sudoers.d/noctalia-kbdlight /usr/local/bin/noctalia-kbdlight-apply
}

apply_noctalia_templates() {
    if command -v noctalia >/dev/null 2>&1; then
        if noctalia msg templates-apply >/dev/null 2>&1; then
            echo 'Noctalia: шаблоны обновлены.'
        else
            warn 'Noctalia не ответила по IPC. Запусти её и выполни: noctalia msg templates-apply'
        fi
    fi
}

remove_sync_config() {
    rm -f "$TEMPLATE_CONFIG" "$TEMPLATE_INPUT" "$TEMPLATE_OUTPUT" "$NOCTALIA_CONFIG_DIR/keyboard-rgb-sync.toml"
    apply_noctalia_templates
}

install_noctalia_sync() {
    command -v noctalia >/dev/null 2>&1 || die 'Не найдена команда noctalia. Установи/запусти Noctalia v5 или выбери ручной режим.'
    check_led
    sudo_prepare
    install_root_helper
    install_user_cli
    mkdir -p "$TEMPLATE_DIR" "$CACHE_HOME/noctalia"

    backup_if_exists "$TEMPLATE_CONFIG"
    backup_if_exists "$TEMPLATE_INPUT"
    backup_if_exists "$NOCTALIA_CONFIG_DIR/keyboard-rgb-sync.toml"
    cat > "$TEMPLATE_INPUT" <<'TEMPLATE'
{{ colors.primary.default.hex }}
TEMPLATE

    cat > "$TEMPLATE_CONFIG" <<'TOML'
# COLORFUL P15 keyboard follows Noctalia's active palette.
# For wallpaper-derived colors choose Appearance -> Theme -> Palette source -> Wallpaper.
[theme.templates.user.colorful_p15_keyboard]
input_path = "$XDG_CONFIG_HOME/noctalia/templates/colorful-p15-keyboard.txt"
output_path = "$XDG_CACHE_HOME/noctalia/colorful-p15-keyboard-color.txt"
post_hook = "printf 'COLOR %s\\n' '{{ colors.primary.default.hex_stripped }}' | /usr/bin/sudo -n /usr/local/sbin/colorful-p15-rgb-apply"
hook_async = false
requires_path = "/sys/class/leds/rgb:kbdlight"
TOML

    remove_legacy_integration
    apply_noctalia_templates

    say 'Синхронизация с Noctalia установлена'
    cat <<EOF_INFO
Подключён цвет Noctalia: colors.primary.default.
Для цветов, извлечённых из обоев, выбери в Noctalia:
  Settings -> Appearance -> Theme -> Palette source -> Wallpaper

Проверить/применить текущую палитру:
  noctalia msg templates-apply

Ручное управление также доступно:
  $CLI status
  $CLI color A78BFA
  $CLI brightness 255
EOF_INFO
}

install_manual_mode() {
    check_led
    sudo_prepare
    install_root_helper
    install_user_cli
    remove_sync_config
    remove_legacy_integration
    say 'Ручной режим установлен (автоматическая синхронизация Noctalia выключена)'
    cat <<EOF_INFO
Команды:
  $CLI status
  $CLI color A78BFA
  $CLI brightness 255

Для Noctalia автоматическая смена цвета не подключена.
EOF_INFO
}

disable_sync_keep_manual() {
    remove_sync_config
    remove_legacy_integration
    say 'Автосинхронизация Noctalia отключена. Ручное управление оставлено.'
    echo "Команда управления: $CLI"
}

uninstall_all() {
    remove_sync_config
    sudo_prepare
    remove_legacy_integration
    sudo rm -f "$SUDOERS_FILE" "$HELPER"
    sudo rm -rf "$STATE_DIR"
    rm -f "$CLI"
    say 'Компоненты COLORFUL P15 RGB удалены'
    echo 'Драйвер tuxedo_keyboard/DKMS не затронут.'
    echo 'Резервные копии пользовательских конфигов (если создавались) оставлены рядом с исходными файлами.'
}

show_menu() {
    while true; do
        printf '\n\033[1;35m%s — установщик для Fedora\033[0m\n' "$APP_NAME"
        printf 'RGB LED: %s\n' "$([[ -d "$LED" ]] && echo 'найден' || echo 'НЕ найден — сначала нужен драйвер')"
        printf '\n'
        printf '  1) Включить автосмену цвета вместе с обоями Noctalia v5\n'
        printf '  2) Установить только ручное управление (без Noctalia)\n'
        printf '  3) Отключить автосинхронизацию, оставить ручное управление\n'
        printf '  4) Полностью удалить эту интеграцию и CLI\n'
        printf '  0) Выход\n\n'
        read -r -p 'Выбери действие [1-4, 0]: ' choice
        case "$choice" in
            1) install_noctalia_sync ;;
            2) install_manual_mode ;;
            3) disable_sync_keep_manual ;;
            4) uninstall_all ;;
            0) exit 0 ;;
            *) echo 'Неизвестный пункт меню.' ;;
        esac
    done
}

usage() {
    cat <<'HELP'
COLORFUL P15 Fedora setup

Запусти от обычного пользователя:
  bash colorful-p15-fedora-setup.sh

Скрипт настраивает RGB-пользовательские инструменты и, по выбору, Noctalia v5.
Он НЕ устанавливает kernel/DKMS-драйвер. Перед запуском должен существовать:
  /sys/class/leds/rgb:kbdlight

Пункты меню:
  1 - Noctalia wallpaper sync
  2 - ручное управление без Noctalia
  3 - отключить только wallpaper sync
  4 - удалить утилиту и интеграцию
HELP
}

main() {
    check_user
    case "${1:-}" in
        --help|-h) usage; exit 0 ;;
        --noctalia) install_noctalia_sync; exit 0 ;;
        --manual) install_manual_mode; exit 0 ;;
        --disable-sync) disable_sync_keep_manual; exit 0 ;;
        --uninstall) uninstall_all; exit 0 ;;
        '') show_menu ;;
        *) usage >&2; exit 2 ;;
    esac
}

main "$@"
