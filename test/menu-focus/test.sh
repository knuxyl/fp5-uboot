#!/usr/bin/env bash
# Sandbox check for the menu layout, focus memory, UMS settings wiring and
# startup Fastboot + UMS composite in src/fp5.env. Loads the real environment
# lines literally, stubs the menu and device actions, and checks page focus,
# labels, the real UMS Device toggle, selector and startup path.
set -e

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
ENV_FILE=${1:-"$ROOT/src/fp5.env"}
[ -f "$ENV_FILE" ] || { echo "missing $ENV_FILE" >&2; exit 1; }

# Load every name=value line literally, without expanding ${...}.
while IFS='=' read -r name value; do
    case "$name" in
        ''|'#'*) continue ;;
    esac
    if [[ "$name" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
        printf -v "$name" '%s' "$value"
    fi
done < <(grep -E '^[A-Za-z_][A-Za-z0-9_]*=' "$ENV_FILE")

setenv() {
    local name=$1
    shift
    if [ "$#" -eq 0 ]; then
        unset "$name"
    else
        printf -v "$name" '%s' "$*"
    fi
}

setexpr() {
    local var=$1
    shift
    if [ "$1" = "fmt" ]; then
        local fmt=$2
        shift 2
        printf -v "$var" "$fmt" "$1"
    else
        local expr="$*"
        printf -v "$var" '%d' "$((expr))"
    fi
}

itest() {
    local a=${1:-0}
    local op=$2
    local b=${3:-0}
    case "$op" in
        ==) (( a == b )) ;;
        -ge) (( a >= b )) ;;
        -le) (( a <= b )) ;;
        -lt) (( a < b )) ;;
        -gt) (( a > b )) ;;
        *) return 1 ;;
    esac
}

run() {
    local name=$1
    if declare -F "$name" >/dev/null 2>&1; then
        "$name"
        return
    fi
    if [ -z "${!name+x}" ]; then
        echo "run: undefined variable $name" >&2
        return 1
    fi
    eval "${!name}"
}

record_action() {
    ACTIONS+=("$1")
    echo "ACTION $1"
}

boot_primary() { record_action "boot_primary"; }
boot_secondary() { record_action "boot_secondary"; }
boot_action() { record_action "boot_action id=${boot_id}"; }
cfg_set_primary() { record_action "cfg_set_primary want=${want}"; }
cfg_set_secondary() { record_action "cfg_set_secondary want=${want}"; }
net_console_start() { record_action "net_console_start"; }
net_boot() { record_action "net_boot"; }
usb_serial() { record_action "usb_serial"; }
fastboot_start() { record_action "fastboot_start"; }
console_log_filter() { record_action "console_log_filter"; }
fastboot_img_draw() { record_action "fastboot_img_draw"; }
fastboot_drain() { record_action "fastboot_drain"; }
fastboot_ums() { record_action "fastboot_ums $*"; }
ums_probe() {
    if [ -n "${CASE_UMS_MISSING:-}" ]; then ums_luns=; else ums_luns="0,1,2,3,4,5"; fi
    record_action "ums_probe"
}
sd_find() {
    if [ -n "${CASE_SD_MISSING:-}" ]; then sd_dev=; else sd_dev=2; fi
    record_action "sd_find"
}
ums() { record_action "ums $*"; }
cfg_save() { run cfg_names; record_action "cfg_save ums=${ums_dev_name}"; }
cfg_cycle_auto() { record_action "cfg_cycle_auto"; }
cfg_cycle_fastboot() { record_action "cfg_cycle_fastboot"; }
cfg_clear_primary() { record_action "cfg_clear_primary"; }
cfg_clear_secondary() { record_action "cfg_clear_secondary"; }
cfg_clear() { record_action "cfg_clear"; }
poweroff() { echo "STUB poweroff"; }
reset() { echo "STUB reset"; }
cls() { :; }
boot_setup() { record_action "boot_setup"; }
boot_splash() { record_action "boot_splash"; }
boot_wait() { record_action "boot_wait"; }
boot_stored() { record_action "boot_stored"; }
menucmd() { record_action "menucmd"; }

PAGES=()
ACTIONS=()
CHOICES=()
choice_index=0

