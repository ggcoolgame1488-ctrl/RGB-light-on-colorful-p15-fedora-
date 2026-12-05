#!/usr/bin/env bash
# COLORFUL P15 24 Fedora setup
# Installs the tested TUXEDO DKMS base + COLORFUL LED patch, GTK4 GUI, RGB CLI,
# and optional Noctalia v5 wallpaper-palette synchronization.
#
# Driver source: https://gitlab.com/tuxedocomputers/development/packages/tuxedo-drivers
# P15 2024 reference project: https://github.com/FuHao0119/colorful-laptop-clevo-keyboard
# Noctalia templates: https://docs.noctalia.dev/noctalia/theming/templates/
#
# Run as the desktop user, NOT with sudo.
set -Eeuo pipefail

APP_NAME='COLORFUL P15 Fedora Setup v3 (GUI)'
DRIVER_REF='v4.25.2_rc'
DRIVER_COMMIT_PREFIX='07a681fc'
DRIVER_REPO='https://gitlab.com/tuxedocomputers/development/packages/tuxedo-drivers.git'
DKMS_MODULE='tuxedo-drivers'
LED='/sys/class/leds/rgb:kbdlight'
HELPER='/usr/local/sbin/colorful-p15-rgb-apply'
RESTORE='/usr/local/sbin/colorful-p15-rgb-restore'
STATE_DIR='/var/lib/colorful-p15-rgb'
DEFAULT_BRIGHTNESS="$STATE_DIR/default-brightness"
LAST_COLOR="$STATE_DIR/last-color"
SUDOERS_FILE='/etc/sudoers.d/colorful-p15-rgb'
RESTORE_UNIT='/etc/systemd/system/colorful-p15-rgb-restore.service'
USER_BIN="${HOME}/.local/bin"
CLI="$USER_BIN/p15-kbdlight"
CONFIG_HOME="${XDG_CONFIG_HOME:-$HOME/.config}"
CACHE_HOME="${XDG_CACHE_HOME:-$HOME/.cache}"
NOCTALIA_DIR="$CONFIG_HOME/noctalia"
NOCTALIA_TEMPLATE_DIR="$NOCTALIA_DIR/templates"
NOCTALIA_TEMPLATE_CONFIG="$NOCTALIA_DIR/colorful-p15-keyboard.toml"
NOCTALIA_TEMPLATE_INPUT="$NOCTALIA_TEMPLATE_DIR/colorful-p15-keyboard.txt"
NOCTALIA_TEMPLATE_OUTPUT="$CACHE_HOME/noctalia/colorful-p15-keyboard-color.txt"

c_info='\033[1;36m'; c_ok='\033[1;32m'; c_warn='\033[1;33m'; c_err='\033[1;31m'; c_off='\033[0m'
info() { printf "\n%b==> %s%b\n" "$c_info" "$*" "$c_off"; }
ok()   { printf "%b[OK]%b %s\n" "$c_ok" "$c_off" "$*"; }
warn() { printf "%b[!] %s%b\n" "$c_warn" "$*" "$c_off" >&2; }
die()  { printf "%b[ERROR] %s%b\n" "$c_err" "$*" "$c_off" >&2; exit 1; }

require_user_session() {
    [[ "$EUID" -ne 0 ]] || die 'Не запускай установщик через sudo. Запусти от обычного пользователя.'
    [[ -r /etc/fedora-release ]] || die 'Этот установщик предназначен для Fedora.'
    [[ "$(uname -m)" == x86_64 ]] || die 'Поддерживается только x86_64.'
    command -v sudo >/dev/null 2>&1 || die 'Не найден sudo. Установи sudo и повтори запуск.'
}

sudo_ready() {
    info 'Проверка прав администратора'
    sudo -v
}

read_dmi() {
    DMI_VENDOR="$(cat /sys/class/dmi/id/sys_vendor 2>/dev/null || true)"
    DMI_PRODUCT="$(cat /sys/class/dmi/id/product_name 2>/dev/null || true)"
    DMI_BOARD_VENDOR="$(cat /sys/class/dmi/id/board_vendor 2>/dev/null || true)"
    DMI_BOARD="$(cat /sys/class/dmi/id/board_name 2>/dev/null || true)"
}

is_supported_p15_24() {
    read_dmi
    [[ "${DMI_VENDOR^^}" == 'COLORFUL' && "${DMI_PRODUCT^^}" == 'P15 24' && \
       "${DMI_BOARD_VENDOR^^}" == 'COLORFUL' && "${DMI_BOARD^^}" == 'P15 24' ]]
}

show_hardware() {
    read_dmi
    printf 'Модель: %s / %s\n' "${DMI_VENDOR:-unknown}" "${DMI_PRODUCT:-unknown}"
    printf 'Плата:  %s / %s\n' "${DMI_BOARD_VENDOR:-unknown}" "${DMI_BOARD:-unknown}"
    printf 'Ядро:   %s\n' "$(uname -r)"
    printf 'LED:    %s\n' "$([[ -d "$LED" ]] && echo 'rgb:kbdlight найден' || echo 'не найден')"
}

require_led() {
    [[ -d "$LED" && -r "$LED/multi_intensity" && -r "$LED/brightness" ]] || \
        die "Не найден рабочий RGB LED $LED. Сначала установи драйвер (пункт 2) или проверь его загрузку."
}

backup_file() {
    local src="$1"; [[ -e "$src" ]] || return 0
    local backup="${src}.colorful-p15-backup-$(date +%Y%m%d-%H%M%S)"
    cp -a -- "$src" "$backup"
    echo "Резервная копия: $backup"
}

