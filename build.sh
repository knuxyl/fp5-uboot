#!/bin/sh
# Build the Fairphone 5 U-Boot boot image.
# U-Boot source defaults to ./u-boot; output goes to ./build.
set -eu

HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
UBOOT=${UBOOT_SRC:-"$HERE/u-boot"}
OUT=${OUT:-"$HERE/build"}
JOBS=${JOBS:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)}
CROSS_COMPILE=${CROSS_COMPILE:-}

[ -d "$UBOOT" ] || { echo "missing U-Boot source at $UBOOT" >&2; exit 1; }
UBOOT=$(CDPATH= cd -- "$UBOOT" && pwd)
[ -f "$HERE/fp5.config" ] || { echo "missing $HERE/fp5.config" >&2; exit 1; }
[ -f "$HERE/fp5.env" ] || { echo "missing $HERE/fp5.env" >&2; exit 1; }
[ -f "$HERE/splash.bmp" ] || { echo "missing $HERE/splash.bmp" >&2; exit 1; }
[ -f "$HERE/loading.bmp" ] || { echo "missing $HERE/loading.bmp" >&2; exit 1; }

if [ -z "$CROSS_COMPILE" ]; then
    for c in aarch64-linux-gnu- aarch64-unknown-linux-gnu-; do
        if command -v "${c}gcc" >/dev/null 2>&1; then
            CROSS_COMPILE=$c
            break
        fi
    done
fi
[ -n "$CROSS_COMPILE" ] || { echo "no aarch64 cross compiler found" >&2; exit 1; }

rm -rf "$OUT"
mkdir -p "$OUT"
cp "$HERE/fp5.env" "$OUT/fp5.env"

if ! make -C "$UBOOT" O="$OUT" qcm6490_defconfig qcom-phone.config \
        >"$OUT/defconfig.log" 2>&1; then
    tail -n 40 "$OUT/defconfig.log" >&2
    exit 1
fi
if ! (cd "$OUT" && sh "$UBOOT/scripts/kconfig/merge_config.sh" -m .config \
        "$HERE/fp5.config" >>defconfig.log 2>&1); then
    tail -n 40 "$OUT/defconfig.log" >&2
    exit 1
fi
if ! make -C "$UBOOT" O="$OUT" olddefconfig >>"$OUT/defconfig.log" 2>&1; then
    tail -n 40 "$OUT/defconfig.log" >&2
    exit 1
fi

if ! make -C "$UBOOT" O="$OUT" -j"$JOBS" CROSS_COMPILE="$CROSS_COMPILE" \
        LOGO_BMP="$HERE/splash.bmp" u-boot-nodtb.bin u-boot.dtb \
        >"$OUT/build.log" 2>&1; then
    tail -n 40 "$OUT/build.log" >&2
    exit 1
fi

PAGE=4096
KERNEL_ADDR=32768
DTB_ADDR=32505856
TAGS_ADDR=256
HEADER_SIZE=1660
LOADING_OFF=4194304
LOADING_HDR=16
LOADING_MAX=1048576

le32() {
    printf "$(printf '\\%03o\\%03o\\%03o\\%03o' \
        $(($1 & 255)) $((($1 >> 8) & 255)) \
        $((($1 >> 16) & 255)) $((($1 >> 24) & 255)))"
}

zeros() {
    dd if=/dev/zero bs=1 count="$1" 2>/dev/null
}

pad_to() {
    cur=$(wc -c < "$1")
    [ "$cur" -le "$2" ] || { echo "$1 exceeds $2 bytes" >&2; exit 1; }
    zeros $(( $2 - cur )) >> "$1"
}

gzip -9 -n -c "$OUT/u-boot-nodtb.bin" > "$OUT/kernel.gz"
gzip -9 -n -c "$HERE/loading.bmp" > "$OUT/loading.gz"
ks=$(wc -c < "$OUT/kernel.gz")
ds=$(wc -c < "$OUT/u-boot.dtb")
lsz=$(wc -c < "$OUT/loading.gz")
[ "$lsz" -gt 0 ] && [ "$lsz" -le "$LOADING_MAX" ] \
    || { echo "loading.gz is $lsz bytes (limit $LOADING_MAX)" >&2; exit 1; }

{
    printf 'ANDROID!'
    le32 "$ks"
    le32 "$KERNEL_ADDR"
    le32 0
    le32 0
    le32 0
    le32 0
    le32 "$TAGS_ADDR"
    le32 "$PAGE"
    le32 2
    le32 0
    printf 'fp5-uboot\000\000\000\000\000\000\000'
    zeros $((512 + 32 + 1024))
    le32 0
    le32 0
    le32 0
    le32 "$HEADER_SIZE"
    le32 "$ds"
    le32 "$DTB_ADDR"
    le32 0
} > "$OUT/header"

pad_to "$OUT/header" "$PAGE"
pad_to "$OUT/kernel.gz" $(( (ks + PAGE - 1) / PAGE * PAGE ))
pad_to "$OUT/u-boot.dtb" $(( (ds + PAGE - 1) / PAGE * PAGE ))
cat "$OUT/header" "$OUT/kernel.gz" "$OUT/u-boot.dtb" > "$OUT/fp5-uboot.img"

pad_to "$OUT/fp5-uboot.img" "$LOADING_OFF"
{
    printf 'FP5L'
    le32 1
    le32 "$lsz"
    le32 0
} >> "$OUT/fp5-uboot.img"
cat "$OUT/loading.gz" >> "$OUT/fp5-uboot.img"

image_size=$(( LOADING_OFF + LOADING_HDR + lsz ))
printf 'kernel   %10s bytes (gzip)\n' "$ks"
printf 'dtb      %10s bytes\n' "$ds"
printf 'loading  %10s bytes (gzip)\n' "$lsz"
printf 'image    %10s bytes -> %s\n' "$image_size" "$OUT/fp5-uboot.img"