bootmenu() {
    local count=0
    while :; do
        local var="bootmenu_${count}"
        [ -n "${!var+x}" ] || break
        count=$((count + 1))
    done
    local default=${bootmenu_default:-0}
    if ! [[ "$default" =~ ^[0-9]+$ ]]; then
        echo "TEST ERROR: bootmenu_default is not decimal: $default" >&2
        exit 1
    fi
    local active=$default
    if [ "$active" -ge "$count" ] || [ "$active" -lt 0 ]; then
        echo "TEST ERROR: bootmenu_default ${default} outside ${menu_want} 0..${count}" >&2
        exit 1
    fi
    local page_line="PAGE ${menu_want} default=${default} active=${active} count=${count}"
    PAGES+=("$page_line")
    echo "$page_line"
    local choice=${CHOICES[$choice_index]:-}
    choice_index=$((choice_index + 1))
    if [ -z "$choice" ]; then
        echo "TEST ERROR: no choice for page ${menu_want}" >&2
        exit 1
    fi
    if [ "$choice" -eq "$count" ]; then
        echo "CHOICE ${menu_want} Exit"
        setenv menu_want
        setenv menu_back
        return 0
    fi
    if [ "$choice" -lt 0 ] || [ "$choice" -ge "$count" ]; then
        echo "TEST ERROR: choice ${choice} outside ${menu_want} 0..${count}" >&2
        exit 1
    fi
    local entry_var="bootmenu_${choice}"
    local entry=${!entry_var}
    local title=${entry%%=*}
    local cmd=${entry#*=}
    echo "CHOICE ${menu_want} ${choice} ${title}"
    if [ -n "$cmd" ]; then
        eval "$cmd"
    fi
}

assert_action() {
    local expected=$1
    local found=0
    local action
    for action in "${ACTIONS[@]}"; do
        if [ "$action" = "$expected" ]; then
            found=1
        fi
    done
    if [ "$found" -ne 1 ]; then
        echo "TEST ERROR: missing action $expected" >&2
        exit 1
    fi
}

assert_no_action() {
    local forbidden=$1
    local action
    for action in "${ACTIONS[@]}"; do
        if [ "$action" = "$forbidden" ]; then
            echo "TEST ERROR: unexpected action $forbidden" >&2
            exit 1
        fi
    done
}

run_case() {
    local name=$1
    local choices_str=$2
    shift 2
    local expected_pages=("$@")
    read -r -a CHOICES <<< "$choices_str"
    choice_index=0
    PAGES=()
    ACTIONS=()
    menu_focus_main=0
    menu_focus_bootopts=0
    menu_focus_comms=0
    menu_focus_settings=0
    det_ids=4
    cfg_primary=0
    cfg_secondary=0
    cfg_slot=0
    cfg_autooff=0
    cfg_fastbooton=0
    cfg_flags=0
    cfg_umsdev=${CASE_UMSDEV:-0}
    ums_dev_name=MMC
    ums_luns=
    sd_dev=
    echo "=== CASE $name ==="
    run menu_run
    if [ "${#PAGES[@]}" -ne "${#expected_pages[@]}" ]; then
        echo "TEST ERROR: $name page count ${#PAGES[@]} != ${#expected_pages[@]}" >&2
        printf '  got: %s\n' "${PAGES[@]}" >&2
        exit 1
    fi
    local i
    for i in "${!expected_pages[@]}"; do
        if [ "${PAGES[$i]}" != "${expected_pages[$i]}" ]; then
            echo "TEST ERROR: $name page $i: got '${PAGES[$i]}' expected '${expected_pages[$i]}'" >&2
            exit 1
        fi
    done
    echo "PASS $name"
}

check_menu_structure() {
    echo "=== CASE menu-structure ==="
    cfg_primary=0
    cfg_secondary=0
    cfg_slot=0
    cfg_autooff=0
    cfg_fastbooton=0
    cfg_flags=0
    cfg_umsdev=0
    det_ids=4
    ums_dev_name=MMC
    run cfg_names
    run menu_clear
    run menu_draw_main
    case "$bootmenu_3" in
        "Communications="*) ;;
        *) echo "TEST ERROR: Main entry 3 is not Communications: ${bootmenu_3}" >&2; exit 1 ;;
    esac
    case "$bootmenu_4" in
        "Settings="*) ;;
        *) echo "TEST ERROR: Main entry 4 is not Settings: ${bootmenu_4}" >&2; exit 1 ;;
    esac
    case "$bootmenu_5" in
        "Reboot="*) ;;
        *) echo "TEST ERROR: Main entry 5 is not Reboot: ${bootmenu_5}" >&2; exit 1 ;;
    esac
    case "$bootmenu_6" in
        "Power Off="*) ;;
        *) echo "TEST ERROR: Main entry 6 is not Power Off: ${bootmenu_6}" >&2; exit 1 ;;
    esac
    if [ -n "${bootmenu_7+x}" ]; then
        echo "TEST ERROR: Main has an entry after Power Off: ${bootmenu_7}" >&2
        exit 1
    fi
    local i e
    for i in 0 1 2 3 4 5 6; do
        e="bootmenu_${i}"
        case "${!e}" in
            *"Universal Mass Storage"*)
                echo "TEST ERROR: Main still lists Universal Mass Storage" >&2
                exit 1
                ;;
        esac
    done
    run menu_clear
    run menu_draw_comms
    case "$bootmenu_0" in
        "Network Console="*) ;;
        *) echo "TEST ERROR: Communications entry 0 is not Network Console: ${bootmenu_0}" >&2; exit 1 ;;
    esac
    case "$bootmenu_1" in
        "TFTP + Network Console="*) ;;
        *) echo "TEST ERROR: Communications entry 1 is not TFTP + Network Console: ${bootmenu_1}" >&2; exit 1 ;;
    esac
    case "$bootmenu_2" in
        "USB Serial Console="*) ;;
        *) echo "TEST ERROR: Communications entry 2 is not USB Serial Console: ${bootmenu_2}" >&2; exit 1 ;;
    esac
    case "$bootmenu_3" in
        "Fastboot + UMS (MMC)="*) ;;
        *) echo "TEST ERROR: Communications entry 3 is not Fastboot + UMS: ${bootmenu_3}" >&2; exit 1 ;;
    esac
    case "$bootmenu_4" in
        "Back="*) ;;
        *) echo "TEST ERROR: Communications entry 4 is not Back: ${bootmenu_4}" >&2; exit 1 ;;
    esac
    if [ -n "${bootmenu_5+x}" ]; then
        echo "TEST ERROR: Communications has an entry after Back: ${bootmenu_5}" >&2
        exit 1
    fi
    for i in 0 1 2 3 4; do
        e="bootmenu_${i}"
        case "${!e}" in
            "Fastboot="*)
                echo "TEST ERROR: Communications still lists standalone Fastboot" >&2
                exit 1
                ;;
        esac
    done
    cfg_fastbooton=1
    run cfg_names
    run menu_clear
    run menu_draw_settings
    case "$bootmenu_1" in
        "Fastboot + UMS on Startup: on="*) ;;
        *) echo "TEST ERROR: Settings startup label is not Fastboot + UMS on Startup: ${bootmenu_1}" >&2; exit 1 ;;
    esac
    echo "PASS menu-structure"
}