install_driver() {
    if ! is_supported_p15_24; then
        cat >&2 <<EOF
Этот вариант драйвера настроен и проверен для:
  DMI: COLORFUL / P15 24
  Board: COLORFUL / P15 24

Обнаружено:
  DMI: ${DMI_VENDOR:-unknown} / ${DMI_PRODUCT:-unknown}
  Board: ${DMI_BOARD_VENDOR:-unknown} / ${DMI_BOARD:-unknown}

Из-за взаимодействия драйвера с EC/ACPI этот установщик не будет
принудительно выставлять тип клавиатуры на неизвестном ноутбуке.
Пользовательскую RGB-часть можно поставить отдельно, если LED-интерфейс
уже создан совместимым драйвером.
EOF
        return 1
    fi

    sudo_ready
    local tempdir
    tempdir="$(mktemp -d -t colorful-p15-setup.XXXXXX)"
    chmod 0755 "$tempdir"
    cat > "$tempdir/install-driver-root.sh" <<'ROOT_DRIVER'
#!/usr/bin/env bash
set -Eeuo pipefail

REF='v4.25.2_rc'
EXPECTED_COMMIT='07a681fc'
REPO='https://gitlab.com/tuxedocomputers/development/packages/tuxedo-drivers.git'
MODULE='tuxedo-drivers'
KVER="$(uname -r)"
STATE='/var/lib/colorful-p15-rgb'
BACKUP_DIR="$STATE/driver-config-backups"

log() { printf '\n==> %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die 'Этот внутренний установщик должен запускаться через sudo.'
[[ -r /etc/fedora-release ]] || die 'Обнаружена не Fedora.'
[[ "$(uname -m)" == x86_64 ]] || die 'Поддерживается только x86_64.'
[[ "$(cat /sys/class/dmi/id/sys_vendor 2>/dev/null || true)" == 'COLORFUL' ]] || die 'Неизвестный производитель ноутбука.'
[[ "$(cat /sys/class/dmi/id/product_name 2>/dev/null || true)" == 'P15 24' ]] || die 'Эта версия драйвера рассчитана на COLORFUL P15 24.'
[[ "$(cat /sys/class/dmi/id/board_vendor 2>/dev/null || true)" == 'COLORFUL' ]] || die 'Неизвестный производитель платы.'
[[ "$(cat /sys/class/dmi/id/board_name 2>/dev/null || true)" == 'P15 24' ]] || die 'Неизвестная системная плата.'

log "Установка зависимостей для ядра $KVER"
dnf install -y gcc make git dkms elfutils-libelf-devel "kernel-devel-$KVER" mokutil
[[ -d "/usr/src/kernels/$KVER" ]] || die "Нет /usr/src/kernels/$KVER. Установи kernel-devel для запущенного ядра."

WORK="$(mktemp -d -t colorful-p15-driver.XXXXXX)"
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT

log "Загрузка официального TUXEDO Drivers $REF"
git clone -q --depth 1 --branch "$REF" "$REPO" "$WORK/src" || die 'Не удалось скачать исходники TUXEDO. Проверь подключение к интернету и повтори.'
COMMIT="$(git -C "$WORK/src" rev-parse HEAD)"
[[ "$COMMIT" == "$EXPECTED_COMMIT"* ]] || die "Тег $REF указывает на неожиданный коммит $COMMIT (ожидался $EXPECTED_COMMIT...). Остановлено для защиты от незаметного изменения исходников."

# COLORFUL LED patch for the tested P15 24. Derived from the TUXEDO
# Clevo keyboard driver; keeps a force-type parameter, and names the RGB LED
# rgb:kbdlight so the userspace integration has a stable sysfs path.
cat > "$WORK/colorful-p15.patch" <<'PATCH'
diff --git a/src/clevo_leds.h b/src/clevo_leds.h
index d2c11fd..4e60a68 100644
--- a/src/clevo_leds.h
+++ b/src/clevo_leds.h
@@ -71,6 +71,14 @@ static bool dmi_string_in(enum dmi_field f, const char *str);
 static enum clevo_kb_backlight_types clevo_kb_backlight_type = CLEVO_KB_BACKLIGHT_TYPE_NONE;
 static bool leds_initialized = false;
 
+// Experimental override for keyboards whose GET_SPECS type byte is not recognized
+// (e.g. COLORFUL P15 23 reports 0x26; P15 24 must be probed separately). -1 = auto-detect (default).
+// 1=fixed color, 2=3-zone RGB, 6=1-zone RGB. Per-key RGB is not exposed by this driver version.
+static int force_clevo_kb_backlight_type = -1;
+module_param(force_clevo_kb_backlight_type, int, 0644);
+MODULE_PARM_DESC(force_clevo_kb_backlight_type,
+	"Override detected Clevo keyboard backlight type (-1=auto, 1=fixed, 2=3-zone RGB, 6=1-zone RGB)");
+
 /**
  * Color scaling quirk list
  */
@@ -197,7 +205,7 @@ static void clevo_leds_set_brightness_mc(struct led_classdev *led_cdev, enum led
 }
 
 static struct led_classdev clevo_led_cdev = {
-	.name = "white:" LED_FUNCTION_KBD_BACKLIGHT,
+	.name = "white:kbdlight", // renamed from kbd_backlight so GNOME/upower/systemd don't hijack it
 	.max_brightness = CLEVO_KBD_BRIGHTNESS_WHITE_MAX,
 	.brightness_set = &clevo_leds_set_brightness,
 	.brightness = CLEVO_KBD_BRIGHTNESS_WHITE_DEFAULT,
@@ -269,7 +277,7 @@ static struct mc_subled clevo_mcled_cdevs_subleds[3][3] = {
 
 static struct led_classdev_mc clevo_mcled_cdevs[3] = {
 	{
-		.led_cdev.name = "rgb:" LED_FUNCTION_KBD_BACKLIGHT,
+		.led_cdev.name = "rgb:kbdlight", // renamed from kbd_backlight so GNOME/upower/systemd don't hijack it
 		.led_cdev.max_brightness = CLEVO_KBD_BRIGHTNESS_MAX,
 		.led_cdev.brightness_set = &clevo_leds_set_brightness_mc,
 		.led_cdev.brightness = CLEVO_KBD_BRIGHTNESS_DEFAULT,
@@ -277,7 +285,7 @@ static struct mc_subled clevo_mcled_cdevs_subleds[3][3] = {
 		.subled_info = clevo_mcled_cdevs_subleds[0]
 	},
 	{
-		.led_cdev.name = "rgb:" LED_FUNCTION_KBD_BACKLIGHT,
+		.led_cdev.name = "rgb:kbdlight", // renamed from kbd_backlight so GNOME/upower/systemd don't hijack it
 		.led_cdev.max_brightness = CLEVO_KBD_BRIGHTNESS_MAX,
 		.led_cdev.brightness_set = &clevo_leds_set_brightness_mc,
 		.led_cdev.brightness = CLEVO_KBD_BRIGHTNESS_DEFAULT,
@@ -285,7 +293,7 @@ static struct mc_subled clevo_mcled_cdevs_subleds[3][3] = {
 		.subled_info = clevo_mcled_cdevs_subleds[1]
 	},
 	{
-		.led_cdev.name = "rgb:" LED_FUNCTION_KBD_BACKLIGHT,
+		.led_cdev.name = "rgb:kbdlight", // renamed from kbd_backlight so GNOME/upower/systemd don't hijack it
 		.led_cdev.max_brightness = CLEVO_KBD_BRIGHTNESS_MAX,
 		.led_cdev.brightness_set = &clevo_leds_set_brightness_mc,
 		.led_cdev.brightness = CLEVO_KBD_BRIGHTNESS_DEFAULT,
@@ -361,6 +369,12 @@ int clevo_leds_init(struct platform_device *dev)
 			pr_notice("CLEVO_CMD_GET_BIOS_FEATURES_1 does not exist on this device or failed\n");
 		}
 	}
+	if (force_clevo_kb_backlight_type >= 0) {
+		pr_notice("Overriding detected keyboard backlight type 0x%02x with forced 0x%02x\n",
+			  clevo_kb_backlight_type, force_clevo_kb_backlight_type);
+		clevo_kb_backlight_type = force_clevo_kb_backlight_type;
+	}
+
 	pr_debug("Keyboard backlight type: 0x%02x\n", clevo_kb_backlight_type);
 
 	// detection of N14xWUs white keyboard backlight with five steps fails
PATCH

log 'Проверка и применение COLORFUL-патча'
git -C "$WORK/src" apply --check "$WORK/colorful-p15.patch" || die 'Патч не подходит к закреплённому исходнику TUXEDO; установка остановлена.'
git -C "$WORK/src" apply "$WORK/colorful-p15.patch"

if grep -Eq 'struct[[:space:]]+acpi_driver[[:space:]]+[[:alnum:]_]+[[:space:]]*=' "$WORK/src/src/clevo_acpi.c"; then
    die 'Исходник использует несовместимый старый ACPI API. DKMS не установлен.'
fi
grep -q 'module_platform_driver(clevo_platform_driver)' "$WORK/src/src/clevo_acpi.c" || die 'В исходнике не найден Linux 7.3 platform-driver API.'

VER="$(sed -nE 's/^[[:space:]]*-[[:space:]]*version:[[:space:]]*"?([^"[:space:]]+)"?.*/\1/p' "$WORK/src/package.yml" | head -n 1)"
[[ "$VER" == '4.25.2' ]] || die "Ожидалась версия DKMS 4.25.2, обнаружено '${VER:-empty}'."

log "Проверочная сборка модулей для $KVER"
(
    cd "$WORK/src"
    make -j"$(nproc)"
)
mapfile -t MODULE_FILES < <(cd "$WORK/src" && find src -type f -name '*.ko' -print | sort)
((${#MODULE_FILES[@]} > 0)) || die 'Сборка не создала ни одного .ko файла.'

{
    printf 'PACKAGE_NAME="%s"\n' "$MODULE"
    printf 'PACKAGE_VERSION="%s"\n' "$VER"
    printf 'AUTOINSTALL="yes"\n\n'
    i=0
    for ko in "${MODULE_FILES[@]}"; do
        printf 'BUILT_MODULE_NAME[%d]="%s"\n' "$i" "$(basename "$ko" .ko)"
        printf 'BUILT_MODULE_LOCATION[%d]="%s/"\n' "$i" "$(dirname "$ko")"
        printf 'DEST_MODULE_LOCATION[%d]="/updates"\n\n' "$i"
        i=$((i + 1))
    done
} > "$WORK/src/dkms.conf"

(
    cd "$WORK/src"
    make clean
)

log 'Регистрация patched-драйвера в DKMS'
install -d -m 0755 "$STATE" "$BACKUP_DIR"
for path in /etc/modprobe.d/tuxedo-kbd.conf /etc/modules-load.d/tuxedo-kbd.conf; do
    name="$(basename "$path")"
    if [[ -e "$path" && ! -e "$BACKUP_DIR/$name.original" ]]; then
        cp -a "$path" "$BACKUP_DIR/$name.original"
    fi
done

dkms remove -m "$MODULE" -v "$VER" --all >/dev/null 2>&1 || true
rm -rf "/usr/src/${MODULE}-${VER}"
install -d -m 0755 "/usr/src/${MODULE}-${VER}"
cp -a "$WORK/src/." "/usr/src/${MODULE}-${VER}/"
dkms add -m "$MODULE" -v "$VER"
dkms install -m "$MODULE" -v "$VER" -k "$KVER" --force
depmod -a "$KVER"
printf '%s\n' "$VER" > "$STATE/dkms-version"
chmod 0644 "$STATE/dkms-version"

log 'Настройка COLORFUL P15 24: 1-zone RGB (тип 0x06)'
printf 'options tuxedo_keyboard force_clevo_kb_backlight_type=6\n' > /etc/modprobe.d/tuxedo-kbd.conf
cat > /etc/modules-load.d/tuxedo-kbd.conf <<'MODULES'
tuxedo_keyboard
clevo_acpi
clevo_wmi
MODULES

# Reload in the same order used by the manually verified P15 24 setup.
modprobe -r tuxedo_io clevo_wmi clevo_acpi uniwill_wmi tuxedo_keyboard 2>/dev/null || true
modprobe tuxedo_keyboard force_clevo_kb_backlight_type=6 || die 'Не удалось загрузить tuxedo_keyboard с типом 0x06. См. journalctl -k.'
modprobe clevo_acpi 2>/dev/null || true
modprobe clevo_wmi 2>/dev/null || true
sleep 1

if [[ -d /sys/class/leds/rgb:kbdlight && -w /sys/class/leds/rgb:kbdlight/brightness ]]; then
    printf 'LED интерфейс успешно зарегистрирован: /sys/class/leds/rgb:kbdlight\n'
else
    echo 'DKMS установлен, но RGB LED не появился.' >&2
    echo 'Журнал ядра:' >&2
    journalctl -k -b --no-pager | grep -Ei 'tuxedo|clevo|keyboard backlight|GET_SPECS|interface' | tail -n 80 >&2 || true
    die 'Не удалось подтвердить создание RGB-интерфейса. Не продолжай с пользовательской интеграцией.'
fi

if command -v mokutil >/dev/null 2>&1 && mokutil --sb-state 2>/dev/null | grep -qi enabled; then
    echo 'ВНИМАНИЕ: Secure Boot включён. Для DKMS-модулей может потребоваться подписание и MOK.' >&2
fi

log 'DKMS установлен'
dkms status "$MODULE" || true
modinfo -n tuxedo_keyboard || true
ROOT_DRIVER
    chmod 0755 "$tempdir/install-driver-root.sh"

    if ! sudo bash "$tempdir/install-driver-root.sh"; then
        rm -rf "$tempdir"
        die 'Установка драйвера завершилась ошибкой. Смотри сообщения выше; Noctalia/RGB userspace не устанавливались.'
    fi
    rm -rf "$tempdir"
    ok 'Драйвер установлен и LED-интерфейс создан.'
}

install_root_rgb_tools() {
    sudo_ready
    local tmpdir user_name
    tmpdir="$(mktemp -d -t colorful-p15-rgb-tools.XXXXXX)"
    user_name="$(id -un)"

    cat > "$tmpdir/colorful-p15-rgb-apply" <<'ROOT_HELPER'
#!/usr/bin/bash
# Narrow privileged helper: one validated RGB/brightness request on stdin.
set -Eeuo pipefail
LED='/sys/class/leds/rgb:kbdlight'
STATE='/var/lib/colorful-p15-rgb'
DEFAULT_BRIGHTNESS="$STATE/default-brightness"
LAST_COLOR="$STATE/last-color"
fail() { printf 'colorful-p15-rgb-apply: %s\n' "$*" >&2; exit 1; }
[[ $EUID -eq 0 ]] || fail 'must run as root'
[[ $# -eq 0 ]] || fail 'arguments are not accepted; use stdin'
[[ -d "$LED" ]] || fail "RGB LED is missing: $LED"
IFS= read -r request || fail 'expected one request line'
if IFS= read -r extra; then fail 'only one input line is accepted'; fi
case "$request" in
    COLOR\ *)
        hex="${request#COLOR }"
        [[ "$hex" =~ ^[[:xdigit:]]{6}$ ]] || fail 'color must be RRGGBB'
        hex="${hex,,}"
        r=$((16#${hex:0:2})); g=$((16#${hex:2:2})); b=$((16#${hex:4:2}))
        printf 'none\n' > "$LED/trigger" 2>/dev/null || true
        printf '%d %d %d\n' "$r" "$g" "$b" > "$LED/multi_intensity"
        install -d -o root -g root -m 0755 "$STATE"
        printf '%s\n' "$hex" > "$LAST_COLOR"
        chmod 0644 "$LAST_COLOR"
        if [[ -r "$DEFAULT_BRIGHTNESS" ]]; then
            saved="$(<"$DEFAULT_BRIGHTNESS")"
            current="$(<"$LED/brightness")"
            if [[ "$saved" =~ ^[0-9]{1,3}$ && "$current" =~ ^[0-9]+$ ]] && (( saved > 0 && current == 0 )); then
                printf '%s\n' "$saved" > "$LED/brightness"
            fi
        fi
        ;;
    BRIGHTNESS\ *)
        value="${request#BRIGHTNESS }"
        [[ "$value" =~ ^[0-9]{1,3}$ ]] || fail 'brightness must be 0..255'
        value=$((10#$value)); (( value <= 255 )) || fail 'brightness must be 0..255'
        printf '%s\n' "$value" > "$LED/brightness"
        install -d -o root -g root -m 0755 "$STATE"
        tmp="$(mktemp "$STATE/.brightness.XXXXXX")"
        printf '%s\n' "$value" > "$tmp"
        chmod 0644 "$tmp"
        mv -f -- "$tmp" "$DEFAULT_BRIGHTNESS"
        ;;
    *) fail 'accepted requests: COLOR RRGGBB or BRIGHTNESS 0..255' ;;
esac
ROOT_HELPER

    cat > "$tmpdir/colorful-p15-rgb-restore" <<'ROOT_RESTORE'
#!/usr/bin/bash
set -Eeuo pipefail
LED='/sys/class/leds/rgb:kbdlight'
STATE='/var/lib/colorful-p15-rgb'
for _ in {1..40}; do
    [[ -w "$LED/brightness" && -w "$LED/multi_intensity" ]] && break
    sleep 0.25
done
[[ -w "$LED/brightness" && -w "$LED/multi_intensity" ]] || exit 0
if [[ -r "$STATE/last-color" ]]; then
    hex="$(<"$STATE/last-color")"
    if [[ "$hex" =~ ^[[:xdigit:]]{6}$ ]]; then
        r=$((16#${hex:0:2})); g=$((16#${hex:2:2})); b=$((16#${hex:4:2}))
        printf '%d %d %d\n' "$r" "$g" "$b" > "$LED/multi_intensity"
    fi
fi
if [[ -r "$STATE/default-brightness" ]]; then
    value="$(<"$STATE/default-brightness")"
    [[ "$value" =~ ^[0-9]{1,3}$ ]] && (( value <= 255 )) && printf '%s\n' "$value" > "$LED/brightness"
fi
ROOT_RESTORE

    cat > "$tmpdir/sudoers" <<EOF_SUDOERS
$user_name ALL=(root) NOPASSWD: $HELPER ""
EOF_SUDOERS

    sudo install -d -o root -g root -m 0755 "$STATE_DIR"
    if ! sudo test -f "$DEFAULT_BRIGHTNESS"; then
        printf '255\n' > "$tmpdir/default-brightness"
        sudo install -o root -g root -m 0644 "$tmpdir/default-brightness" "$DEFAULT_BRIGHTNESS"
    fi
    sudo install -o root -g root -m 0755 "$tmpdir/colorful-p15-rgb-apply" "$HELPER"
    sudo install -o root -g root -m 0755 "$tmpdir/colorful-p15-rgb-restore" "$RESTORE"
    sudo install -o root -g root -m 0440 "$tmpdir/sudoers" "$SUDOERS_FILE"

    if ! sudo visudo -cf "$SUDOERS_FILE" >/dev/null; then
        sudo rm -f "$SUDOERS_FILE"
        rm -rf "$tmpdir"
        die 'Проверка sudoers не прошла; небезопасное правило удалено.'
    fi

    sudo tee "$RESTORE_UNIT" >/dev/null <<EOF_UNIT
[Unit]
Description=Restore COLORFUL P15 keyboard RGB state
After=systemd-modules-load.service
Wants=systemd-modules-load.service

[Service]
Type=oneshot
ExecStart=$RESTORE

[Install]
WantedBy=multi-user.target
EOF_UNIT
    sudo systemctl daemon-reload
    sudo systemctl enable colorful-p15-rgb-restore.service >/dev/null
    sudo systemctl start colorful-p15-rgb-restore.service || true

    if command -v restorecon >/dev/null 2>&1; then
        sudo restorecon -F "$HELPER" "$RESTORE" "$SUDOERS_FILE" "$RESTORE_UNIT" "$DEFAULT_BRIGHTNESS" 2>/dev/null || true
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
  p15-kbdlight status             показать цвет и яркость
  p15-kbdlight color RRGGBB       установить HEX-цвет (можно с #)
  p15-kbdlight brightness 0..255  яркость; 0 выключает подсветку
  p15-kbdlight help               показать справку
Примеры:
  p15-kbdlight color A78BFA
  p15-kbdlight brightness 255
HELP
}
cmd="${1:-status}"
case "$cmd" in
    help|-h|--help) usage ;;
    status)
        [[ -d "$LED" ]] || { echo "RGB LED не найден: $LED" >&2; exit 1; }
        read -r r g b < "$LED/multi_intensity"
        printf 'Цвет: #%02X%02X%02X\nЯркость: %s/%s\n' "$r" "$g" "$b" "$(<"$LED/brightness")" "$(<"$LED/max_brightness")"
        ;;
    color)
        [[ $# -eq 2 ]] || { usage >&2; exit 2; }
        hex="${2#\#}"
        [[ "$hex" =~ ^[[:xdigit:]]{6}$ ]] || { echo 'Ожидается HEX RRGGBB, например A78BFA.' >&2; exit 2; }
        printf 'COLOR %s\n' "$hex" | sudo -n "$HELPER"
        ;;
    brightness)
        [[ $# -eq 2 && "$2" =~ ^[0-9]{1,3}$ ]] || { usage >&2; exit 2; }
        value=$((10#$2)); (( value <= 255 )) || { echo 'Яркость должна быть от 0 до 255.' >&2; exit 2; }
        printf 'BRIGHTNESS %s\n' "$value" | sudo -n "$HELPER"
        ;;
    *) usage >&2; exit 2 ;;
esac
USER_CLI
    chmod 0755 "$CLI"
    case ":$PATH:" in *":$USER_BIN:"*) ;; *) warn "$USER_BIN не находится в PATH. Добавь export PATH=\"\$HOME/.local/bin:\$PATH\" в ~/.bashrc или ~/.zshrc." ;; esac
}

install_gui() {
    require_led
    info 'Установка графического интерфейса GTK4'
    sudo_ready
    sudo dnf install -y gtk4 python3-gobject
    install_root_rgb_tools
    install_user_cli

    cat > "$USER_BIN/p15-kbdlight-gui" <<'PYGUI'
#!/usr/bin/python3
import os
import re
import shutil
import subprocess
import sys
from datetime import datetime
from pathlib import Path

import gi
gi.require_version("Gtk", "4.0")
from gi.repository import Gtk, GLib, Gdk

LED = Path("/sys/class/leds/rgb:kbdlight")
CLI = Path.home() / ".local/bin/p15-kbdlight"
HELPER = Path("/usr/local/sbin/colorful-p15-rgb-apply")
CONFIG_HOME = Path(os.environ.get("XDG_CONFIG_HOME", Path.home() / ".config"))
CACHE_HOME = Path(os.environ.get("XDG_CACHE_HOME", Path.home() / ".cache"))
NOCTALIA_DIR = CONFIG_HOME / "noctalia"
TEMPLATE_DIR = NOCTALIA_DIR / "templates"
TEMPLATE_CONFIG = NOCTALIA_DIR / "colorful-p15-keyboard.toml"
TEMPLATE_INPUT = TEMPLATE_DIR / "colorful-p15-keyboard.txt"
TEMPLATE_OUTPUT = CACHE_HOME / "noctalia/colorful-p15-keyboard-color.txt"

TEMPLATE_TEXT = "{{ colors.primary.default.hex_stripped }}\n"
TEMPLATE_TOML = '''# COLORFUL P15: keyboard follows Noctalia's active Material palette.
# Set Palette source to Wallpaper in Noctalia settings to follow wallpaper colors.
[theme.templates.user.colorful_p15_keyboard]
input_path = "$XDG_CONFIG_HOME/noctalia/templates/colorful-p15-keyboard.txt"
output_path = "$XDG_CACHE_HOME/noctalia/colorful-p15-keyboard-color.txt"
post_hook = "/usr/bin/printf 'COLOR %s\\n' '{{ colors.primary.default.hex_stripped }}' | /usr/bin/sudo -n /usr/local/sbin/colorful-p15-rgb-apply"
hook_async = false
requires_path = "/sys/class/leds/rgb:kbdlight"
'''


def run_command(args):
    return subprocess.run(args, text=True, capture_output=True, timeout=20)


def backup_if_needed(path):
    if path.exists():
        stamp = datetime.now().strftime("%Y%m%d-%H%M%S")
        backup = path.with_name(path.name + ".colorful-p15-backup-" + stamp)
        shutil.copy2(path, backup)


def enable_noctalia_sync():
    if shutil.which("noctalia") is None:
        raise RuntimeError("Команда noctalia не найдена. Установи и запусти Noctalia v5.")
    if not HELPER.exists():
        raise RuntimeError("RGB helper не установлен. Сначала установи RGB-компоненты через установщик.")
    TEMPLATE_DIR.mkdir(parents=True, exist_ok=True)
    (CACHE_HOME / "noctalia").mkdir(parents=True, exist_ok=True)
    if TEMPLATE_CONFIG.exists() and TEMPLATE_CONFIG.read_text(encoding="utf-8") != TEMPLATE_TOML:
        backup_if_needed(TEMPLATE_CONFIG)
    if TEMPLATE_INPUT.exists() and TEMPLATE_INPUT.read_text(encoding="utf-8") != TEMPLATE_TEXT:
        backup_if_needed(TEMPLATE_INPUT)
    TEMPLATE_INPUT.write_text(TEMPLATE_TEXT, encoding="utf-8")
    TEMPLATE_CONFIG.write_text(TEMPLATE_TOML, encoding="utf-8")
    result = run_command(["noctalia", "msg", "templates-apply"])
    return result.returncode == 0


def disable_noctalia_sync():
    for path in (TEMPLATE_CONFIG, TEMPLATE_INPUT, TEMPLATE_OUTPUT):
        try:
            path.unlink()
        except FileNotFoundError:
            pass
    if shutil.which("noctalia"):
        result = run_command(["noctalia", "msg", "templates-apply"])
        return result.returncode == 0
    return False


class RGBWindow(Gtk.ApplicationWindow):
    def __init__(self, app):
        super().__init__(application=app, title="COLORFUL P15 — RGB")
        self.set_default_size(520, 520)
        self.set_resizable(False)

        outer = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=14)
        outer.set_margin_top(20)
        outer.set_margin_bottom(20)
        outer.set_margin_start(22)
        outer.set_margin_end(22)
        self.set_child(outer)

        title = Gtk.Label(label="COLORFUL P15 · RGB")
        title.add_css_class("title-1")
        title.set_halign(Gtk.Align.START)
        outer.append(title)

        self.status = Gtk.Label(label="Проверка RGB-контроллера…")
        self.status.set_halign(Gtk.Align.START)
        self.status.set_wrap(True)
        self.status.add_css_class("dim-label")
        outer.append(self.status)

        outer.append(Gtk.Separator(orientation=Gtk.Orientation.HORIZONTAL))

        color_title = Gtk.Label(label="Цвет подсветки")
        color_title.set_halign(Gtk.Align.START)
        color_title.add_css_class("heading")
        outer.append(color_title)

        color_row = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
        self.color_entry = Gtk.Entry()
        self.color_entry.set_placeholder_text("A78BFA или #A78BFA")
        self.color_entry.set_hexpand(True)
        self.color_entry.set_max_length(7)
        self._updating_color_entry = False
        self._pending_color = False
        self.color_entry.connect("changed", self.on_color_text_changed)
        color_row.append(self.color_entry)
        self.color_button = None
        if hasattr(Gtk, "ColorDialog") and hasattr(Gtk, "ColorDialogButton"):
            self.color_dialog = Gtk.ColorDialog.new()
            self.color_button = Gtk.ColorDialogButton.new(self.color_dialog)
            self.color_button.set_tooltip_text("Выбрать цвет из палитры")
            self.color_button.connect("notify::rgba", self.on_color_selected)
            color_row.append(self.color_button)
        apply_color = Gtk.Button(label="Применить цвет")
        apply_color.add_css_class("suggested-action")
        apply_color.connect("clicked", self.on_apply_color)
        color_row.append(apply_color)
        outer.append(color_row)

        presets = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=6)
        presets.set_homogeneous(True)
        for color in ("A78BFA", "89B4FA", "F38BA8", "A6E3A1", "F9E2AF", "FFFFFF"):
            button = Gtk.Button(label="#" + color)
            button.connect("clicked", lambda _b, c=color: self.apply_color(c))
            presets.append(button)
        outer.append(presets)

        outer.append(Gtk.Separator(orientation=Gtk.Orientation.HORIZONTAL))

        brightness_title = Gtk.Label(label="Яркость")
        brightness_title.set_halign(Gtk.Align.START)
        brightness_title.add_css_class("heading")
        outer.append(brightness_title)

        bright_row = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=10)
        self.brightness = Gtk.Scale.new_with_range(Gtk.Orientation.HORIZONTAL, 0, 255, 1)
        self.brightness.set_hexpand(True)
        self.brightness.set_draw_value(False)
        self.brightness.connect("value-changed", self.on_brightness_changed)
        bright_row.append(self.brightness)
        self.brightness_value = Gtk.Label(label="— / 255")
        self.brightness_value.set_width_chars(9)
        bright_row.append(self.brightness_value)
        outer.append(bright_row)

        bright_apply = Gtk.Button(label="Применить яркость")
        bright_apply.connect("clicked", self.on_apply_brightness)
        outer.append(bright_apply)

        outer.append(Gtk.Separator(orientation=Gtk.Orientation.HORIZONTAL))

        sync_title = Gtk.Label(label="Интеграция Noctalia v5")
        sync_title.set_halign(Gtk.Align.START)
        sync_title.add_css_class("heading")
        outer.append(sync_title)

        self.sync_check = Gtk.CheckButton(label="Автоматически менять цвет при смене обоев")
        self.sync_check.set_active(TEMPLATE_CONFIG.exists())
        self.sync_handler_id = self.sync_check.connect("toggled", self.on_sync_toggled)
        outer.append(self.sync_check)

        sync_row = Gtk.Box(orientation=Gtk.Orientation.HORIZONTAL, spacing=8)
        self.sync_button = Gtk.Button(label="Синхронизировать сейчас")
        self.sync_button.connect("clicked", self.on_sync_now)
        self.sync_button.set_sensitive(TEMPLATE_CONFIG.exists())
        sync_row.append(self.sync_button)
        settings_hint = Gtk.Label(label="Источник палитры: Wallpaper")
        settings_hint.add_css_class("dim-label")
        settings_hint.set_hexpand(True)
        settings_hint.set_halign(Gtk.Align.END)
        sync_row.append(settings_hint)
        outer.append(sync_row)

        footer = Gtk.Label(label="Для цветов обоев выбери Wallpaper в настройках Noctalia → Appearance → Theme.")
        footer.set_wrap(True)
        footer.set_halign(Gtk.Align.START)
        footer.add_css_class("dim-label")
        outer.append(footer)

        self.refresh_status()
        GLib.timeout_add_seconds(3, self.refresh_status)

    def set_status(self, message, error=False):
        self.status.set_text(message)
        self.status.remove_css_class("error")
        self.status.remove_css_class("success")
        self.status.add_css_class("error" if error else "success")

    def refresh_status(self):
        try:
            if not LED.is_dir():
                self.set_status("RGB-контроллер не найден. Проверь загрузку tuxedo_keyboard.", True)
                return True
            rgb = [int(x) for x in (LED / "multi_intensity").read_text().split()]
            brightness = int((LED / "brightness").read_text().strip())
            if len(rgb) == 3 and all(0 <= x <= 255 for x in rgb):
                hex_color = "".join(f"{v:02X}" for v in rgb)
                if not self.color_entry.has_focus() and not self._pending_color:
                    self._updating_color_entry = True
                    self.color_entry.set_text("#" + hex_color)
                    if self.color_button is not None:
                        rgba = Gdk.RGBA()
                        if rgba.parse("#" + hex_color):
                            self.color_button.set_rgba(rgba)
                    self._updating_color_entry = False
                if not self.brightness.has_focus():
                    self.brightness.set_value(brightness)
                self.brightness_value.set_text(f"{brightness} / 255")
                self.set_status(f"RGB-контроллер найден · #{hex_color} · яркость {brightness}/255")
        except (OSError, ValueError) as exc:
            self.set_status(f"Не удалось прочитать состояние RGB: {exc}", True)
        return True

    def apply_color(self, color):
        color = color.strip().lstrip("#")
        if not re.fullmatch(r"[0-9A-Fa-f]{6}", color):
            self.set_status("Нужен HEX-цвет из шести символов, например A78BFA.", True)
            return
        if not CLI.exists():
            self.set_status("Не найдена команда p15-kbdlight. Переустанови RGB-компоненты.", True)
            return
        try:
            result = run_command([str(CLI), "color", color.upper()])
            if result.returncode != 0:
                raise RuntimeError((result.stderr or result.stdout).strip() or "Команда завершилась ошибкой.")
            self._pending_color = False
            self.color_entry.set_text("#" + color.upper())
            self.set_status("Установлен цвет #" + color.upper())
        except Exception as exc:
            self.set_status("Не удалось применить цвет: " + str(exc), True)

    def on_color_text_changed(self, _entry):
        if not self._updating_color_entry:
            self._pending_color = True

    def on_color_selected(self, button, _property):
        rgba = button.get_rgba()
        values = (rgba.red, rgba.green, rgba.blue)
        hex_color = "".join(f"{round(value * 255):02X}" for value in values)
        self.color_entry.set_text("#" + hex_color)

    def on_apply_color(self, _button):
        self.apply_color(self.color_entry.get_text())

    def on_brightness_changed(self, scale):
        self.brightness_value.set_text(f"{int(scale.get_value())} / 255")

    def on_apply_brightness(self, _button):
        value = str(int(round(self.brightness.get_value())))
        try:
            result = run_command([str(CLI), "brightness", value])
            if result.returncode != 0:
                raise RuntimeError((result.stderr or result.stdout).strip() or "Команда завершилась ошибкой.")
            self.set_status(f"Яркость установлена: {value}/255")
        except Exception as exc:
            self.set_status("Не удалось изменить яркость: " + str(exc), True)

    def on_sync_toggled(self, check):
        enabled = check.get_active()
        try:
            if enabled:
                applied = enable_noctalia_sync()
                self.sync_button.set_sensitive(True)
                if applied:
                    self.set_status("Noctalia Sync включена. Цвет берётся из colors.primary.")
                else:
                    self.set_status("Шаблон сохранён, но Noctalia не ответила по IPC. Перезапусти Noctalia или нажми «Синхронизировать сейчас».", True)
            else:
                refreshed = disable_noctalia_sync()
                self.sync_button.set_sensitive(False)
                if refreshed:
                    self.set_status("Автоматическая синхронизация с Noctalia отключена.")
                else:
                    self.set_status("Файлы синхронизации удалены. Перезапусти Noctalia, если старая палитра ещё применяется.")
        except Exception as exc:
            check.handler_block(self.sync_handler_id)
            check.set_active(not enabled)
            check.handler_unblock(self.sync_handler_id)
            self.set_status("Не удалось изменить Noctalia Sync: " + str(exc), True)

    def on_sync_now(self, _button):
        if shutil.which("noctalia") is None:
            self.set_status("Команда noctalia не найдена.", True)
            return
        try:
            result = run_command(["noctalia", "msg", "templates-apply"])
            if result.returncode != 0:
                raise RuntimeError((result.stderr or result.stdout).strip() or "Noctalia не применила шаблон.")
            self.set_status("Палитра Noctalia повторно применена к подсветке.")
        except Exception as exc:
            self.set_status("Ошибка синхронизации: " + str(exc), True)


app = Gtk.Application(application_id="dev.colorful.p15.rgb")

def on_activate(application):
    window = application.get_active_window()
    if window is None:
        window = RGBWindow(application)
    window.present()

app.connect("activate", on_activate)
raise SystemExit(app.run(sys.argv))
PYGUI
    chmod 0755 "$USER_BIN/p15-kbdlight-gui"

    mkdir -p "$HOME/.local/share/applications"
    cat > "$HOME/.local/share/applications/colorful-p15-rgb.desktop" <<EOF_DESKTOP
[Desktop Entry]
Type=Application
Name=COLORFUL P15 RGB
Comment=Управление RGB-подсветкой и синхронизация с Noctalia
Exec="$USER_BIN/p15-kbdlight-gui"
TryExec="$USER_BIN/p15-kbdlight-gui"
Icon=input-keyboard
Terminal=false
Categories=Utility;Settings;HardwareSettings;
StartupNotify=true
EOF_DESKTOP
    chmod 0644 "$HOME/.local/share/applications/colorful-p15-rgb.desktop"
    command -v update-desktop-database >/dev/null 2>&1 && update-desktop-database "$HOME/.local/share/applications" >/dev/null 2>&1 || true
    ok 'GUI установлена. Запуск: p15-kbdlight-gui или меню приложений → COLORFUL P15 RGB.'
}

apply_noctalia_templates() {
    if command -v noctalia >/dev/null 2>&1; then
        if noctalia msg templates-apply >/dev/null 2>&1; then
            ok 'Noctalia: шаблоны применены.'
        else
            warn 'Noctalia не ответила по IPC. Запусти Noctalia и выполни: noctalia msg templates-apply'
        fi
    fi
}

remove_noctalia_sync() {
    rm -f "$NOCTALIA_TEMPLATE_CONFIG" "$NOCTALIA_TEMPLATE_INPUT" "$NOCTALIA_TEMPLATE_OUTPUT"
    # Clean up only the exact filenames used by the previous prototype.
    rm -f "$NOCTALIA_DIR/keyboard-rgb-sync.toml"
    sudo rm -f /etc/sudoers.d/noctalia-kbdlight /usr/local/bin/noctalia-kbdlight-apply
    apply_noctalia_templates
}

install_noctalia_sync() {
    require_led
    command -v noctalia >/dev/null 2>&1 || die 'Не найдена команда noctalia. Установи/запусти Noctalia v5, затем выбери этот пункт ещё раз.'
    install_gui
    mkdir -p "$NOCTALIA_TEMPLATE_DIR" "$CACHE_HOME/noctalia"
    backup_file "$NOCTALIA_TEMPLATE_CONFIG"
    backup_file "$NOCTALIA_TEMPLATE_INPUT"

    cat > "$NOCTALIA_TEMPLATE_INPUT" <<'TEMPLATE'
{{ colors.primary.default.hex_stripped }}
TEMPLATE

    cat > "$NOCTALIA_TEMPLATE_CONFIG" <<'TOML'
# COLORFUL P15: keyboard follows Noctalia's active Material palette.
# To follow wallpaper colors, set Palette source to Wallpaper in Noctalia.
[theme.templates.user.colorful_p15_keyboard]
input_path = "$XDG_CONFIG_HOME/noctalia/templates/colorful-p15-keyboard.txt"
output_path = "$XDG_CACHE_HOME/noctalia/colorful-p15-keyboard-color.txt"
post_hook = "/usr/bin/printf 'COLOR %s\\n' '{{ colors.primary.default.hex_stripped }}' | /usr/bin/sudo -n /usr/local/sbin/colorful-p15-rgb-apply"
hook_async = false
requires_path = "/sys/class/leds/rgb:kbdlight"
TOML
    apply_noctalia_templates

    ok 'Синхронизация Noctalia установлена'
    cat <<EOF_INFO
Используется цвет: colors.primary.default.
Чтобы брать цвет именно из обоев, в Noctalia выбери:
  Settings -> Appearance -> Theme -> Palette source -> Wallpaper
  затем схему генерации, например m3-content.

Проверка:
  noctalia msg templates-apply
  p15-kbdlight status
EOF_INFO
}

install_manual_rgb() {
    require_led
    install_gui
    remove_noctalia_sync
    ok 'Установлено ручное управление RGB с графическим интерфейсом без автосинхронизации Noctalia.'
    printf '\nКоманды:\n  p15-kbdlight status\n  p15-kbdlight color A78BFA\n  p15-kbdlight brightness 255\n'
}

install_all() {
    info 'Установка драйвера, RGB CLI и интеграции Noctalia'
    install_driver
    require_led
    if command -v noctalia >/dev/null 2>&1; then
        install_noctalia_sync
    else
        install_manual_rgb
        warn 'Noctalia не найдена. Драйвер и ручное RGB установлены; интеграцию можно добавить позже пунктом 3.'
    fi
}

uninstall_userspace() {
    info 'Удаление RGB CLI и интеграции Noctalia (DKMS-драйвер останется установленным)'
    remove_noctalia_sync
    sudo_ready
    sudo systemctl disable --now colorful-p15-rgb-restore.service >/dev/null 2>&1 || true
    sudo rm -f "$SUDOERS_FILE" "$HELPER" "$RESTORE" "$RESTORE_UNIT"
    sudo rm -rf "$STATE_DIR"
    rm -f "$CLI" "$USER_BIN/p15-kbdlight-gui" "$HOME/.local/share/applications/colorful-p15-rgb.desktop"
    sudo systemctl daemon-reload
    ok 'Пользовательские RGB-компоненты удалены. DKMS tuxedo-drivers не затронут.'
}

show_menu() {
    while true; do
        printf '\n%b%s%b\n' '\033[1;35m' "$APP_NAME" "$c_off"
        show_hardware
        printf '\n'
        printf '  1) Установить ВСЁ: DKMS-драйвер + RGB CLI + GUI + Noctalia Sync\n'
        printf '  2) Установить/переустановить только DKMS-драйвер\n'
        printf '  3) Только Noctalia Auto Sync (драйвер уже должен работать)\n'
        printf '  4) Только ручное RGB-управление (без Noctalia)\n'
        printf '  5) Отключить Noctalia Sync, оставить ручное управление\n'
        printf '  6) Удалить RGB GUI/CLI и Noctalia-интеграцию (DKMS оставить)\n'
        printf '  7) Установить/починить только графический интерфейс\n'
        printf '  8) Запустить графический интерфейс\n'
        printf '  0) Выход\n\n'
        read -r -p 'Выбери действие [1-8, 0]: ' choice
        case "$choice" in
            1) install_all ;;
            2) install_driver ;;
            3) install_noctalia_sync ;;
            4) install_manual_rgb ;;
            5) remove_noctalia_sync; ok 'Автосинхронизация отключена. Ручная команда p15-kbdlight сохранена.' ;;
            6) uninstall_userspace ;;
            7) install_gui ;;
            8) [[ -x "$USER_BIN/p15-kbdlight-gui" ]] && "$USER_BIN/p15-kbdlight-gui" || warn 'GUI не установлена. Сначала выбери пункт 7.' ;;
            0) exit 0 ;;
            *) warn 'Неизвестный пункт меню.' ;;
        esac
    done
}

usage() {
    cat <<'HELP'
COLORFUL P15 Fedora setup

Запускай от обычного пользователя:
  bash colorful-p15-fedora-setup-v3-gui.sh

Параметры:
  --all             драйвер + RGB CLI + GUI + Noctalia, если она установлена
  --driver          только DKMS-драйвер (только COLORFUL P15 24)
  --noctalia        только Noctalia sync (требуется рабочий LED-драйвер)
  --manual          ручное RGB-управление + GUI
  --gui             установить/починить только GUI (драйвер уже работает)
  --launch-gui      запустить GUI
  --disable-sync    отключить Noctalia sync
  --uninstall       удалить RGB GUI/CLI и Noctalia, оставить DKMS-драйвер

Этот установщик проверяет DMI и принудительно ставит тип 0x06 только
на COLORFUL P15 24, где этот вариант уже проверен физически.
Он НЕ меняет Palette source Noctalia: для цветов обоев пользователь
сам выбирает Palette source -> Wallpaper в настройках Noctalia.
HELP
}

main() {
    require_user_session
    case "${1:-}" in
        --help|-h) usage ;;
        --all) install_all ;;
        --driver) install_driver ;;
        --noctalia) install_noctalia_sync ;;
        --manual) install_manual_rgb ;;
        --gui) install_gui ;;
        --launch-gui)
            [[ -x "$USER_BIN/p15-kbdlight-gui" ]] || die 'GUI не установлена. Запусти с --gui.'
            exec "$USER_BIN/p15-kbdlight-gui"
            ;;
        --disable-sync) remove_noctalia_sync ;;
        --uninstall) uninstall_userspace ;;
        '') show_menu ;;
        *) usage >&2; exit 2 ;;
    esac
}

main "$@"
