#!/bin/sh
# Build the Fairphone 5 U-Boot image with CMake.
# POSIX shell only. All project shell logic lives in this file: CLI handling,
# BMP validation, screen image conversion and compression, boot image packing,
# final image checks, the fastboot configuration gate, the fastboot download
# recovery gate and the menu focus-memory gate. CMake calls the internal __*
# modes below.
set -eu

PROJECT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
BUILD_DIR="$PROJECT_DIR/build"
# Start of the FP5A embedded Android payload (0x700000, after the three FP5L
# 1 MiB screen slots).
EMBED_OFF=7340032

usage() {
    cat <<'EOF'
Usage: ./build.sh [OPTIONS]

Build the Fairphone 5 U-Boot boot image into build/.

Options:
  -b, --boot FILE      Android boot image to embed (default: android/boot_b.img)
  -v, --vendor FILE    Android vendor_boot image to embed (default: android/vendor_boot_b.img)
  -d, --dtbo FILE      Android dtbo image to embed (default: android/dtbo_b.img)
                       (the android/ set is always embedded; -b, -v and -d
                        must be used together to replace it)
  -l, --loading FILE   Loading image (PNG, BMP or SVG)
  -f, --fastboot FILE  Fastboot screen image (PNG, BMP or SVG)
  -s, --splash FILE    Splash image (PNG, BMP or SVG)
                       (without -l/-f/-s, media/<name>.png is used first,
                        then media/<name>.bmp, then media/<name>.svg)
      --release        Download/build the latest U-Boot release
      --master         Clone/build the latest U-Boot main branch (default)
  -j, --jobs N         Number of parallel build jobs
  -h, --help           Show this help message

The build directory build/ is cleaned before each build.  U-Boot sources
are cached in deps/ and are not downloaded or cloned again when present.
EOF
}

die() {
    echo "build.sh: $*" >&2
    exit 1
}