run_startup_case() {
    local name=$1
    local autooff=$2
    local fastbooton=$3
    local umsdev=$4
    local expected=$5
    local forbidden=$6
    ACTIONS=()
    cfg_primary=0
    cfg_secondary=0
    cfg_slot=0
    cfg_flags=0
    cfg_autooff=$autooff
    cfg_fastbooton=$fastbooton
    cfg_umsdev=$umsdev
    ums_dev_name=MMC
    ums_luns=
    sd_dev=
    echo "=== CASE $name ==="
    run boot_auto
    assert_action "$expected"
    if [ -n "$forbidden" ]; then
        assert_no_action "$forbidden"
    fi
    echo "PASS $name"
}

check_menu_structure

run_case "main-bootopts-back" "2 1 3 2 3 7" \
    "PAGE main default=0 active=0 count=7" \
    "PAGE bootopts default=0 active=0 count=4" \
    "PAGE bootopts default=1 active=1 count=4" \
    "PAGE main default=2 active=2 count=7" \
    "PAGE bootopts default=0 active=0 count=4" \
    "PAGE main default=2 active=2 count=7"
assert_action "cfg_set_primary want=4"

run_case "comms-back" "3 3 4 3 4 7" \
    "PAGE main default=0 active=0 count=7" \
    "PAGE comms default=0 active=0 count=5" \
    "PAGE comms default=3 active=3 count=5" \
    "PAGE main default=3 active=3 count=7" \
    "PAGE comms default=0 active=0 count=5" \
    "PAGE main default=3 active=3 count=7"
