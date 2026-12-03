#!/bin/sh
# Pack the built U-Boot into an Android boot image v2.
#
# Layout of <out> (PROJECT.md §9):
#   block 0x0000  Android boot image v2: header, gzip(u-boot-nodtb.bin), FP5 DTB
#   offset 0x400000  FP5L header + gzip(loading.bmp), optional fourth argument
#   offset 0x500000  FP5L header + gzip(splash.bmp), optional fifth argument
#
# No image is compiled into u-boot-nodtb.bin.  The post-delay loading PNG and
# the Auto-Boot splash PNG are converted and gzipped by src/build.sh and
# appended here; the environment reads them back with scsi read.  The splash
# blob is drawn only when Auto-Boot is enabled (boot_splash).
#
# The header is the packed struct andr_boot_img_hdr_v0 from
# deps/u-boot/include/android_image.h (AOSP bootimg.h): total 1660 bytes,
# page_size 4096, kernel/ramdisk/dtb page aligned.
set -eu

usage() {
    echo "usage: android_pack.sh <u-boot-nodtb.bin> <u-boot.dtb> <out.img> [loading.bmp.gz [splash.bmp.gz]]" >&2
    exit 2
}
if [ "$#" -lt 3 ] || [ "$#" -gt 5 ]; then
    usage
fi

kernel=$1
dtb=$2
out=$3
loading=${4:-}
splash=${5:-}

PAGE=4096
HEADER_SIZE=1660
KERNEL_ADDR=32768            # 0x00008000
RAMDISK_ADDR=0               # no ramdisk section in this boot image
DTB_ADDR=32505856            # 0x01f00000
TAGS_ADDR=256                # 0x00000100, matching the old working image
LOADING_OFF=4194304          # 0x400000, before the 80 MiB settings block
LOADING_HDR=16               # FP5L, version, gzip size, reserved
LOADING_MAX=1048560          # 1 MiB slot less the 16-byte FP5L header
SPLASH_OFF=5242880           # 0x500000, one 1 MiB slot after the loading blob
SPLASH_HDR=16                # FP5L, version, gzip size, reserved
SPLASH_MAX=1048560           # 1 MiB slot less the 16-byte FP5L header
# ABL sends the keymaster TA its boot state from the header of the image it
# loads, which on a power-on is this one, U-Boot on slot a
# (VerifiedBoot.c:1405-1441): SystemVersion = (os_version & 0xFFFFF800) >> 11,
# and SystemSecurityLevel comes from the loaded slot's vbmeta property
# com.android.build.boot.security_patch whenever KeyMasterGetDateSupport is
# true, falling back to os_version & 0x7FF only when that property is absent.
# Measured on this phone 2026-11-27: the flashed U-Boot image carries
# os_version = 0x00000000 and Android 17 still boots and mounts /data, because
# vbmeta_a supplies the patch level.  The field is therefore left zero, so a
# rebuilt U-Boot needs no Android-version constant; the requirement is that
# vbmeta_a carries the installed Android's security_patch property (erasing it
# would make ABL fall back to this zero and break the /data key).
OS_VERSION=0                  # ABL takes the patch level from vbmeta_a
TMP="$out.parts"

# Little-endian integer as raw bytes (printf understands octal escapes).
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
pad_to() { # pad_to <file> <multiple-of-page size>
    cur=$(wc -c < "$1")
    [ "$cur" -le "$2" ] || { echo "android_pack: $1 exceeds $2 bytes" >&2; exit 1; }
    zeros $(( $2 - cur )) >> "$1"
}

rm -rf "$TMP"
mkdir -p "$TMP"
trap 'rm -rf "$TMP"' EXIT

gzip -9 -n -c "$kernel" > "$TMP/kernel"
cp "$dtb" "$TMP/dtb"
ks=$(wc -c < "$TMP/kernel")
ds=$(wc -c < "$TMP/dtb")

{
    printf 'ANDROID!'
    le32 "$ks";      le32 $KERNEL_ADDR      # kernel_size, kernel_addr
    le32 0;          le32 $RAMDISK_ADDR     # ramdisk_size, ramdisk_addr
    le32 0;          le32 0                 # second_size, second_addr
    le32 $TAGS_ADDR;                        # tags_addr
    le32 $PAGE                              # page_size
    le32 2;                                 # header_version
    le32 $OS_VERSION;                       # os_version: zero; ABL reads vbmeta_a
    printf 'fp5-uboot\000\000\000\000\000\000\000'
    zeros $((512 + 32 + 1024))               # cmdline, id, extra_cmdline
    le32 0;                                 # recovery_dtbo_size
    le64 0;                                 # recovery_dtbo_offset
    le32 $HEADER_SIZE
    le32 "$ds";      le32 $DTB_ADDR         # dtb_size, dtb_addr
    le32 0                                  # dtb_addr high word
} > "$TMP/header"

pad_to "$TMP/header" $PAGE
pad_to "$TMP/kernel" $(( (ks + PAGE - 1) / PAGE * PAGE ))
pad_to "$TMP/dtb" $(( (ds + PAGE - 1) / PAGE * PAGE ))

cat "$TMP/header" "$TMP/kernel" "$TMP/dtb" > "$out"

image_size=$(( PAGE + (ks + PAGE - 1) / PAGE * PAGE + (ds + PAGE - 1) / PAGE * PAGE ))
if [ -n "$loading" ]; then
    lsz=$(wc -c < "$loading")
    [ "$lsz" -gt 0 ] || { echo "android_pack: $loading is empty" >&2; exit 1; }
    [ "$lsz" -le "$LOADING_MAX" ] \
        || { echo "android_pack: loading gzip is $lsz bytes, limit is $LOADING_MAX" >&2; exit 1; }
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
    [ -n "$loading" ] \
        || { echo "android_pack: a splash blob needs the loading blob first" >&2; exit 1; }
    ssz=$(wc -c < "$splash")
    [ "$ssz" -gt 0 ] || { echo "android_pack: $splash is empty" >&2; exit 1; }
    [ "$ssz" -le "$SPLASH_MAX" ] \
        || { echo "android_pack: splash gzip is $ssz bytes, limit is $SPLASH_MAX" >&2; exit 1; }
    pad_to "$out" "$SPLASH_OFF"
    {
        printf 'FP5L'
        le32 1                              # version
        le32 "$ssz"                         # gzip bytes
        le32 0                              # reserved
    } >> "$out"
    cat "$splash" >> "$out"
    image_size=$(( SPLASH_OFF + SPLASH_HDR + ssz ))
fi
printf 'kernel  %10s bytes gzip\n' "$ks"
printf 'dtb     %10s bytes\n' "$ds"
printf 'header  %10s bytes used, one %s-byte page\n' "$HEADER_SIZE" "$PAGE"
if [ -n "$loading" ]; then
    printf 'loading %10s bytes gzip at %s\n' "$lsz" "$LOADING_OFF"
fi
if [ -n "$splash" ]; then
    printf 'splash  %10s bytes gzip at %s\n' "$ssz" "$SPLASH_OFF"
fi
printf 'image   %10s bytes\n' "$image_size"
printf 'out     %10s bytes -> %s\n' "$(wc -c < "$out")" "$out"