abs_path() {
    case "$1" in
        /*) printf '%s\n' "$1" ;;
        *)
            _dir=$(dirname -- "$1") || return 1
            _base=$(basename -- "$1") || return 1
            _dir=$(CDPATH= cd -- "$_dir" && pwd) || return 1
            printf '%s/%s\n' "$_dir" "$_base"
            ;;
    esac
}

# --- internal helpers used by CMake ---------------------------------------

u16_at() { # u16_at <file> <offset>
    od -An -tu2 -j"$2" -N2 "$1" | tr -d ' '
}

u32_at() { # u32_at <file> <offset>
    od -An -tu4 -j"$2" -N4 "$1" | tr -d ' '
}

# Validate a 1224x2700, 24 bpp, one-plane, uncompressed BMP3 image.
check_bmp() {
    [ "$#" -eq 1 ] || die "internal check-bmp needs one file"
    file=$1
    [ -f "$file" ] || die "$file: not a file"

    magic=$(dd if="$file" bs=1 count=2 2>/dev/null) || magic=
    dib=$(u32_at "$file" 14)
    width=$(u32_at "$file" 18)
    height=$(u32_at "$file" 22)
    planes=$(u16_at "$file" 26)
    bpp=$(u16_at "$file" 28)
    compression=$(u32_at "$file" 30)

    if [ "$magic" != "BM" ] || [ "$dib" != 40 ] || [ "$width" != 1224 ] ||
       [ "$height" != 2700 ] || [ "$planes" != 1 ] || [ "$bpp" != 24 ] ||
       [ "$compression" != 0 ]; then
        die "$file is not a 1224x2700 24-bit uncompressed BMP3 (DIB 40, planes 1)"
    fi
}

gzip_image() { # gzip_image <bmp> <out.gz>
    [ "$#" -eq 2 ] || die "internal gzip-image needs source and output"
    src=$1
    dst=$2
    [ -f "$src" ] || die "$src: not a file"
    gzip -9 -n -c "$src" > "$dst"
    size=$(wc -c < "$dst")
    if [ "$size" -le 0 ] || [ "$size" -gt 1048560 ]; then
        rm -f "$dst"
        die "$dst is $size bytes (limit 1048560)"
    fi
}

# Print PNG, BMP or SVG for a screen image input.
image_kind() { # image_kind <file>
    [ "$#" -eq 1 ] || die "internal image-kind needs one file"
    src=$1
    [ -f "$src" ] || die "$src: not a file"
    [ -r "$src" ] || die "$src: not readable"
    [ -s "$src" ] || die "$src: empty"

    magic=$(dd if="$src" bs=1 count=8 2>/dev/null | od -An -tx1 | tr -d ' \n') || magic=
    case "$magic" in
        89504e470d0a1a0a) printf 'PNG\n' ;;
        424d*) printf 'BMP\n' ;;
        *)
            lower=$(printf '%s\n' "$src" | tr '[:upper:]' '[:lower:]')
            case "$lower" in
                *.svg) printf 'SVG\n' ;;
                *)
                    if head -c 4096 "$src" 2>/dev/null | grep -qi '<svg'; then
                        printf 'SVG\n'
                    else
                        die "$src is not a PNG, BMP or SVG file"
                    fi
                    ;;
            esac
            ;;
    esac
}

check_imagemagick() {
    if command -v magick >/dev/null 2>&1 || command -v convert >/dev/null 2>&1; then
        return 0
    fi
    die "ImageMagick (magick or convert) is required to convert screen images"
}

# Convert a PNG, BMP or SVG screen image to a 1224x2700 24-bit BMP3.
convert_image() { # convert_image <input> <output>
    [ "$#" -eq 2 ] || die "internal convert-image needs input and output"
    src=$1
    dst=$2
    kind=$(image_kind "$src")
    check_imagemagick

    if command -v magick >/dev/null 2>&1; then
        im=magick
    else
        im=convert
    fi

    if [ "$kind" = SVG ]; then
        set -- -density 96 "$src"
    else
        set -- "$src"
    fi
    if ! "$im" "$@" \
        -background black -alpha remove -alpha off \
        -resize 1224x2700 -gravity center -extent 1224x2700 \
        -type TrueColor -depth 8 \
        -define bmp:format=bmp3 "BMP3:$dst"; then
        rm -f "$dst"
        die "ImageMagick failed to convert $src"
    fi
    check_bmp "$dst"
}

check_image() { # check_image <boot.img>
    [ "$#" -eq 1 ] || die "internal check-image needs one file"
    file=$1
    [ -f "$file" ] || die "$file: not a file"
    magic=$(dd if="$file" bs=1 count=8 2>/dev/null) || magic=
    [ "$magic" = "ANDROID!" ] || die "$file has no ANDROID! header"
    embed=$(od -An -tx1 -j"$EMBED_OFF" -N4 "$file" 2>/dev/null | tr -d ' \n') || embed=
    [ "$embed" = "46503541" ] ||
        die "$file has no FP5A embedded Android payload at 7 MiB"
    size=$(wc -c < "$file")
    [ "$size" -le 83886080 ] ||
        die "$file is $size bytes, past the 80 MiB settings block"
}

check_config() { # check_config <u-boot .config>
    [ "$#" -eq 1 ] || die "internal check-config needs one file"
    file=$1
    [ -f "$file" ] || die "$file: not a file"
    for setting in \
        'CONFIG_FASTBOOT=y' \
        'CONFIG_USB_FUNCTION_FASTBOOT=y' \
        'CONFIG_USB_FUNCTION_MASS_STORAGE=y' \
        'CONFIG_CMD_USB_MASS_STORAGE=y' \
        'CONFIG_CMD_UMS_ABORT_KEYED=y' \
        'CONFIG_CMD_FASTBOOT_ABORT_KEYED=y' \
        'CONFIG_FASTBOOT_FLASH=y' \
        'CONFIG_FASTBOOT_FLASH_MMC=y' \
        '# CONFIG_FASTBOOT_FLASH_BLOCK is not set' \
        'CONFIG_FASTBOOT_FLASH_MMC_DEV=2' \
        'CONFIG_FASTBOOT_MMC_USER_SUPPORT=y' \
        'CONFIG_FASTBOOT_MMC_USER_NAME="sdcard"' \
        'CONFIG_FASTBOOT_OEM_RUN=y' \
        'CONFIG_FASTBOOT_CMD_OEM_CONSOLE=y' \
        'CONFIG_CONSOLE_RECORD=y' \
        'CONFIG_CONSOLE_RECORD_OUT_SIZE=0x20000' \
        'CONFIG_CMD_PART=y' \
        'CONFIG_BLK=y' \
        'CONFIG_CMD_GPT=y' \
        'CONFIG_EFI_PARTITION=y' \
        'CONFIG_SYS_MALLOC_LEN=0x10000000' \
        'CONFIG_LOG=y' \
        'CONFIG_LOG_CONSOLE=y' \
        'CONFIG_CMD_LOG=y' \
        'CONFIG_LOG_DEFAULT_LEVEL=4' \
        'CONFIG_ENV_SIZE=0x20000'
    do
        grep -qxF "$setting" "$file" ||
            die "$file: missing required setting: $setting"
    done
}

check_uboot_src() { # check_uboot_src <u-boot source dir>
    [ "$#" -eq 1 ] || die "internal check-uboot-src needs one directory"
    dir=$1
    [ -d "$dir" ] || die "$dir: not a directory"
    gadget="$dir/drivers/usb/gadget/f_fastboot.c"
    [ -f "$gadget" ] || die "$dir: not a U-Boot source tree"
    grep -qE '^#define FASTBOOT_DOWNLOAD_TIMEOUT_MS[[:space:]]+5000$' "$gadget" ||
        die "$gadget: fastboot download timeout is missing or changed"
    for snippet in \
        'get_timer(fastboot_dl_last) >= FASTBOOT_DOWNLOAD_TIMEOUT_MS' \
        'get_timer(fastboot_dl_last) < FASTBOOT_DOWNLOAD_TIMEOUT_MS' \
        'void fastboot_usb_poll(void)' \
        'Fastboot download timed out; ready for commands' \
        'fastboot_data_reset();' \
        'fastboot_dl_active = 1;' \
        'fastboot_dl_is_command(const unsigned char *buffer, unsigned int size)' \
        'fastboot_dl_is_command(buffer, buffer_size)' \
        '"getvar", "download", "flash", "erase", "boot", "continue",'
    do
        grep -qF "$snippet" "$gadget" ||
            die "$gadget: missing fastboot download recovery: $snippet"
    done
    grep -qF 'void fastboot_data_reset(void)' \
        "$dir/drivers/fastboot/fb_command.c" ||
        die "$dir/drivers/fastboot/fb_command.c: fastboot_data_reset() is missing"
    grep -qF 'image_size = 0;' "$dir/drivers/fastboot/fb_command.c" ||
        die "$dir/drivers/fastboot/fb_command.c: fastboot_data_reset() does not clear image_size"
    grep -qF 'env_set_hex("filesize", 0);' "$dir/drivers/fastboot/fb_command.c" ||
        die "$dir/drivers/fastboot/fb_command.c: fastboot_data_reset() does not clear filesize"
    fb_cmd="$dir/drivers/fastboot/fb_command.c"
    fb_cmd_body=$(awk '/^void fastboot_multiresponse\(.*\)$/ { f = 1 } f { print } f && /^}$/ { exit }' "$fb_cmd")
    [ -n "$fb_cmd_body" ] || die "$fb_cmd: fastboot_multiresponse() is missing"
    fb_ovf_body=$(printf '%s\n' "$fb_cmd_body" | awk '/if \(ret == -ENOSPC\) \{/ { f = 1 } f && /else if \(ret < 0\)/ { exit } f { print }')
    [ -n "$fb_ovf_body" ] || die "$fb_cmd: fastboot_multiresponse() is missing the -ENOSPC branch"
    for snippet in \
        'console_record_reset();' \
        'Console record overflowed; buffer cleared'
    do
        case "$fb_ovf_body" in
            *"$snippet"*) ;;
            *) die "$fb_cmd: -ENOSPC oem console recovery is missing: $snippet" ;;
        esac
    done
    getvar="$dir/drivers/fastboot/fb_getvar.c"
    [ -f "$getvar" ] || die "$dir: drivers/fastboot/fb_getvar.c is missing"
    getvar_body=$(awk '/^static void getvar_current_slot\(.*\)$/ { f = 1 } f { print } f && /^}$/ { exit }' "$getvar")
    [ -n "$getvar_body" ] || die "$getvar: getvar_current_slot() is missing"
    for snippet in \
        'env_get("fastboot.current-slot")' \
        'fastboot.current-slot' \
        'if (slot && slot[0])' \
        'fastboot_okay("a", response)'
    do
        case "$getvar_body" in
            *"$snippet"*) ;;
            *) die "$getvar: getvar_current_slot() is missing active-slot lookup or a fallback: $snippet" ;;
        esac
    done
    for decl in 'void fastboot_data_reset(void);' 'void fastboot_usb_poll(void);'; do
        grep -qF "$decl" "$dir/include/fastboot.h" ||
            die "$dir/include/fastboot.h: missing declaration: $decl"
    done
    grep -qF 'fastboot_usb_poll();' "$dir/drivers/usb/gadget/f_mass_storage.c" ||
        die "$dir/drivers/usb/gadget/f_mass_storage.c: no fastboot_usb_poll() call"
    grep -qF 'fastboot_usb_poll();' "$dir/cmd/usb_mass_storage.c" ||
        die "$dir/cmd/usb_mass_storage.c: no fastboot_usb_poll() call"
    if ! grep -qF 'fastboot_usb_poll();' "$dir/drivers/fastboot/fb_usb.c" 2>/dev/null &&
       ! grep -qF 'fastboot_usb_poll();' "$dir/cmd/fastboot.c" 2>/dev/null; then
        die "$dir: no fastboot USB service loop calls fastboot_usb_poll()"
    fi
    gpt="$dir/cmd/gpt.c"
    [ -f "$gpt" ] || die "$dir: cmd/gpt.c is missing"
    for snippet in \
        'U_BOOT_CMD(slot_mark_successful, 4, 1, do_slot_mark_successful,' \
        '#define SLOT_GPT_BLKSZ' \
        '#define SLOT_GPT_HEADER_SIZE' \
        '#define SLOT_GPT_ENTRY_SIZE' \
        '#define SLOT_GPT_ATTR_PRIORITY' \
        '#define SLOT_GPT_ATTR_ACTIVE' \
        '#define SLOT_GPT_ATTR_SUCCESSFUL' \
        '#define SLOT_GPT_ATTR_UNBOOTABLE' \
        'slot_gpt_check_header(cmd, ph, "primary", 1,' \
        'slot_gpt_check_header(cmd, bh, "backup", disk_last_lba, 1,' \
        'memcmp(g->ent_p, g->ent_b, entry_bytes)' \
        'err = slot_gpt_read(&g, "slot_mark_successful", argv[1], argv[2]);' \
        'slot_gpt_attr_set(target_p, new_attr);' \
        'slot_gpt_attr_set(target_b, new_attr);' \
        'blk_dwrite(g.desc, g.pri_lba, g.entry_blocks, g.ent_p)' \
        'blk_dwrite(g.desc, 1, 1, g.hdr_p)' \
        'blk_dwrite(g.desc, g.bak_lba, g.entry_blocks, g.ent_b)' \
        'blk_dwrite(g.desc, g.disk_last_lba, 1, g.hdr_b)' \
        'memcmp(ent_r, g.ent_p, g.ent_size) != 0' \
        'memcmp(ent_r, g.ent_b, g.ent_size) != 0' \
        'primary GPT entries read-back mismatch' \
        'backup GPT entries read-back mismatch' \
        'primary GPT header read-back mismatch' \
        'backup GPT header read-back mismatch' \
        'boot_%c is marked unbootable' \
        'running slot %c does not match the active GPT slot' \
        'active boot_%c has priority 0'
    do
        grep -qF "$snippet" "$gpt" ||
            die "$gpt: missing slot_mark_successful check: $snippet"
    done
    for fn in slot_gpt_read; do
        body=$(awk -v name="$fn" 'index($0, " " name "(") > 0 { f = 1 } f { print } f && /^}$/ { exit }' "$gpt")
        [ -n "$body" ] || die "$gpt: $fn() is missing"
        case "$body" in
            *blk_dwrite*) die "$gpt: $fn must not write the device" ;;
        esac
    done
}

check_env() { # check_env <fp5.env>
    [ "$#" -eq 1 ] || die "internal check-env needs one file"
    file=$1
    [ -f "$file" ] || die "$file: not a file"
    for page in main bootopts comms settings; do
        grep -q "^menu_focus_${page}=0$" "$file" ||
            die "$file: menu_focus_${page} is not initialized to 0"
    done
    grep -q '^menu_draw_main=setenv bootmenu_default ${menu_focus_main};' "$file" ||
        die "$file: the Main page does not publish its focus memory"
    grep -q '^menu_draw_bootopts=setenv bootmenu_default ${menu_focus_bootopts};' "$file" ||
        die "$file: the Boot Menu page does not publish its focus memory"
    grep -q '^menu_draw_comms=setenv bootmenu_default ${menu_focus_comms};' "$file" ||
        die "$file: the Communications page does not publish its focus memory"
    grep -q '^menu_draw_settings=setenv bootmenu_default ${menu_focus_settings};' "$file" ||
        die "$file: the Settings page does not publish its focus memory"
    grep -q '^menu_labels=.*menu_focus_main 0;.*menu_focus_main 1;' "$file" ||
        die "$file: the two Main boot entries do not store their focus indices"
    grep -q '^menu_dets=.*menu_focus_main ${menu_n};' "$file" ||
        die "$file: a detected Main entry does not store its focus index"
    grep -q '^menu_tail=.*menu_focus_main ${menu_n};.*menu_focus_main ${menu_n};.*menu_focus_main ${menu_n};.*menu_focus_main ${menu_n};' "$file" ||
        die "$file: the fixed Main entries do not store their focus indices"
    grep -q '^menu_tail=.*"Communications=.*"Settings=.*"Reboot=.*"Power Off=' "$file" ||
        die "$file: the fixed Main entries are not Communications, Settings, Reboot and Power Off"
    if grep -q '^menu_tail=.*Universal Mass Storage' "$file"; then
        die "$file: the Main page still lists Universal Mass Storage"
    fi
    grep -q '^menu_draw_bootopts=.*menu_focus_bootopts 0;.*menu_focus_bootopts 1;.*menu_focus_bootopts 2;' "$file" ||
        die "$file: the Boot Menu entries do not store their focus indices"
    grep -q '^menu_draw_comms=.*menu_focus_comms 0;.*menu_focus_comms 1;.*menu_focus_comms 2;.*menu_focus_comms 3;' "$file" ||
        die "$file: the Communications entries do not store their focus indices"
    grep -q '^menu_draw_settings=.*menu_focus_settings 0;.*menu_focus_settings 1;.*menu_focus_settings 2;.*menu_focus_settings 3;.*menu_focus_settings 4;.*menu_focus_settings 5;' "$file" ||
        die "$file: the Settings entries do not store their focus indices"
    grep -q '^menu_draw_bootopts=.*bootmenu_3 "Back=setenv menu_focus_bootopts 0; setenv menu_back main"' "$file" ||
        die "$file: the Boot Menu Back entry does not reset its focus memory"
    grep -q '^menu_draw_comms=.*bootmenu_4 "Back=setenv menu_focus_comms 0; setenv menu_back main"' "$file" ||
        die "$file: the Communications Back entry does not reset its focus memory"
    grep -q '^menu_draw_settings=.*bootmenu_6 "Back=setenv menu_focus_settings 0; setenv menu_back main"' "$file" ||
        die "$file: the Settings Back entry does not reset its focus memory"
    if grep -Eq '^(menu_focus_ums|menu_draw_ums|ums_selected)=' "$file"; then
        die "$file: removed UMS page definitions are still present"
    fi
    grep -q '^menu_draw_settings=.*UMS Device: ${ums_dev_name}' "$file" ||
        die "$file: the Settings page does not show the UMS Device entry"
    grep -q '^menu_draw_settings=.*Fastboot + UMS on Startup: ${fastboot_name}' "$file" ||
        die "$file: the Settings page does not show the Fastboot + UMS on Startup entry"
    grep -q '^menu_draw_comms=.*bootmenu_3 "Fastboot + UMS (${ums_dev_name})=' "$file" ||
        die "$file: the Communications page does not show Fastboot + UMS at index 3"
    if grep -q '^menu_draw_comms=.*"Fastboot=' "$file"; then
        die "$file: the Communications page still lists standalone Fastboot"
    fi
    for snippet in \
        'fastboot_part_list=echo' \
        'part list mmc 2 fb_parts' \
        'part name mmc 2 0x${fb_v} fb_name' \
        'part size mmc 2 0x${fb_v} fb_size'
    do
        grep -qF "$snippet" "$file" ||
            die "$file: the fastboot partition-list helper is missing: $snippet"
    done
    grep -q '^console_log_filter=log filter-remove -a; log filter-add -D -f drivers/power/regulator/qcom-rpmh-regulator.c -L warning; log filter-add -D -f drivers/usb/dwc3/gadget.c -l err; log filter-add -A -l warning$' "$file" ||
        die "$file: the console log filter helper is missing or changed"
    grep -q '^boot_setup=run console_log_filter; run slot_detect; run slot_mark; run cfg_locate;' "$file" ||
        die "$file: boot_setup does not run console_log_filter, slot_detect and slot_mark in order"
    for snippet in \
        'slot_abl=setenv abl_pick; setenv abl_suffix; setenv abl_chain; setenv abl_cmdline;' \
        'slot_decide=setenv uboot_slot; setenv both_uboot; setenv slot_source image; setenv abl_chain;' \
        'if test -n "${both_uboot}"; then run slot_abl; else if test -n "${uboot_slot}"; then run slot_abl; fi; fi' \
        'if test -n "${abl_pick}"; then if test -n "${both_uboot}"; then if test -n "${abl_chain}"; then setenv slot_source chainload; else setenv slot_source cmdline; fi; setenv uboot_slot ${abl_pick}; else if test "${uboot_slot}" = "${abl_pick}"; then if test -n "${abl_chain}"; then setenv slot_source chainload; else setenv slot_source cmdline; fi; fi; fi; fi' \
        'if test "${abl_t}" = "androidboot.u-boot-chainloaded=1"; then setenv abl_chain 1; fi' \
        'if test "${ub_kind}" = "uboot"; then setenv bootargs "${bootargs} androidboot.u-boot-chainloaded=1"; fi' \
        'slot_boot_v2=scsi read ${boot_addr_r} ${ub_blk} ${ub_cnt}; setenv cls_probe ${boot_addr_r}; run slot_class; setenv ub_kind ${kind};'
    do
        grep -qF "$snippet" "$file" ||
            die "$file: slot_decide does not classify a chainloaded U-Boot or require matching ABL cmdline evidence for single and both U-Boot slots: $snippet"
    done
    slot_mark_line='slot_mark=setenv slot_mark_status; if test "${slot_source}" = "cmdline"; then if test -n "${abl_pick}"; then if test "${uboot_slot}" = "${abl_pick}"; then if test -n "${a_dev}"; then if test "${a_dev}" = "${b_dev}"; then if slot_mark_successful scsi ${a_dev} ${uboot_slot}; then setenv slot_mark_status ok; else setenv slot_mark_status failed; fi; fi; fi; fi; fi; fi'
    grep -qF "$slot_mark_line" "$file" ||
        die "$file: the guarded slot_mark helper is missing or changed"
    slot_mark_notice='slot_mark_notice=if test "${slot_mark_status}" = failed; then echo "GPT slot mark failed; ABL retry countdown continues"; fi'
    grep -qF "$slot_mark_notice" "$file" ||
        die "$file: the slot_mark failure notice helper is missing or changed"
    fastboot_slot='fastboot_slot=setenv fastboot.current-slot a; if test "${uboot_slot}" = B; then setenv fastboot.current-slot b; fi'
    grep -qxF "$fastboot_slot" "$file" ||
        die "$file: the fastboot current-slot helper is missing or changed"
    grep -q '^slot_decide=.*; run fastboot_slot$' "$file" ||
        die "$file: slot_decide does not run fastboot_slot last"
    for loc in boot_splash boot_loading menucmd fastboot_start fastboot_ums_start; do
        grep -q "^${loc}=.*run slot_mark_notice" "$file" ||
            die "$file: $loc does not print the slot_mark failure notice after its draw"
    done
    grep -q '^fastboot_start=run console_log_filter; setenv stdout vidconsole;' "$file" ||
        die "$file: fastboot_start does not run console_log_filter first"
    grep -q '^fastboot_ums_start=run console_log_filter; setenv stdout vidconsole;' "$file" ||
        die "$file: fastboot_ums_start does not run console_log_filter first"
    grep -q '^fastboot_ums_start=.*run ums_select;' "$file" ||
        die "$file: fastboot_ums_start does not use ums_select"
    grep -q '^fastboot_ums_start=.*if test -n "${ums_missing}"; then echo "${ums_missing}; starting fastboot only"; echo "Fastboot: USB - press any key when done"; else echo "Fastboot + UMS: press any key when done";' "$file" ||
        die "$file: fastboot_ums_start does not print the missing-UMS fastboot-only message"
    grep -qF 'fastboot_ums 0 ${ums_devtype} ${ums_devarg}; echo "Fastboot stopped"; run fastboot_drain' "$file" ||
        die "$file: fastboot_ums_start does not always start fastboot_ums (fastboot-only with no UMS device)"
    grep -q '^boot_auto=run boot_setup; if test "${cfg_fastbooton}" = 1; then run boot_fastboot_ums;' "$file" ||
        die "$file: boot_auto does not run boot_fastboot_ums first when Fastboot + UMS on Startup is enabled"
    grep -q '^boot_fastboot_ums=.*run fastboot_drain; run fastboot_ums_start; run menucmd$' "$file" ||
        die "$file: boot_fastboot_ums does not run fastboot_ums_start"
    grep -q '^cfg_names_ums=setenv ums_dev_name MMC; if test "${cfg_umsdev}" = 1; then setenv ums_dev_name UFS; fi$' "$file" ||
        die "$file: the UMS Device name helper is missing or changed"
    grep -q '^cfg_cycle_ums=if test "${cfg_umsdev}" = 1; then setenv cfg_umsdev 0; else setenv cfg_umsdev 1; fi; run cfg_save$' "$file" ||
        die "$file: the UMS Device toggle is missing or changed"
    for snippet in \
        'if itest ${q7} -le 7' \
        'setexpr q8 ${q7} % 0x4' \
        'setexpr cfg_umsdev ${q7} / 0x4' \
        'setexpr cfg_umsbit ${cfg_umsdev} * 0x4' \
        'setexpr cfg_bits ${cfg_bits} + ${cfg_umsbit}'
    do
        grep -qF "$snippet" "$file" ||
            die "$file: the UMS Device record field is missing: $snippet"
    done
    grep -q '^ums_select=.*setenv ums_devtype scsi;.*setenv ums_devtype mmc;' "$file" ||
        die "$file: the shared UMS selector helper is missing or changed"
    grep -qF 'fastboot_ums 0 ${ums_devtype} ${ums_devarg}' "$file" ||
        die "$file: fastboot_ums_start does not start the selected composite gadget"
}

# --- Android boot image v2 packer -----------------------------------------
#
# Layout of <out>:
#   block 0x0000  Android boot image v2: header, gzip(u-boot-nodtb.bin), FP5 DTB
#   offset 0x400000  FP5L header + gzip(loading.bmp), fourth argument
#   offset 0x500000  FP5L header + gzip(splash.bmp), fifth argument
#   offset 0x600000  FP5L header + gzip(fastboot.bmp), sixth argument
#   offset 0x700000  FP5A header + gzip(boot.img, vendor_boot.img, dtbo.img),
#                    seventh, eighth and ninth arguments
#
# No screen image is compiled into u-boot-nodtb.bin.  The FP5L blobs are
# written at 4/5/6 MiB for the environment's loading, splash and fastboot
# readers; the FP5A payload at 7 MiB is always written from the three
# Android images (android/ by default) and is used by the Embedded boot flow.
# The header is the packed struct andr_boot_img_hdr_v0 from
# deps/u-boot/include/android_image.h (AOSP bootimg.h): 1660 bytes,
# page_size 4096, kernel/ramdisk/dtb page aligned.

le32() {
    printf "$(printf '\\%03o\\%03o\\%03o\\%03o' \
        $(($1 & 255)) $((($1 >> 8) & 255)) $((($1 >> 16) & 255)) $((($1 >> 24) & 255)))"
}

le64() {
    le32 $(($1 & 4294967295))
    le32 $(($1 >> 32))
}

zeros() {
    dd if=/dev/zero bs=1 count="$1" 2>/dev/null
}

pad_to() { # pad_to <file> <target-size>
    cur=$(wc -c < "$1")
    [ "$cur" -le "$2" ] || die "$1 exceeds $2 bytes"
    zeros $(( $2 - cur )) >> "$1"
}

pack_image() {
    case $# in
        9) ;;
        *) die "internal pack-image needs 9 arguments" ;;
    esac

    kernel=$1
    dtb=$2
    out=$3
    loading=$4
    splash=$5
    fastboot=$6
    boot_embed=$7
    vendor_embed=$8
    dtbo_embed=$9

    for f in "$kernel" "$dtb"; do
        [ -f "$f" ] && [ -s "$f" ] || die "missing or empty build input: $f"
    done

    if [ -z "$boot_embed" ] || [ -z "$vendor_embed" ] || [ -z "$dtbo_embed" ]; then
        die "embedded Android images must be given as a complete set (boot, vendor_boot and dtbo together)"
    fi

    PAGE=4096
    HEADER_SIZE=1660
    KERNEL_ADDR=32768            # 0x00008000
    RAMDISK_ADDR=0               # no ramdisk section in this boot image
    DTB_ADDR=32505856            # 0x01f00000
    TAGS_ADDR=256                # 0x00000100
    LOADING_OFF=4194304          # 0x400000, before the 80 MiB settings block
    LOADING_HDR=16               # FP5L, version, gzip size, reserved
    LOADING_MAX=1048560          # 1 MiB slot less the 16-byte FP5L header
    SPLASH_OFF=5242880           # 0x500000, one 1 MiB slot after loading
    SPLASH_HDR=16
    SPLASH_MAX=1048560
    FASTBOOT_OFF=6291456         # 0x600000, one 1 MiB slot after splash
    FASTBOOT_HDR=16
    FASTBOOT_MAX=1048560
    EMBED_HDR=4096               # FP5A header, then 4 KiB aligned payloads
    # ABL reads the boot security patch from vbmeta_a; os_version stays 0.
    OS_VERSION=0

    PACK_TMP="$out.parts"
    rm -rf "$PACK_TMP"
    mkdir -p "$PACK_TMP"
    trap 'rm -rf "$PACK_TMP"' EXIT

    gzip -9 -n -c "$kernel" > "$PACK_TMP/kernel"
    cp "$dtb" "$PACK_TMP/dtb"
    ks=$(wc -c < "$PACK_TMP/kernel")
    ds=$(wc -c < "$PACK_TMP/dtb")

    {
        printf 'ANDROID!'
        le32 "$ks";      le32 $KERNEL_ADDR      # kernel_size, kernel_addr
        le32 0;          le32 $RAMDISK_ADDR     # ramdisk_size, ramdisk_addr
        le32 0;          le32 0                 # second_size, second_addr
        le32 $TAGS_ADDR;                        # tags_addr
        le32 $PAGE                              # page_size
        le32 2;                                 # header_version
        le32 $OS_VERSION;                       # os_version
        printf 'fp5-uboot\000\000\000\000\000\000\000'
        zeros $((512 + 32 + 1024))               # cmdline, id, extra_cmdline
        le32 0;                                 # recovery_dtbo_size
        le64 0;                                 # recovery_dtbo_offset
        le32 $HEADER_SIZE
        le32 "$ds";      le32 $DTB_ADDR         # dtb_size, dtb_addr
        le32 0                                  # dtb_addr high word
    } > "$PACK_TMP/header"

    pad_to "$PACK_TMP/header" $PAGE
    pad_to "$PACK_TMP/kernel" $(( (ks + PAGE - 1) / PAGE * PAGE ))
    pad_to "$PACK_TMP/dtb" $(( (ds + PAGE - 1) / PAGE * PAGE ))

    cat "$PACK_TMP/header" "$PACK_TMP/kernel" "$PACK_TMP/dtb" > "$out"

    image_size=$(( PAGE + (ks + PAGE - 1) / PAGE * PAGE + (ds + PAGE - 1) / PAGE * PAGE ))
    if [ -n "$loading" ]; then
        lsz=$(wc -c < "$loading")
        [ "$lsz" -gt 0 ] || die "$loading is empty"
        [ "$lsz" -le "$LOADING_MAX" ] ||
            die "$loading gzip is $lsz bytes, limit is $LOADING_MAX"
        pad_to "$out" "$LOADING_OFF"
        {
            printf 'FP5L'
            le32 1                              # version
            le32 "$lsz"                         # gzip bytes
            le32 0                              # reserved
        } >> "$out"
        cat "$loading" >> "$out"
        image_size=$(( LOADING_OFF + LOADING_HDR + lsz ))
    fi
    if [ -n "$splash" ]; then
        [ -n "$loading" ] || die "a splash blob needs the loading blob first"
        ssz=$(wc -c < "$splash")
        [ "$ssz" -gt 0 ] || die "$splash is empty"
        [ "$ssz" -le "$SPLASH_MAX" ] ||
            die "$splash gzip is $ssz bytes, limit is $SPLASH_MAX"
        pad_to "$out" "$SPLASH_OFF"
        {
            printf 'FP5L'
            le32 1
            le32 "$ssz"
            le32 0
        } >> "$out"
        cat "$splash" >> "$out"
        image_size=$(( SPLASH_OFF + SPLASH_HDR + ssz ))
    fi
    if [ -n "$fastboot" ]; then
        [ -n "$splash" ] ||
            die "a fastboot blob needs the loading and splash blobs first"
        fbsz=$(wc -c < "$fastboot")
        [ "$fbsz" -gt 0 ] || die "$fastboot is empty"
        [ "$fbsz" -le "$FASTBOOT_MAX" ] ||
            die "$fastboot gzip is $fbsz bytes, limit is $FASTBOOT_MAX"
        pad_to "$out" "$FASTBOOT_OFF"
        {
            printf 'FP5L'
            le32 1
            le32 "$fbsz"
            le32 0
        } >> "$out"
        cat "$fastboot" >> "$out"
        image_size=$(( FASTBOOT_OFF + FASTBOOT_HDR + fbsz ))
    fi
    for f in "$boot_embed" "$vendor_embed" "$dtbo_embed"; do
        [ -f "$f" ] && [ -s "$f" ] || die "missing or empty image: $f"
    done
    [ "$(dd if="$boot_embed" bs=1 count=8 2>/dev/null)" = "ANDROID!" ] ||
        die "$boot_embed is not an Android boot image"
    [ "$(dd if="$vendor_embed" bs=1 count=8 2>/dev/null)" = "VNDRBOOT" ] ||
        die "$vendor_embed is not a vendor_boot image"
    [ "$(od -An -tx1 -N4 "$dtbo_embed" | tr -d ' \n')" = "d7b7ab1e" ] ||
        die "$dtbo_embed is not a DTBO image"
    gzip -9 -n -c "$boot_embed" > "$PACK_TMP/boot.gz"
    gzip -9 -n -c "$vendor_embed" > "$PACK_TMP/vendor_boot.gz"
    gzip -9 -n -c "$dtbo_embed" > "$PACK_TMP/dtbo.gz"
    braw=$(wc -c < "$boot_embed")
    vraw=$(wc -c < "$vendor_embed")
    draw=$(wc -c < "$dtbo_embed")
    bgz=$(wc -c < "$PACK_TMP/boot.gz")
    vgz=$(wc -c < "$PACK_TMP/vendor_boot.gz")
    dgz=$(wc -c < "$PACK_TMP/dtbo.gz")
    boff=$EMBED_HDR
    voff=$(( (boff + bgz + 4095) / 4096 * 4096 ))
    doff=$(( (voff + vgz + 4095) / 4096 * 4096 ))
    {
        printf 'FP5A'
        le32 1                              # version
        le32 "$EMBED_HDR"                   # header size
        le32 0                              # reserved
        le32 "$boff"; le32 "$bgz"           # boot offset, gzip bytes
        le32 "$voff"; le32 "$vgz"           # vendor_boot offset, gzip bytes
        le32 "$doff"; le32 "$dgz"           # dtbo offset, gzip bytes
        le32 "$braw"; le32 "$vraw"; le32 "$draw" # raw sizes
    } > "$PACK_TMP/embed-header"
    pad_to "$PACK_TMP/embed-header" "$EMBED_HDR"
    pad_to "$out" "$EMBED_OFF"
    cat "$PACK_TMP/embed-header" >> "$out"
    cat "$PACK_TMP/boot.gz" >> "$out"
    pad_to "$out" $(( EMBED_OFF + voff ))
    cat "$PACK_TMP/vendor_boot.gz" >> "$out"
    pad_to "$out" $(( EMBED_OFF + doff ))
    cat "$PACK_TMP/dtbo.gz" >> "$out"
    image_size=$(( EMBED_OFF + doff + dgz ))
    printf 'kernel  %10s bytes gzip\n' "$ks"
    printf 'dtb     %10s bytes\n' "$ds"
    printf 'header  %10s bytes used, one %s-byte page\n' "$HEADER_SIZE" "$PAGE"
    if [ -n "$loading" ]; then
        printf 'loading %10s bytes gzip at %s\n' "$lsz" "$LOADING_OFF"
    fi
    if [ -n "$splash" ]; then
        printf 'splash  %10s bytes gzip at %s\n' "$ssz" "$SPLASH_OFF"
    fi
    if [ -n "$fastboot" ]; then
        printf 'fastboot %10s bytes gzip at %s\n' "$fbsz" "$FASTBOOT_OFF"
    fi
    printf 'embedded boot %s bytes (%s gzip), vendor %s bytes (%s gzip), dtbo %s bytes (%s gzip) at %s\n' \
        "$braw" "$bgz" "$vraw" "$vgz" "$draw" "$dgz" "$EMBED_OFF"
    printf 'image   %10s bytes\n' "$image_size"
    printf 'out     %10s bytes -> %s\n' "$(wc -c < "$out")" "$out"
}

if [ "$#" -gt 0 ]; then
    case "$1" in
        __check_bmp) shift; check_bmp "$@"; exit 0 ;;
        __image_kind) shift; image_kind "$@"; exit 0 ;;
        __check_imagemagick) shift; check_imagemagick "$@"; exit 0 ;;
        __convert_image) shift; convert_image "$@"; exit 0 ;;
        __gzip_image) shift; gzip_image "$@"; exit 0 ;;
        __check_image) shift; check_image "$@"; exit 0 ;;
        __check_config) shift; check_config "$@"; exit 0 ;;
        __check_uboot_src) shift; check_uboot_src "$@"; exit 0 ;;
        __check_env) shift; check_env "$@"; exit 0 ;;
        __pack_image) shift; pack_image "$@"; exit 0 ;;
    esac
fi

# --- public command-line interface ----------------------------------------

boot=
vendor=
dtbo=
loading=
fastboot=
splash=
jobs=
uboot_release=OFF

while [ "$#" -gt 0 ]; do
    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;
        -b|--boot)
            [ "$#" -ge 2 ] || die "option $1 needs a file"
            [ -n "$2" ] || die "option $1 needs a file"
            boot=$2
            shift 2
            ;;
        --boot=*)
            boot=${1#*=}
            [ -n "$boot" ] || die "option --boot needs a file"
            shift
            ;;
        -v|--vendor)
            [ "$#" -ge 2 ] || die "option $1 needs a file"
            [ -n "$2" ] || die "option $1 needs a file"
            vendor=$2
            shift 2
            ;;
        --vendor=*)
            vendor=${1#*=}
            [ -n "$vendor" ] || die "option --vendor needs a file"
            shift
            ;;
        -d|--dtbo)
            [ "$#" -ge 2 ] || die "option $1 needs a file"
            [ -n "$2" ] || die "option $1 needs a file"
            dtbo=$2
            shift 2
            ;;
        --dtbo=*)
            dtbo=${1#*=}
            [ -n "$dtbo" ] || die "option --dtbo needs a file"
            shift
            ;;
        -l|--loading)
            [ "$#" -ge 2 ] || die "option $1 needs a file"
            loading=$2
            shift 2
            ;;
        --loading=*)
            loading=${1#*=}
            shift
            ;;
        -f|--fastboot)
            [ "$#" -ge 2 ] || die "option $1 needs a file"
            fastboot=$2
            shift 2
            ;;
        --fastboot=*)
            fastboot=${1#*=}
            shift
            ;;
        -s|--splash)
            [ "$#" -ge 2 ] || die "option $1 needs a file"
            splash=$2
            shift 2
            ;;
        --splash=*)
            splash=${1#*=}
            shift
            ;;
        --release)
            uboot_release=ON
            shift
            ;;
        --master|--git)
            uboot_release=OFF
            shift
            ;;
        -j|--jobs)
            [ "$#" -ge 2 ] || die "option $1 needs a number"
            jobs=$2
            shift 2
            ;;
        --jobs=*)
            jobs=${1#*=}
            shift
            ;;
        --)
            shift
            break
            ;;
        -*)
            die "unknown option: $1"
            ;;
        *)
            die "unexpected argument: $1"
            ;;
    esac
done
[ "$#" -eq 0 ] || die "unexpected argument: $1"

if [ -n "$boot" ] || [ -n "$vendor" ] || [ -n "$dtbo" ]; then
    given=
    missing=
    [ -z "$boot" ] || given="${given}${given:+, }--boot"
    [ -z "$vendor" ] || given="${given}${given:+, }--vendor"
    [ -z "$dtbo" ] || given="${given}${given:+, }--dtbo"
    [ -n "$boot" ] || missing="${missing}${missing:+, }--boot"
    [ -n "$vendor" ] || missing="${missing}${missing:+, }--vendor"
    [ -n "$dtbo" ] || missing="${missing}${missing:+, }--dtbo"
    if [ -n "$missing" ]; then
        die "Android partition images must be given as a complete set (--boot boot, --vendor vendor_boot and --dtbo dtbo together): given $given; missing $missing"
    fi
fi
if [ -n "$jobs" ]; then
    case "$jobs" in
        ''|*[!0-9]*) die "--jobs must be a positive integer" ;;
    esac
    [ "$jobs" -gt 0 ] || die "--jobs must be a positive integer"
else
    jobs=$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)
fi

check_file() {
    [ -f "$1" ] || die "file not found: $1"
    [ -r "$1" ] || die "file is not readable: $1"
    [ -s "$1" ] || die "file is empty: $1"
}

for name in boot vendor dtbo loading fastboot splash; do
    case "$name" in
        boot) value=$boot ;;
        vendor) value=$vendor ;;
        dtbo) value=$dtbo ;;
        loading) value=$loading ;;
        fastboot) value=$fastboot ;;
        splash) value=$splash ;;
    esac
    if [ -n "$value" ]; then
        check_file "$value"
        value=$(abs_path "$value") || die "cannot resolve path: $value"
        case "$name" in
            boot) boot=$value ;;
            vendor) vendor=$value ;;
            dtbo) dtbo=$value ;;
            loading) loading=$value ;;
            fastboot) fastboot=$value ;;
            splash) splash=$value ;;
        esac
    fi
done

command -v cmake >/dev/null 2>&1 || die "cmake is required but was not found"

if [ -e "$BUILD_DIR" ]; then
    rm -rf "$BUILD_DIR"
fi

set -- -S "$PROJECT_DIR" -B "$BUILD_DIR" "-DUBOOT_RELEASE=$uboot_release" "-DFP5_JOBS=$jobs"
[ -z "$boot" ] || set -- "$@" "-DFP5_BOOT_IMAGE=$boot"
[ -z "$vendor" ] || set -- "$@" "-DFP5_VENDOR_BOOT_IMAGE=$vendor"
[ -z "$dtbo" ] || set -- "$@" "-DFP5_DTBO_IMAGE=$dtbo"
[ -z "$loading" ] || set -- "$@" "-DFP5_LOADING_IMAGE=$loading"
[ -z "$fastboot" ] || set -- "$@" "-DFP5_FASTBOOT_IMAGE=$fastboot"
[ -z "$splash" ] || set -- "$@" "-DFP5_SPLASH_IMAGE=$splash"

cmake "$@"
cmake --build "$BUILD_DIR" --parallel "$jobs"

image="$BUILD_DIR/u-boot-fp5-boot.img"
[ -s "$image" ] || die "build finished without $image"
size=$(wc -c < "$image")
printf 'Built %s (%s bytes)\n' "$image" "$size"