assert_action "fastboot_ums 0 mmc 2"
assert_no_action "fastboot_start"

run_case "comms-composite" "3 3 4 7" \
    "PAGE main default=0 active=0 count=7" \
    "PAGE comms default=0 active=0 count=5" \
    "PAGE comms default=3 active=3 count=5" \
    "PAGE main default=3 active=3 count=7"
assert_action "fastboot_ums 0 mmc 2"

run_case "settings-back" "4 3 6 4 6 7" \
    "PAGE main default=0 active=0 count=7" \
    "PAGE settings default=0 active=0 count=7" \
    "PAGE settings default=3 active=3 count=7" \
    "PAGE main default=4 active=4 count=7" \
    "PAGE settings default=0 active=0 count=7" \
    "PAGE main default=4 active=4 count=7"
assert_action "cfg_clear_primary"

run_case "settings-ums" "4 2 6 7" \
    "PAGE main default=0 active=0 count=7" \
    "PAGE settings default=0 active=0 count=7" \
    "PAGE settings default=2 active=2 count=7" \
    "PAGE main default=4 active=4 count=7"
assert_action "cfg_save ums=UFS"
[ "$ums_dev_name" = "UFS" ] || { echo "TEST ERROR: ums_dev_name is $ums_dev_name" >&2; exit 1; }

CASE_UMSDEV=1 run_case "comms-composite-ufs" "3 3 4 7" \
    "PAGE main default=0 active=0 count=7" \
    "PAGE comms default=0 active=0 count=5" \
    "PAGE comms default=3 active=3 count=5" \
    "PAGE main default=3 active=3 count=7"
assert_action "fastboot_ums 0 scsi 0,1,2,3,4,5"

run_case "comms-no-sd" "3 3 4 7" \
    "PAGE main default=0 active=0 count=7" \
    "PAGE comms default=0 active=0 count=5" \
    "PAGE comms default=3 active=3 count=5" \
    "PAGE main default=3 active=3 count=7"
assert_action "fastboot_ums 0 mmc 2"

CASE_SD_MISSING=1 run_case "comms-no-sd-fallback" "3 3 4 7" \
    "PAGE main default=0 active=0 count=7" \
    "PAGE comms default=0 active=0 count=5" \
    "PAGE comms default=3 active=3 count=5" \
    "PAGE main default=3 active=3 count=7"
assert_action "fastboot_ums 0"
assert_no_action "fastboot_ums 0 mmc 2"
assert_no_action "fastboot_start"

run_startup_case "startup-composite-mmc" 1 1 0 "fastboot_ums 0 mmc 2" "fastboot_start"
run_startup_case "startup-composite-ufs" 1 1 1 "fastboot_ums 0 scsi 0,1,2,3,4,5" "fastboot_start"
run_startup_case "startup-composite-auto-on" 0 1 0 "fastboot_ums 0 mmc 2" "fastboot_start"
run_startup_case "startup-composite-ufs-auto-on" 0 1 1 "fastboot_ums 0 scsi 0,1,2,3,4,5" "fastboot_start"
CASE_SD_MISSING=1 run_startup_case "startup-no-sd" 0 1 0 "fastboot_ums 0" "fastboot_ums 0 mmc 2"
CASE_SD_MISSING=1 run_startup_case "startup-no-sd-auto-off" 1 1 0 "fastboot_ums 0" "fastboot_ums 0 mmc 2"
CASE_UMSDEV=1 CASE_UMS_MISSING=1 run_startup_case "startup-no-ufs" 0 1 1 "fastboot_ums 0" "fastboot_ums 0 scsi 0,1,2,3,4,5"
run_startup_case "startup-settings-off" 1 0 0 "menucmd" "fastboot_ums"

echo "ALL MENU FOCUS CASES PASSED"
