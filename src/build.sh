#!/bin/sh
# Build the Fairphone 5 U-Boot image. Every output goes to build/.
# Nothing here writes to the phone, to android/ or to deps/.
#
# Steps: configure the way the working FP5 script does (qcm6490_defconfig then
# qcom-phone.config, then src/fp5.config on top), build only the two files the
# image needs, convert the splash, pack the boot image, run the gates.
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
SRC="$ROOT/src"
TOOLS="$ROOT/tools"
BUILD="$ROOT/build"
UBOOT="$ROOT/deps/u-boot"
UBUILD_SRC="$ROOT/build/uboot-src"
UBUILD="$ROOT/build/uboot"
IMAGE="$BUILD/u-boot-fp5-boot.img"
JOBS=$(nproc 2>/dev/null || echo 4)
CROSS=aarch64-unknown-linux-gnu-
PAGE=4096
EMBED_OFF=6291456          # 0x600000, after the loading/splash blobs
EMBED_HDR=4096             # one 4 KiB FP5A header block
CFG_OFF_BYTES=83886080     # 0x5000 * 4096, the 80 MiB settings block

usage() {
    echo "usage: build.sh [<boot.img> <vendor_boot.img> <dtbo.img>]" >&2
    echo "       all three embedded images, or none at all" >&2
    exit 2
}

embedded=0
boot_img=
vendor_boot_img=
dtbo_img=
if [ "$#" -ne 0 ]; then
    [ "$#" -eq 3 ] || usage
    boot_img=$1
    vendor_boot_img=$2
    dtbo_img=$3
    for f in "$boot_img" "$vendor_boot_img" "$dtbo_img"; do
        [ -f "$f" ] && [ -s "$f" ] || {
            echo "FATAL: embedded image '$f' is missing or empty" >&2
            exit 1
        }
    done
    [ "$(dd if="$boot_img" bs=1 count=8 2>/dev/null || true)" = "ANDROID!" ] \
        || { echo "FATAL: $boot_img is not an Android boot image (ANDROID!)" >&2; exit 1; }
    [ "$(dd if="$vendor_boot_img" bs=1 count=8 2>/dev/null || true)" = "VNDRBOOT" ] \
        || { echo "FATAL: $vendor_boot_img is not a vendor boot image (VNDRBOOT)" >&2; exit 1; }
    [ "$(od -An -tx1 -N4 "$dtbo_img" 2>/dev/null | tr -d ' \n')" = "d7b7ab1e" ] \
        || { echo "FATAL: $dtbo_img is not a DTBO image (magic d7b7ab1e)" >&2; exit 1; }
    embedded=1
fi

fails=0
gate() { # gate <name> <fail count before this gate>
    if [ "$fails" -eq "$2" ]; then printf 'PASS  %s\n' "$1";
    else printf 'FAIL  %s\n' "$1"; fi
}
bad() { printf '  ! %s\n' "$1"; fails=$((fails + 1)); }

# --- tree -------------------------------------------------------------------
# Only the U-Boot trees are wiped: build/ also holds build/rootfs, the Gentoo
# rootfs and its kernel build, which an image rebuild must not delete.
# deps/u-boot stays untouched and no patch is applied to it any more: the tree
# is copied to build/ so the build never writes into the pinned source
# (AGENTS.md §9; PROJECT.md §9). Patches 0001 (DHCP server), 0002, 0004, 0005
# (USB RX length and gadget keepalive) and 0006 (netconsole link) were removed;
# their absence is asserted below.
rm -rf "$UBUILD" "$UBUILD_SRC"
rm -f "$IMAGE"
mkdir -p "$UBUILD" "$UBUILD_SRC"
rsync -a --exclude=.git "$UBOOT/" "$UBUILD_SRC/" \
    || { echo "FATAL: cannot copy deps/u-boot to build/uboot-src"; exit 1; }
# The default environment is a generated copy of src/fp5.env.  An embedded
# build appends one variable, so the same source file drives both layouts and
# the menu has no embedded branch at runtime unless the image was built with
# all three payloads.  The absolute path keeps U-Boot's include rule from
# depending on the source-tree symlink.
ENVFILE="$UBUILD/fp5.env"
cp "$SRC/fp5.env" "$ENVFILE"
if [ "$embedded" = 1 ]; then
    printf '\nembedded_support=1\n' >> "$ENVFILE"
fi
printf 'CONFIG_ENV_DEFAULT_ENV_TEXT_FILE="%s"\n' "$ENVFILE" > "$UBUILD/fp5-env.config"
for p in "$SRC"/patches/u-boot/*.patch; do
    [ -f "$p" ] || continue
    echo "applying $(basename "$p")" >>"$UBUILD/patch.log"
    if ! patch -p1 -d "$UBUILD_SRC" < "$p" >>"$UBUILD/patch.log" 2>&1; then
        cat "$UBUILD/patch.log"
        echo "FATAL: $(basename "$p") did not apply"
        exit 1
    fi
done
# CONFIG_ENV_DEFAULT_ENV_TEXT_FILE is read relative to the object tree.
ln -s ../../src "$UBUILD/src"

# --- configuration ----------------------------------------------------------
# The working FP5 build is configured phone-first: qcm6490_defconfig carries the
# QCM6490 address map and USB/DP PHY selection, qcom-phone.config carries the
# phone policy (serial console optional, panic kept on screen), and only then do
# our own additions go on top.  Starting from plain qcom_defconfig skipped that
# phone layer, including CONFIG_REQUIRE_SERIAL_CONSOLE being turned off for a
# phone DTS that may not expose a UART; a missing UART then panicked before
# stdio/splash and reset the board instantly.  Do not replace this with option
# values copied from an older U-Boot: the current defconfig is the one that
# matches the current source.
make -C "$UBUILD_SRC" O="$UBUILD" qcm6490_defconfig qcom-phone.config >"$UBUILD/defconfig.log" 2>&1
(cd "$UBUILD" && sh "$UBUILD_SRC/scripts/kconfig/merge_config.sh" -m .config \
        "$SRC/fp5.config" "$UBUILD/fp5-env.config" >>merge.log 2>&1)
make -C "$UBUILD_SRC" O="$UBUILD" olddefconfig >>"$UBUILD/defconfig.log" 2>&1

# --- splash -----------------------------------------------------------------
# media/splash.png is not compiled: with CONFIG_SPLASH_SCREEN and
# CONFIG_VIDEO_LOGO off there is no stdio-init splash, so the panel can honour
# Auto-Boot off.  The BMP is gzipped and appended to the flashable image like
# the loading image; boot_splash reads and draws it only when Auto-Boot is on.
if command -v magick >/dev/null 2>&1; then
    im=magick
else
    im=convert
fi

# --- deband -----------------------------------------------------------------
# Both images are the stock wallpaper (media/wallpaper_2.png) multiplied by
# 0.0469: a 95.3% black overlay.  That keeps 0..12 of 255, so the wallpaper's
# smooth gradient collapses into flat plateaus hundreds of rows tall (measured
# on the 2026-12-02 artwork: one value down all 2700 rows of a column) and an
# AMOLED panel resolves the edges between them as the bands the owner sees.  The
# draw path is not the cause: video_bmp_display() copies a 24bpp BMP's B,G,R
# bytes unchanged into the a8r8g8b8 framebuffer, so the panel receives exactly
# these pixels.
#
# The fix is sub-level precision.  The composite is re-created at 16 bits from
# the wallpaper, quantised to 8 bits through an 8x8 ordered (Bayer) threshold so
# that every 8x8 cell keeps its 16-bit mean, and the artwork's own logo /
# "loading" cut-out is pasted back where it differs from the model.  Colour
# content and brightness are unchanged; only the quantisation differs.
DEBAND="$UBUILD/deband"
mkdir -p "$DEBAND"
awk 'function b(n,x,y,h){ if(n==1) return 0; h=n/2;
            if(x<h && y<h) return 4*b(h,x,y);
            if(x>=h && y<h) return 4*b(h,x-h,y)+2;
            if(x<h && y>=h) return 4*b(h,x,y-h)+3;
            return 4*b(h,x-h,y-h)+1 }
     BEGIN{ printf "P2\n8 8\n255\n";
            for(y=0;y<8;y++){ for(x=0;x<8;x++) printf "%d ", int((b(8,x,y)+0.5)*255/64); printf "\n" } }' \
    > "$DEBAND/bayer8.pgm"
# One threshold per pixel, scaled to exactly one 8-bit level.  Adding it and
# letting -depth 8 round is the ordered quantiser: a model value of n+f lands on
# n or n+1 in the fraction f of the cell whose threshold is below f, so the cell
# mean is kept to within 1/64 of a level with no further correction (measured
# 1.8197/4.21212/7.77719 against the model's 1.82004/4.21118/7.77593).
"$im" -size 1224x2700 "tile:$DEBAND/bayer8.pgm" -evaluate multiply 0.00392157 \
    "$DEBAND/threshold.png"

deband() { # deband <artwork.png> <output.bmp>
    art=$1; out=$2
    for f in "$ROOT/media/wallpaper_2.png" "$art"; do
        sz=$("$im" "$f" -format '%wx%h' info:)
        [ "$sz" = "1224x2700" ] \
            || { echo "FATAL: $f is $sz, the deband model is built for 1224x2700"; exit 1; }
    done
    # Measure the overlay factor instead of assuming it: over a band that holds
    # neither the logo (top right) nor the "loading" cut-out (bottom), the
    # artwork must be the wallpaper times one constant, equal in all channels.
    wm=$("$im" "$ROOT/media/wallpaper_2.png" -crop 1224x800+0+800 +repage \
            -format '%[fx:mean.r] %[fx:mean.g] %[fx:mean.b]' info:)
    am=$("$im" "$art" -crop 1224x800+0+800 +repage \
            -format '%[fx:mean.r] %[fx:mean.g] %[fx:mean.b]' info:)
    k=$(echo "$wm $am" | awk '{ for (i = 1; i <= 3; i++) { if ($i <= 0 || $(i+3) <= 0) exit 1; r[i] = $(i+3) / $i }
                                 lo = r[1]; hi = r[1]
                                 for (i = 2; i <= 3; i++) { if (r[i] < lo) lo = r[i]; if (r[i] > hi) hi = r[i] }
                                 if (lo <= 0 || hi / lo > 1.02) exit 1
                                 printf "%.6f %.6f %.6f", r[1], r[2], r[3] }') \
        || { echo "FATAL: $art is not one uniform multiply of media/wallpaper_2.png"; exit 1; }
    kr=$(echo "$k" | cut -d' ' -f1); kg=$(echo "$k" | cut -d' ' -f2); kb=$(echo "$k" | cut -d' ' -f3)
    echo "deband: $art = media/wallpaper_2.png x $kr/$kg/$kb (R/G/B)"
    "$im" "$ROOT/media/wallpaper_2.png" -depth 16 \
        -channel R -evaluate multiply "$kr" \
        -channel G -evaluate multiply "$kg" \
        -channel B -evaluate multiply "$kb" +channel "$DEBAND/model16.png"
    "$im" "$DEBAND/model16.png" -depth 8 "$DEBAND/model8.png"
    "$im" "$DEBAND/model16.png" "$DEBAND/threshold.png" -compose plus -composite \
        -depth 8 "$DEBAND/dithered.png"
    # Everything the artwork puts on top of the overlay (the logo, the cut-out
    # letters) differs from the rounded model by far more than the artwork's own
    # 8-bit rounding, which scatters +-1 level through the near-black overlay.
    # The threshold is therefore 1.5 levels (0.588%), not 1.0: at 1.0 the mask
    # swallowed 10.35% of the frame and pasted the un-dithered artwork back over
    # the very bands the dither exists to remove.  Dilated one pixel for the
    # antialiased edges.
    "$im" "$art" "$DEBAND/model8.png" -compose difference -composite -depth 8 \
        -threshold 0.588% -morphology Dilate Disk:1 "$DEBAND/mask.png"
    mf=$("$im" "$DEBAND/mask.png" -format '%[fx:mean]' info:)
    echo "$mf" | awk '{ if ($1 > 0.01) exit 1 }' \
        || { echo "FATAL: the mask covers $mf of $art; the threshold is picking up the artwork's own rounding"; exit 1; }
    echo "deband: mask $(echo "$mf" | awk '{ printf "%.4f%%", $1 * 100 }') of the frame"
    "$im" "$DEBAND/dithered.png" "$art" "$DEBAND/mask.png" -composite "$DEBAND/final.png"
    # The dither must not move the brightness the owner chose.  Compare the RGB
    # means only: the artwork carries an opaque alpha channel, the composite
    # does not, and %[fx:mean] would average that 1.0 in.
    om=$("$im" "$art" -format '%[fx:(mean.r+mean.g+mean.b)/3]' info:)
    fm=$("$im" "$DEBAND/final.png" -format '%[fx:(mean.r+mean.g+mean.b)/3]' info:)
    echo "$om $fm" | awk '{ d = ($2 - $1) * 255; if (d < 0) d = -d; if (d > 0.2) exit 1 }' \
        || { echo "FATAL: deband moved the mean of $art by more than 0.2 of a level"; exit 1; }
    "$im" "$DEBAND/final.png" -type TrueColor -depth 8 -define bmp:format=bmp3 "BMP3:$out"
}

deband "$ROOT/media/splash.png" "$UBUILD/splash.bmp"
# The pixel height is negative for a top-down BMP; match the old build's
# 1224x2700, 24 bpp, uncompressed BI_RGB requirement.
sw=$(od -An -tu4 -j18 -N4 "$UBUILD/splash.bmp" | tr -d ' ')
sh=$(od -An -tu4 -j22 -N4 "$UBUILD/splash.bmp" | tr -d ' ')
sbpp=$(od -An -tu2 -j28 -N2 "$UBUILD/splash.bmp" | tr -d ' ')
scomp=$(od -An -tu4 -j30 -N4 "$UBUILD/splash.bmp" | tr -d ' ')
[ "$sw $sh $sbpp $scomp" = "1224 2700 24 0" ] \
    || { echo "FATAL: splash.bmp is $sw x $sh, ${sbpp}bpp, compression $scomp (need 1224x2700, 24bpp, 0)"; exit 1; }
# The splash blob is read at a fixed offset, one 1 MiB slot after the loading
# blob (0x500000 = 5,242,880 bytes = splash_off 0x500 4096-byte blocks).
gzip -9 -n -c "$UBUILD/splash.bmp" > "$UBUILD/splash.bmp.gz"
sgsz=$(wc -c < "$UBUILD/splash.bmp.gz")
[ "$sgsz" -gt 0 ] && [ "$sgsz" -le 1048560 ] \
    || { echo "FATAL: splash.bmp.gz is $sgsz bytes (a 1 MiB slot less the 16-byte FP5L header is 1,048,560)"; exit 1; }

# --- separate post-delay loading image --------------------------------------
# The owner supplies media/loading.png as the second image; it is converted and
# gzipped, never compiled into u-boot-nodtb.bin.  src/android_pack.sh appends
# this exact stream behind an FP5L header at 4 MiB in the boot image.
[ -f "$ROOT/media/loading.png" ] \
    || { echo "FATAL: media/loading.png is missing"; exit 1; }
deband "$ROOT/media/loading.png" "$UBUILD/loading.bmp"
lw=$(od -An -tu4 -j18 -N4 "$UBUILD/loading.bmp" | tr -d ' ')
lh=$(od -An -tu4 -j22 -N4 "$UBUILD/loading.bmp" | tr -d ' ')
lbpp=$(od -An -tu2 -j28 -N2 "$UBUILD/loading.bmp" | tr -d ' ')
lcomp=$(od -An -tu4 -j30 -N4 "$UBUILD/loading.bmp" | tr -d ' ')
[ "$lw $lh $lbpp $lcomp" = "1224 2700 24 0" ] \
    || { echo "FATAL: loading.bmp is $lw x $lh, ${lbpp}bpp, compression $lcomp (need 1224x2700, 24bpp, 0)"; exit 1; }
gzip -9 -n -c "$UBUILD/loading.bmp" > "$UBUILD/loading.bmp.gz"
lgsz=$(wc -c < "$UBUILD/loading.bmp.gz")
[ "$lgsz" -gt 0 ] && [ "$lgsz" -le 1048560 ] \
    || { echo "FATAL: loading.bmp.gz is $lgsz bytes (a 1 MiB slot less the 16-byte FP5L header is 1,048,560)"; exit 1; }

# --- build ------------------------------------------------------------------
# Only the two files the boot image contains; u-boot.bin/img/efi are not built.
g=$fails
make -C "$UBUILD_SRC" O="$UBUILD" -j"$JOBS" CROSS_COMPILE="$CROSS" \
     u-boot-nodtb.bin u-boot.dtb >"$UBUILD/build.log" 2>&1 \
    || { bad "make failed"; tail -25 "$UBUILD/build.log"; }
gate "build" "$g"

# --- pack -------------------------------------------------------------------
g=$fails
if [ -f "$UBUILD/u-boot-nodtb.bin" ] && [ -f "$UBUILD/u-boot.dtb" ]; then
    sh "$SRC/android_pack.sh" "$UBUILD/u-boot-nodtb.bin" "$UBUILD/u-boot.dtb" \
        "$IMAGE" "$UBUILD/loading.bmp.gz" "$UBUILD/splash.bmp.gz" || bad "pack failed"
else
    bad "no u-boot-nodtb.bin / u-boot.dtb to pack"
fi
gate "pack" "$g"

# --- embedded Android payload (all three images, or none) ------------------
# The payload is appended after the splash blob, never compiled into U-Boot.
# Each input is gzip -9'd and 4 KiB aligned; an FP5A header carries the byte
# offsets and both compressed and raw sizes, which is exactly what Boot Embedded
# (embed_probe/embed_load/embed_boot in src/fp5.env) reads back and stages.
embed_size=
le32() {
    printf "$(printf '\\%03o\\%03o\\%03o\\%03o' \
        $(($1 & 255)) $((($1 >> 8) & 255)) $((($1 >> 16) & 255)) $((($1 >> 24) & 255)))"
}
pad_image_to() { # pad_image_to <byte offset>
    cur=$(wc -c < "$IMAGE")
    [ "$cur" -le "$1" ] || { echo "FATAL: image is $cur bytes, past pad $1" >&2; exit 1; }
    dd if=/dev/zero bs=1 count=$(( $1 - cur )) >> "$IMAGE" 2>/dev/null
}
pad_file_to() { # pad_file_to <file> <byte size>
    cur=$(wc -c < "$1")
    [ "$cur" -le "$2" ] || { echo "FATAL: $1 is $cur bytes, past $2" >&2; exit 1; }
    dd if=/dev/zero bs=1 count=$(( $2 - cur )) >> "$1" 2>/dev/null
}
if [ "$embedded" = 1 ]; then
    g=$fails
    mkdir -p "$UBUILD/embedded"
    gzip -9 -n -c "$boot_img" > "$UBUILD/embedded/boot.gz" \
        || bad "cannot gzip $boot_img"
    gzip -9 -n -c "$vendor_boot_img" > "$UBUILD/embedded/vendor_boot.gz" \
        || bad "cannot gzip $vendor_boot_img"
    gzip -9 -n -c "$dtbo_img" > "$UBUILD/embedded/dtbo.gz" \
        || bad "cannot gzip $dtbo_img"
    if [ "$fails" -eq "$g" ]; then
        bgz=$(wc -c < "$UBUILD/embedded/boot.gz")
        vgz=$(wc -c < "$UBUILD/embedded/vendor_boot.gz")
        dgz=$(wc -c < "$UBUILD/embedded/dtbo.gz")
        braw=$(wc -c < "$boot_img")
        vraw=$(wc -c < "$vendor_boot_img")
        draw=$(wc -c < "$dtbo_img")
        boff=$EMBED_HDR
        voff=$(( (boff + bgz + 0xfff) / 0x1000 * 0x1000 ))
        doff=$(( (voff + vgz + 0xfff) / 0x1000 * 0x1000 ))
        embed_size=$(( EMBED_OFF + doff + dgz ))
        {
            printf 'FP5A'
            le32 1; le32 "$EMBED_HDR"; le32 0
            le32 "$boff"; le32 "$bgz"; le32 "$voff"; le32 "$vgz"
            le32 "$doff"; le32 "$dgz"
            le32 "$braw"; le32 "$vraw"; le32 "$draw"
        } > "$UBUILD/embedded/header"
        pad_file_to "$UBUILD/embedded/header" "$EMBED_HDR"
        pad_image_to "$EMBED_OFF"
        cat "$UBUILD/embedded/header" >> "$IMAGE"
        cat "$UBUILD/embedded/boot.gz" >> "$IMAGE"
        pad_image_to $(( EMBED_OFF + voff ))
        cat "$UBUILD/embedded/vendor_boot.gz" >> "$IMAGE"
        pad_image_to $(( EMBED_OFF + doff ))
        cat "$UBUILD/embedded/dtbo.gz" >> "$IMAGE"
        printf 'embedded: boot %s (%s gzip), vendor_boot %s (%s gzip), dtbo %s (%s gzip)\n' \
            "$braw" "$bgz" "$vraw" "$vgz" "$draw" "$dgz"
        printf 'embedded: FP5A header at %s, payload ends at %s\n' "$EMBED_OFF" "$embed_size"
    fi
    gate "embedded pack" "$g"
fi

# --- gate: configuration ----------------------------------------------------
g=$fails
for c in CONFIG_ANDROID_BOOT_IMAGE CONFIG_CMD_ABOOTIMG CONFIG_CMD_ADTIMG \
         CONFIG_OF_LIBFDT_OVERLAY CONFIG_SCSI CONFIG_UFS CONFIG_UFS_QCOM \
         CONFIG_CMD_SCSI CONFIG_USB_GADGET CONFIG_USB_ETHER CONFIG_USB_ETH_CDC \
         CONFIG_USB_FUNCTION_ACM CONFIG_USB_DWC3_GADGET CONFIG_CMD_BOOTMENU \
         CONFIG_SYS_DEVICE_NULLDEV CONFIG_CMD_BMP CONFIG_CMD_UNZIP CONFIG_CMD_CLS CONFIG_BMP_24BPP \
                   CONFIG_VIDEO_SIMPLE CONFIG_CMD_PART CONFIG_CMD_SETEXPR CONFIG_CMD_SETEXPR_FMT \
         CONFIG_CMD_BUTTON CONFIG_FS_EXT4 CONFIG_EXT4_WRITE CONFIG_CMD_EXT4 CONFIG_CMD_EXT4_WRITE \
         CONFIG_FS_BTRFS CONFIG_CMD_BTRFS CONFIG_BOOTSTD CONFIG_CMD_BOOTFLOW \
         CONFIG_BOOTMETH_EFILOADER CONFIG_BOOTMETH_EXTLINUX CONFIG_EFI_LOADER \
         CONFIG_MMC CONFIG_MMC_SDHCI_MSM CONFIG_MMC_BROKEN_CD CONFIG_MMC_IO_VOLTAGE CONFIG_CMD_MMC CONFIG_CMD_DHCP \
         CONFIG_CMD_TFTPBOOT CONFIG_CMD_PING CONFIG_CMD_BIND CONFIG_CMD_BOOTI CONFIG_NETCONSOLE \
         CONFIG_CONSOLE_MUX CONFIG_ANDROID_BOOT_IMAGE_IGNORE_BLOB_ADDR \
         CONFIG_CMD_FDT CONFIG_CMD_MEMORY CONFIG_BUTTON_CMD CONFIG_BUTTON_QCOM_PMIC \
         CONFIG_FASTBOOT CONFIG_CMD_USB_MASS_STORAGE \
         CONFIG_BUTTON_KEYBOARD CONFIG_CMD_POWEROFF CONFIG_CMD_SLEEP \
         CONFIG_FASTBOOT_FLASH CONFIG_FASTBOOT_FLASH_MMC \
         CONFIG_ARMV8_SWITCH_TO_EL1; do
    grep -qx "$c=y" "$UBUILD/.config" || bad "missing $c"
done
grep -qx 'CONFIG_CMD_UMS_ABORT_KEYED=y' "$UBUILD/.config" \
    || bad "the UMS keyed abort is not enabled"
grep -qx 'CONFIG_CMD_FASTBOOT_ABORT_KEYED=y' "$UBUILD/.config" \
    || bad "the fastboot keyed abort is disabled"
# fastboot must flash the microSD (mmc 0), never UFS through the SCSI block
# backend: UFS LU0 is super/userdata on this phone.
grep -qx 'CONFIG_FASTBOOT_FLASH_MMC_DEV=0' "$UBUILD/.config" \
    || bad "the fastboot MMC device is not 0 (the microSD)"
grep -qx '# CONFIG_FASTBOOT_FLASH_BLOCK is not set' "$UBUILD/.config" \
    || bad "the fastboot block backend is still enabled (it would target UFS)"
if grep -qx 'CONFIG_CMD_DHCPD=y' "$UBUILD/.config"; then
    bad "the DHCP server patch is still enabled"
fi
# The old working qcm6490 image linked U-Boot at 0x9fc00000; qcom_defconfig
# alone leaves TEXT_BASE at 0x0, which makes the position-independent build
# relocate to address zero instead of the expected DRAM area.
grep -qx 'CONFIG_TEXT_BASE=0x9fc00000' "$UBUILD/.config" \
    || bad "wrong CONFIG_TEXT_BASE (expected 0x9fc00000)"
# No compiled splash may exist: the draw happens only from the appended blob.
for c in CONFIG_SPLASH_SCREEN CONFIG_VIDEO_LOGO; do
    grep -qx "# $c is not set" "$UBUILD/.config" \
        || bad "$c is set: stdio init could draw a compiled splash"
done
# With CYCLIC enabled, video_sync() skips the D-cache flush until
# CONFIG_VIDEO_SYNC_MS has elapsed.  The vidconsole then shares a partially
# written-back framebuffer with the panel, which shows up as random clipped
# text.  Zero makes every console sync flush.
grep -qx 'CONFIG_VIDEO_SYNC_MS=0' "$UBUILD/.config" \
    || bad "video sync interval is not zero"
# qcom-phone.config is the phone layer; these two values are what keep a phone
# without a usable UART from panicking before the splash and menu.
grep -qx '# CONFIG_REQUIRE_SERIAL_CONSOLE is not set' "$UBUILD/.config" \
    || bad "qcom-phone.config did not make the serial console optional"
grep -qx 'CONFIG_PANIC_HANG=y' "$UBUILD/.config" \
    || bad "qcom-phone.config did not keep a panic on screen"
grep -qx "CONFIG_ENV_DEFAULT_ENV_TEXT_FILE=\"$ENVFILE\"" "$UBUILD/.config" \
    || bad "our generated environment did not override qcom-phone.config"
# Nothing may run before the user chooses an entry.  In particular, neither
# `usb_startup` nor `scsi scan` may be in preboot: both print to the console
# and touch hardware before the menu gets a chance to run.
if grep -q '^preboot=.' "$SRC/fp5.env"; then
    bad "preboot runs a command before the menu"
fi
grep -q '^preboot=$' "$SRC/fp5.env" \
    || bad "preboot is not empty"
# The first console output after the splash must not go to the UART; the FP5
# has no usable UART console and serial_putc() loops on TX_READY forever.
grep -q '^stdout=nulldev$' "$SRC/fp5.env" \
    || bad "startup stdout is not nulldev"
grep -q '^stderr=nulldev$' "$SRC/fp5.env" \
    || bad "startup stderr is not nulldev"
grep -q '^stdin=serial,button-kbd$' "$SRC/fp5.env" \
    || bad "startup stdin is not serial,button-kbd"
grep -q '^menucmd=.*setenv stdout vidconsole' "$SRC/fp5.env" \
    || bad "menucmd does not switch output to vidconsole"
grep -q '^button_cmd_0_name=Volume up$' "$SRC/fp5.env" \
    || bad "volume-up button label does not match the FP5 DTS"
if grep -q '^button_cmd_1' "$SRC/fp5.env"; then
    bad "a second button opens the menu at power-on; only Volume up may"
fi
# A positive bootdelay prints "Hit any key to stop autoboot" and any key aborts
# into the command prompt.  stdout is still nulldev there, so the phone looks
# frozen on the splash.  -2 runs bootcmd with no abort check at all.
grep -q '^bootdelay=-2$' "$SRC/fp5.env" \
    || bad "bootdelay is not -2: a key during the delay can abort into a nulldev prompt"
# Owner rule 2026-11-27: Linux is found by U-Boot's own bootstd search, not by
# a hardcoded bootloader path, and it is labelled Linux.  The menu names the
# detected U-Boot slot and the stored primary/secondary; the custom menu never
# lists the U-Boot slot itself.
grep -q '^menu_draw_main=' "$SRC/fp5.env" \
    || bad "there is no main menu page"
grep -qF 'Boot Primary (${primary_name})=setenv menu_back main; run boot_primary' "$SRC/fp5.env" \
    || bad "the main page has no Boot Primary entry"
grep -qF 'Boot Secondary (${secondary_name})=setenv menu_back main; run boot_secondary' "$SRC/fp5.env" \
    || bad "the main page has no Boot Secondary entry"
grep -q '^menu_main_a=.*embedded_support' "$SRC/fp5.env" \
    || bad "the Main page is not conditional on the embedded build"
grep -qF 'Boot Embedded=setenv menu_back embedopts' "$SRC/fp5.env" \
    || bad "the Main page does not open the Embedded page"
grep -qF 'Boot Embedded Image=setenv menu_back embedopts; run boot_embedded' "$SRC/fp5.env" \
    || bad "the Embedded page has no Boot Embedded Image entry"
grep -qF 'Set as Primary (Embedded)=setenv menu_back embedopts; run embed_set_primary' "$SRC/fp5.env" \
    || bad "the Embedded page has no Set as Primary (Embedded) entry"
grep -qF 'Set as Secondary (Embedded)=setenv menu_back embedopts; run embed_set_secondary' "$SRC/fp5.env" \
    || bad "the Embedded page has no Set as Secondary (Embedded) entry"
grep -q '^menu_draw_embedopts=.*setenv bootmenu_3 "Back=setenv menu_back main"' "$SRC/fp5.env" \
    || bad "the Embedded page has no Back entry"
if grep -qF 'Boot Embedded (stub)' "$SRC/fp5.env"; then
    bad "the Main page still offers the Boot Embedded stub"
fi
# Embedded is a stored boot target beside 1/2 (the two slots) and 3 (the SD
# card): the page's Set entries write it, the record admits it, and an image
# built without a payload clears it.  boot_target_4 draws the loading blob
# before the embedded boot, which is what the owner asked to see while the
# payload is read and decompressed under Auto-Boot.
grep -q '^embed_set_primary=setenv want 4; run cfg_set_primary$' "$SRC/fp5.env" \
    || bad "Set as Primary (Embedded) does not store boot target 4"
grep -q '^embed_set_secondary=setenv want 4; run cfg_set_secondary$' "$SRC/fp5.env" \
    || bad "Set as Secondary (Embedded) does not store boot target 4"
grep -q '^boot_target_4=run boot_loading; run boot_embedded$' "$SRC/fp5.env" \
    || bad "the Embedded target does not draw the loading image before booting"
grep -q '^cfg_names_primary=.*setenv primary_name "Embedded"' "$SRC/fp5.env" \
    || bad "the Embedded target has no primary name"
grep -q '^cfg_names_secondary=.*setenv secondary_name "Embedded"' "$SRC/fp5.env" \
    || bad "the Embedded target has no secondary name"
grep -q '^cfg_set_primary=.*test "${want}" = 4' "$SRC/fp5.env" \
    || bad "cfg_set_primary does not accept the Embedded target"
grep -q '^cfg_set_secondary=.*test "${want}" = 4' "$SRC/fp5.env" \
    || bad "cfg_set_secondary does not accept the Embedded target"
grep -q '^cfg_sanitize=.*itest ${cfg_primary} -gt 4' "$SRC/fp5.env" \
    || bad "cfg_sanitize does not admit the Embedded target"
grep -q '^cfg_sanitize=.*test "${embedded_support}" != "1"' "$SRC/fp5.env" \
    || bad "cfg_sanitize keeps an Embedded target on an image with no payload"
# Boot Embedded must read the FP5A payload the packer appended, decompress it
# into the staging map and reuse the slot-b boot chain.  These greps pin the
# addresses, the header fields, the decimal-to-hex conversion scsi read needs
# and the bounds source; a rewrite that loses one of them fails the build.
grep -qx 'embed_hdr=0x9CD00000' "$SRC/fp5.env" \
    || bad "embed_hdr is not the block above the splash header buffer"
grep -qx 'embed_scratch=0xB0000000' "$SRC/fp5.env" \
    || bad "embed_scratch is not the 24 MiB dtbo staging buffer"
grep -qx 'embed_small=0xB2100000' "$SRC/fp5.env" \
    || bad "embed_small is not the 1 MiB window above fdt_addr_r"
grep -q '^embed_read=.*setenv embed_dev ${cfg_dev}' "$SRC/fp5.env" \
    || bad "Boot Embedded does not try the detected U-Boot slot first"
grep -q '^embed_read=.*setenv embed_part boot_a' "$SRC/fp5.env" \
    || bad "Boot Embedded does not fall back to boot_a"
grep -q '^embed_read=.*setenv embed_part boot_b' "$SRC/fp5.env" \
    || bad "Boot Embedded does not fall back to boot_b"
grep -q '^embed_probe=.*part start scsi ${embed_dev} ${embed_part} embed_lba' "$SRC/fp5.env" \
    || bad "embed_probe does not locate the payload partition"
grep -q '^embed_probe=.*setexpr embed_lba ${embed_lba} + ${embedded_off}' "$SRC/fp5.env" \
    || bad "embed_probe does not add embedded_off to the partition start"
grep -q '^embed_probe=.*scsi read ${embed_hdr} ${embed_lba} 0x1' "$SRC/fp5.env" \
    || bad "embed_probe does not read the FP5A header block"
grep -q '^embed_probe=.*itest ${em_magic} == 0x41355046' "$SRC/fp5.env" \
    || bad "embed_probe does not check the FP5A magic"
for v in embed_boff embed_bgz embed_voff embed_vgz embed_doff embed_dgz \
         embed_braw embed_vraw embed_draw; do
    grep -q "^embed_probe=.*setexpr $v \\*" "$SRC/fp5.env" \
        || bad "embed_probe does not read $v from the FP5A header"
done
grep -q '^embed_limits=.*itest ${embed_braw} -le 0x6000000' "$SRC/fp5.env" \
    || bad "embed_limits does not bound the boot image to its buffer"
grep -q '^embed_limits=.*itest ${embed_vraw} -le 0x6000000' "$SRC/fp5.env" \
    || bad "embed_limits does not bound vendor_boot to its buffer"
grep -q '^embed_limits=.*itest ${embed_draw} -le 0x1800000' "$SRC/fp5.env" \
    || bad "embed_limits does not bound dtbo to its buffer"
grep -q '^embed_load=.*setexpr em_blk fmt "%x" ${em_blk}' "$SRC/fp5.env" \
    || bad "embed_load passes a decimal block address to scsi read"
grep -q '^embed_load=.*setexpr em_cnt fmt "%x" ${em_cnt}' "$SRC/fp5.env" \
    || bad "embed_load passes a decimal block count to scsi read"
grep -q '^embed_load=.*scsi read ${embed_scratch} ${em_blk} ${em_cnt}' "$SRC/fp5.env" \
    || bad "embed_load does not read the boot stream into scratch"
grep -q '^embed_load=.*unzip ${embed_scratch} ${boot_addr_r} ${em_max}' "$SRC/fp5.env" \
    || bad "embed_load does not unzip boot into boot_addr_r"
grep -q '^embed_load_vendor=.*unzip ${embed_scratch} ${vendor_boot_addr_r} ${em_max}' "$SRC/fp5.env" \
    || bad "embed_load_vendor does not unzip vendor_boot into vendor_boot_addr_r"
grep -q '^embed_load_dtbo=.*scsi read ${embed_small} ${em_blk} ${em_cnt}' "$SRC/fp5.env" \
    || bad "embed_load_dtbo does not read the dtbo stream from its own window"
grep -q '^embed_load_dtbo=.*unzip ${embed_small} ${dtbo_addr_r} ${em_max}' "$SRC/fp5.env" \
    || bad "embed_load_dtbo does not unzip dtbo into dtbo_addr_r"
grep -q '^embed_boot=setenv android_slot b;' "$SRC/fp5.env" \
    || bad "embed_boot does not identify the staged slot"
grep -q '^embed_boot=.*setexpr boot_cnt ${embed_braw} / 0x1000' "$SRC/fp5.env" \
    || bad "embed_boot does not take boot_cnt from the FP5A raw size"
grep -q '^embed_boot=.*setexpr vboot_cnt ${embed_vraw} / 0x1000' "$SRC/fp5.env" \
    || bad "embed_boot does not take vboot_cnt from the FP5A raw size"
grep -q '^embed_boot=.*setexpr dtbo_cnt ${embed_draw} / 0x1000' "$SRC/fp5.env" \
    || bad "embed_boot does not take dtbo_cnt from the FP5A raw size"
grep -q '^embed_boot=.*run android_boot_header; run android_boot_loaded' "$SRC/fp5.env" \
    || bad "embed_boot does not reuse the slot-b boot chain"
grep -q '^boot_embedded=.*run embed_read' "$SRC/fp5.env" \
    || bad "boot_embedded does not read the payload"
grep -q '^boot_embedded=.*run embed_boot' "$SRC/fp5.env" \
    || bad "boot_embedded does not boot the staged payload"
# The three constants are RAM-map dependencies, not free numbers: the dtbo
# buffer is the only 24 MiB run below the staging area, embed_hdr must sit above
# the 1 MiB splash header buffer and below the ramoops record, and embed_small
# must sit between the fdt and fdtoverlay windows.
emb_scr=$(sed -n 's/^embed_scratch=//p' "$SRC/fp5.env")
emb_hd=$(sed -n 's/^embed_hdr=//p' "$SRC/fp5.env")
emb_sm=$(sed -n 's/^embed_small=//p' "$SRC/fp5.env")
emb_dtbo=$(sed -n 's/^dtbo_addr_r=//p' "$SRC/fp5.env")
emb_shdr=$(sed -n 's/^splash_hdr=//p' "$SRC/fp5.env")
emb_fdt=$(sed -n 's/^fdt_addr_r=//p' "$SRC/fp5.env")
emb_ovl=$(sed -n 's/^fdtoverlay_addr_r=//p' "$SRC/fp5.env")
if [ -n "$emb_scr" ] && [ -n "$emb_hd" ] && [ -n "$emb_sm" ] && \
   [ -n "$emb_dtbo" ] && [ -n "$emb_shdr" ] && [ -n "$emb_fdt" ] && [ -n "$emb_ovl" ]; then
    [ "$((emb_scr))" = "$((emb_dtbo))" ] \
        || bad "embed_scratch is not the dtbo staging buffer"
    [ "$((emb_hd))" -ge "$(( emb_shdr + 0x100000 ))" ] \
        || bad "embed_hdr overlaps the 1 MiB splash header buffer"
    [ "$((emb_hd))" -lt "$(( 0x9D380000 ))" ] \
        || bad "embed_hdr reaches the ramoops record at 0x9D380000"
    [ "$((emb_sm))" -ge "$(( emb_fdt + 0x100000 ))" ] \
        || bad "embed_small overlaps the fdt_addr_r window"
    [ "$(( emb_sm + 0x100000 ))" -le "$((emb_ovl))" ] \
        || bad "embed_small reaches fdtoverlay_addr_r"
else
    bad "an embedded address constant or its map neighbour is missing"
fi
# Owner 2026-12-02: the Main page names the OS at each location and the page
# behind it has the same four entries for every kind.  "U-Boot firmware" is
# gone: the owner asked for "U-Boot" and no extra words.
grep -qF '${other_os} on Slot ${other_slot}=setenv loc_where slot' "$SRC/fp5.env" \
    || bad "the main page does not name the OS in the other slot"
grep -qF '${sd_os} on SD Card=setenv loc_where sd' "$SRC/fp5.env" \
    || bad "the main page does not name the OS on the SD card"
grep -qF 'if test "${loc_where}" = "sd"; then setenv location "SD Card"' "$SRC/fp5.env" \
    || bad "the Boot Options page does not compose the SD card location"
# A quoted value in an entry's command part loses its quotes when the entry is
# chosen, so `setenv location "Slot A"` would run as three words and leave the
# page without its location.  The entries pass one token instead.
# Entry lines only: the comment above fp5.env's Main page quotes the broken
# form on purpose, to record why it must not come back.
if grep -q '^[A-Za-z0-9_]*=.*setenv location \\"' "$SRC/fp5.env"; then
    bad "a menu entry passes a quoted location that hush drops at run time"
fi
grep -q '^menu_draw_main=run main_detect; run menu_main_a; run menu_main_b$' "$SRC/fp5.env" \
    || bad "the main page does not detect the kinds before it draws"
grep -q '^main_detect=.*setenv other_os' "$SRC/fp5.env" \
    || bad "main_detect does not name the other slot's OS"
if grep -qF 'Boot Slot ${other_slot}' "$SRC/fp5.env"; then
    bad "the main page still has the unnamed Boot Slot entry"
fi
if grep -qF 'Boot SD Card' "$SRC/fp5.env"; then
    bad "the main page still has the unnamed Boot SD Card entry"
fi
grep -qF 'Universal Mass Storage=setenv menu_back ums' "$SRC/fp5.env" \
    || bad "the main page has no Universal Mass Storage entry"
grep -q '^menu_draw_ums=.*Mount Internal Storage' "$SRC/fp5.env" \
    || bad "there is no UMS menu"
grep -q '^menu_draw_ums=.*setenv menu_back main; run ums_internal' "$SRC/fp5.env" \
    || bad "Mount Internal Storage does not return to the Main menu"
if grep -qE '^ums_(add|sort|hosts|host_of)=' "$SRC/fp5.env"; then
    bad "the UMS table still sorts names or guesses the host disk letter"
fi
if grep -q 'ums_sorted\|ums_host' "$SRC/fp5.env"; then
    bad "the UMS table still uses the alphabetical list or a guessed host disk"
fi
grep -q '^ums_probe=.*part list scsi ${ums_n} ums_parts' "$SRC/fp5.env" \
    || bad "the UMS probe does not enumerate the UFS LUNs"
grep -q '^ums_probe=.*part name scsi ${ums_n} 0x${ums_v} ums_name' "$SRC/fp5.env" \
    || bad "the UMS table does not read partition names on every LUN"
grep -q '^ums_probe=.*part size scsi ${ums_n} ${ums_name} ums_size' "$SRC/fp5.env" \
    || bad "the UMS table does not read partition sizes on every LUN"
grep -q '^ums_probe=.*for ums_v in ${ums_parts}' "$SRC/fp5.env" \
    || bad "the UMS table does not walk the partitions in storage order"
grep -q '^ums_probe=.*setexpr ums_num fmt "%lld" ${ums_v}' "$SRC/fp5.env" \
    || bad "the UMS table does not convert the partition number to decimal"
grep -q '^ums_probe=.*/dev/sdX${ums_num} ${ums_name} ${ums_kib} KiB' "$SRC/fp5.env" \
    || bad "the UMS table does not print /dev/sdX<partnum> with the name and size"
grep -q '^ums_probe=.*setexpr ums_kib fmt "%lld" ${ums_kib}' "$SRC/fp5.env" \
    || bad "the UMS table does not convert the size to decimal"
if grep -q '^ums_probe=.*setenv ums_name;' "$SRC/fp5.env"; then
    bad "the UMS print loop still clears the global ums_name; the table no longer loops over it"
fi
grep -q '^ums_scan=.*run ums_probe' "$SRC/fp5.env" \
    || bad "Mount Internal Storage does not run the UMS table"
grep -q '^ums_internal=.*ums 0 scsi ${ums_luns}' "$SRC/fp5.env" \
    || bad "Mount Internal Storage does not export every probed UFS LUN"
if grep -q '^ums_internal=.*nulldev' "$SRC/fp5.env"; then
    bad "Mount Internal Storage hides the UMS output; a failed export must be visible"
fi
if grep -q '^ums_internal=.*unbind' "$SRC/fp5.env"; then
    bad "Mount Internal Storage unbinds the gadget; usb_eth_unbind removes the UDC"
fi
grep -q '^ums_internal=.*run fastboot_drain' "$SRC/fp5.env" \
    || bad "Mount Internal Storage does not drain the keyed-abort byte"
# cmd/usb_mass_storage.c ends every path with udc_device_put(udc).  With
# `# CONFIG_DM_DEVICE_REMOVE is not set` that is `return -ENOSYS`
# (drivers/usb/gadget/udc/udc-uclass.c), so `ums` returns with the DWC3 still
# probed and the menu keeps a working USB stack; fastboot behaves the same.
grep -q '^# CONFIG_DM_DEVICE_REMOVE is not set' "$SRC/fp5.config" \
    || bad "device removal is on; udc_device_put then removes the DWC3 after ums and fastboot"
if grep -q '^ums_end=' "$SRC/fp5.env"; then
    bad "the UMS path still restarts; the controller survives the export now"
fi
grep -q '^ums_internal=.*run fastboot_drain' "$SRC/fp5.env" \
    || bad "Mount Internal Storage does not drain the keyed-abort byte"
grep -q '^ums_sd=.*run fastboot_drain' "$SRC/fp5.env" \
    || bad "Mount SD Card does not drain the keyed-abort byte"
if grep -q '^ums_sd=.*nulldev' "$SRC/fp5.env"; then
    bad "Mount SD Card hides the UMS output"
fi
if grep -q '^ums_sd=.*unbind' "$SRC/fp5.env"; then
    bad "Mount SD Card unbinds the gadget; usb_eth_unbind removes the UDC"
fi
grep -q '^ums_sd=.*ums 0 mmc ${sd_dev}' "$SRC/fp5.env" \
    || bad "Mount SD Card does not export the SD card"
grep -q '^ums_sd=.*run fastboot_drain' "$SRC/fp5.env" \
    || bad "Mount SD Card does not drain the keyed-abort byte"
if grep -Eq '^ums_(internal|sd)=.*while' "$SRC/fp5.env"; then
    bad "UMS still has an unconditional re-export loop"
fi
if grep -Eq '^ums_(internal|sd)=.*(ums_stop|button[[:space:]]+)' "$SRC/fp5.env"; then
    bad "UMS still has a manual stop or Volume Up command"
fi
if grep -Eq '^ums_(internal|sd)=.*(hold Volume Up|press Volume)' "$SRC/fp5.env"; then
    bad "the UMS text still claims a button stops the blocking export"
fi
if grep -Eq '^ums_(internal|sd)=.*(unplug|eject|Volume|volume)' "$SRC/fp5.env"; then
    bad "the UMS command text still claims a button or unplug exit"
fi
if grep -q 'Exit=setenv menu_back' "$SRC/fp5.env"; then
    bad "a page defines a manual Exit entry; bootmenu appends its own"
fi
grep -q '^menu_draw_settings=.*Auto-Boot: ${auto_name}' "$SRC/fp5.env" \
    || bad "the Settings page has no Auto-Boot entry"
grep -q '^cfg_cycle_auto=.*setenv cfg_autooff' "$SRC/fp5.env" \
    || bad "there is no Auto-Boot toggle"
grep -q '^menu_draw_settings=.*Fastboot on Startup: ${fastboot_name}' "$SRC/fp5.env" \
    || bad "the Settings page has no Fastboot on Startup entry"
grep -q '^cfg_cycle_fastboot=.*setenv cfg_fastbooton' "$SRC/fp5.env" \
    || bad "there is no Fastboot on Startup toggle"
grep -qF 'setenv bootmenu_5 "Back=setenv menu_back main"' "$SRC/fp5.env" \
    || bad "the Settings page does not end at entry 5"
if grep -q '^fastboot_end=' "$SRC/fp5.env"; then
    bad "the Fastboot action still restarts; the controller survives the session now"
fi
if grep -q 'any key (Volume Up) stops it' "$SRC/fp5.env"; then
    bad "the UMS text still claims Volume Up stops a live export"
fi
# Owner 2026-11-27: the slot line is not a menu entry, the slot page is named
# only `Slot A`/`Slot B`, primary/secondary are not in Settings, the blocking
# startup modes are not offered, and `Show saved settings` is gone.
for gone in 'U-Boot on slot' 'Primary boot' 'Secondary boot' 'operating systems' \
            'Show saved settings' 'Set primary boot' 'Set secondary boot' \
            'Startup: USB serial' 'Startup: fastboot' 'Startup: mass storage'; do
    if grep -qF "$gone" "$SRC/fp5.env"; then bad "the menu still contains '$gone'"; fi
done
# The stock bootmenu appends its own Exit; selecting it or pressing ESC must
# power the phone off, never leave a prompt on a device with no keyboard.
grep -q '^menu_run=.*done; echo "Powering off"; poweroff; reset$' "$SRC/fp5.env" \
    || bad "Exit does not power the phone off"
# `scsi device` is the documented form; blk_common.c also accepts a `dev`
# prefix (strncmp of three characters), which is why the board answered
# `scsi dev 4`. Require the spelled-out command so a reader needs no prefix rule.
if grep -q 'scsi dev ' "$SRC/fp5.env"; then
    bad "use the documented scsi device form"
fi
# The slot probe must read two blocks: the ARM64 Image magic is at +0x1038.
grep -qF 'scsi read ${slot_probe} ${slot_lba} 0x2' "$SRC/fp5.env" \
    || bad "the slot probe reads one block and misses the +0x1038 magic"
# Owner 2026-12-02: the Slot and SD Card pages name what is actually at the
# location instead of asking Android or Linux.  A location with neither an
# Android image nor U-Boot firmware offers EFI, which is the stock bootstd
# search the old Linux entry ran.  The label must come from the detection.
grep -qF 'setenv loc_entry "Boot ${loc_label} on ${location}"' "$SRC/fp5.env" \
    || bad "the Boot Options page does not build its entry from the detected OS"
grep -q '^os_name=setenv os_kind efi; setenv os_label EFI' "$SRC/fp5.env" \
    || bad "os_name does not fall back to EFI"
grep -qF 'setenv os_label U-Boot' "$SRC/fp5.env" \
    || bad "os_name does not name U-Boot"
if grep -q 'U-Boot firmware' "$SRC/fp5.env"; then
    bad "the menu still calls U-Boot 'U-Boot firmware'"
fi
grep -qF 'setenv bootmenu_1 "Set as Primary=setenv menu_back bootopts; run loc_set_primary"' "$SRC/fp5.env" \
    || bad "the Boot Options page has no Set as Primary entry";
grep -qF 'setenv bootmenu_2 "Set as Secondary=setenv menu_back bootopts; run loc_set_secondary"' "$SRC/fp5.env" \
    || bad "the Boot Options page has no Set as Secondary entry";
# Owner 2026-12-02: "when I set a default it should not just back out to the
# main menu, it should stay on the menu it was on, it currently just goes back
# to the main menu".  The Set entries therefore return to their own page.
#
# Owner 2026-12-02, second report: "Setting an option as Secondary still does
# not work.  The menu still shows 2.  Boot Secondary (not set)."  A Set that is
# refused or sanitized away is indistinguishable from a broken one, so the
# entries store ${loc_want} unconditionally and cfg_sanitize keeps every
# location id; the boot path, not the record, explains an unbootable target.
grep -qx 'loc_set_primary=setenv want ${loc_want}; run cfg_set_primary' "$SRC/fp5.env" \
    || bad "Set as Primary does not store the page's location"
grep -qx 'loc_set_secondary=setenv want ${loc_want}; run cfg_set_secondary' "$SRC/fp5.env" \
    || bad "Set as Secondary does not store the page's location"
if grep -q '^loc_set_primary=.*uboot' "$SRC/fp5.env" || grep -q '^loc_set_secondary=.*uboot' "$SRC/fp5.env"; then
    bad "a Set entry still refuses a U-Boot location instead of storing it"
fi
# The record is verified by decoding the 4 KiB block that came back off the
# device (cfg_rb), not the encode still sitting in cfg_addr.
grep -qF 'if test -n "${cfg_ok}"; then cp.b ${cfg_rb} ${cfg_addr} 0x1000; run cfg_decode; run cfg_names' "$SRC/fp5.env" \
    || bad "cfg_save verifies the RAM copy instead of the block read back from storage"
# A failed write must be visible and must not leave the labels claiming a
# target: the line is held with sleep 3, then the record is re-read from the
# device (0xff first, so a failed re-read decodes as empty).
grep -qF 'FAIL: the settings block did not accept the write; nothing was changed' "$SRC/fp5.env" \
    || bad "a failed settings write is silent"
grep -qF 'mw.b ${cfg_addr} 0xff 0x1000; run cfg_locate; run cfg_read' "$SRC/fp5.env" \
    || bad "a failed settings write leaves the labels claiming the unwritten target"
grep -qF 'FAIL: no U-Boot boot partition was found, nothing was written"; sleep 3; run cfg_restore' "$SRC/fp5.env" \
    || bad "a save that found no settings partition leaves the labels claiming the unwritten target"
grep -qx 'cfg_restore=mw.b ${cfg_addr} 0xff 0x1000; run cfg_locate; run cfg_read' "$SRC/fp5.env" \
    || bad "there is no single restore path for a failed write"
# The page the owner asked to stay on is redrawn with the console cleared, so
# both outcomes must hold their line: the FAIL for 3 s, the saved: for 2 s.
grep -qF 'fastboot startup ${fastboot_name}"; sleep 2' "$SRC/fp5.env" \
    || bad "a successful save has no visible confirmation on the page"
grep -qF 'both defaults are now unset"; sleep 2' "$SRC/fp5.env" \
    || bad "a successful clear has no visible confirmation on the page"
# The labels are published by cfg_save's decode only.  A `run cfg_names_*` in a
# setter names the REQUESTED value before the write, which is how Main could show
# a target the device never received (audit pass 2, 2026-12-02).
if grep -qE '^cfg_(set|clear|cycle)_[a-z]*=.*run cfg_names' "$SRC/fp5.env"; then
    bad "a settings setter writes the labels before the record is saved"
fi
grep -q '^cfg_names_primary=.*setenv primary_name "Slot A"' "$SRC/fp5.env" \
    || bad "a stored primary is not named by its location"
grep -q '^cfg_names_secondary=.*setenv secondary_name "Slot A"' "$SRC/fp5.env" \
    || bad "a stored target is not named by its location"
if grep -q 'setenv secondary_name "Android slot' "$SRC/fp5.env"; then
    bad "a stored target is still named after an OS that may not be there"
fi
# Owner 2026-12-02: "Booting U-boot on Slot A while running U-boot on Slot B does
# not work, it just restarts the phone".  A reset boots the ACTIVE slot again,
# and a chainload cannot hand a second U-Boot the FDT it needs (x0 carries argc
# from cmd_boot.c, and the packed kernel has no appended DTB), so the entry
# explains that and does not reset.
grep -qF 'uboot_boot=echo "${location} holds the firmware that is already running.' "$SRC/fp5.env" \
    || bad "the U-Boot entry does not explain that this firmware cannot be started from here"
grep -qF 'ABL starts only the active slot' "$SRC/fp5.env" \
    || bad "the U-Boot entry does not say why the other slot cannot be started"
if grep -q '^uboot_boot=.*reset' "$SRC/fp5.env"; then
    bad "the U-Boot entry resets the phone instead of explaining that the location cannot boot"
fi
grep -qF 'if test "${loc_kind}" = "uboot"; then run uboot_boot; fi' "$SRC/fp5.env" \
    || bad "the U-Boot kind does not reach its boot action"
if grep -qF 'Linux on ${location}' "$SRC/fp5.env"; then
    bad "the Boot Options page still offers a hardcoded Linux entry"
fi
if grep -q '^menu_boot_setup=' "$SRC/fp5.env" || grep -q '^boot_unavailable=' "$SRC/fp5.env"; then
    bad "the os/boot_action Boot Menu path is still there"
fi
# One class test, two media: slot_class reads the probe address its caller puts
# in cls_probe.  0x10 mmc blocks is 8 KiB, which reaches the +0x1038 magic;
# MBR/GPT sectors and a failed read both keep the EFI answer.
grep -q '^slot_class=setenv kind none; setexpr sm \*${cls_probe}' "$SRC/fp5.env" \
    || bad "slot_class still reads a fixed probe address"
grep -q '^slot_check_a=.*setenv cls_probe ${slot_probe}; run slot_class' "$SRC/fp5.env" \
    || bad "slot_check_a does not point slot_class at the slot probe"
grep -qF 'mmc read ${sd_probe} 0x0 0x10' "$SRC/fp5.env" \
    || bad "the SD class test does not read the 8 KiB the magic needs"
grep -q '^sd_check=.*setenv sd_kind efi' "$SRC/fp5.env" \
    || bad "sd_check does not default to EFI"
grep -qF 'run os_name; setenv loc_kind ${os_kind}; setenv loc_label ${os_label}' "$SRC/fp5.env" \
    || bad "the Boot Options page does not map the detected kind to a label"
grep -q '^efi_slot=.*bootflow scan -lb scsi${a_dev}' "$SRC/fp5.env" \
    || bad "a slot's EFI path is not reusable from a stored target"
grep -qF 'bootflow scan -lb scsi${a_dev}' "$SRC/fp5.env" \
    || bad "the slot EFI path does not use the stock bootstd search"
# Owner 2026-11-27: the defaults are not hardcoded.  An empty record stays empty
# until the owner boots something, and that pick fills primary, then secondary.
grep -q '^cfg_defaults=setenv cfg_primary 0; setenv cfg_secondary 0;' "$SRC/fp5.env" \
    || bad "cfg_defaults pre-fills a default primary"
if grep -q '^cfg_targets=' "$SRC/fp5.env"; then
    bad "the environment still derives a default target"
fi
# A deleted script must not be left called from anywhere (cfg_clear was).
if grep -q 'run cfg_targets' "$SRC/fp5.env"; then
    bad "a script still runs the deleted cfg_targets"
fi
grep -qF 'setenv loc_want ${other_id}; fi; run os_name' "$SRC/fp5.env" \
    || bad "the other slot is not the page's stored target"
grep -qF 'setenv cls_kind ${sd_kind}; setenv loc_want 3' "$SRC/fp5.env" \
    || bad "the SD card is not the page's stored target 3"
# No stored target is ever dropped because of what a location holds.  Each of
# these clears erased a choice the owner had just made and left Main reading
# "(not set)", which is the 2026-12-02 report that survived two other fixes.
if grep -q '^cfg_sanitize=.*test "${a_kind}" = "uboot"' "$SRC/fp5.env" \
    || grep -q '^cfg_sanitize=.*test "${b_kind}" = "uboot"' "$SRC/fp5.env"; then
    bad "cfg_sanitize drops a stored target because a slot holds U-Boot"
fi
if grep -q '^cfg_sanitize=.*test "${uboot_slot}"' "$SRC/fp5.env"; then
    bad "cfg_sanitize drops a stored target because it names the running slot"
fi
if grep -q '^cfg_sanitize=.*=\${cfg_primary}' "$SRC/fp5.env"; then
    bad "cfg_sanitize compares the secondary with the primary again"
fi
grep -q '^cfg_set_secondary=if test "${want}" = 1; then setenv cfg_secondary' "$SRC/fp5.env" \
    || bad "the Boot Menu has no explicit Set as Secondary helper"
grep -qF 'bootflow scan -lb mmc${sd_dev}' "$SRC/fp5.env" \
    || bad "linux_boot is not the stock bootstd search"
grep -qF 'while test -n "${menu_want}"; do run menu_clear; run menu_draw_${menu_want}; bootmenu;' "$SRC/fp5.env" \
    || bad "menu_run is not the single menu loop"
grep -q '^button_cmd_0=setenv boot_menu 1$' "$SRC/fp5.env" \
    || bad "a held volume up at power-on does not request the menu"
if grep -q 'grub.cfg' "$SRC/fp5.env" || grep -q '/grub' "$SRC/fp5.env"; then
    bad "the environment still hardcodes a GRUB path"
fi
# Every page must clear the entries the previous one may have set: the stock
# menu stops at the first missing index.  All pages use bootmenu_0..10.
grep -q '^menu_clear=setenv bootmenu_0;.*setenv bootmenu_10$' "$SRC/fp5.env" \
    || bad "the menu does not clear bootmenu_0..10 before drawing"
grep -q '^menu_run=.*do run menu_clear; run menu_draw_' "$SRC/fp5.env" \
    || bad "menu_run does not clear the previous page before drawing"
# The explicit Set as Primary/Secondary, the Clear actions and the Fastboot
# Startup toggle are the only writers: one 4 KiB block in the detected slot.
grep -q '^cfg_blk_off=0x5000$' "$SRC/fp5.env" \
    || bad "the settings block is not at +0x5000 4096-byte blocks (80 MiB)"
grep -q '^cfg_write=.*scsi write ${cfg_addr} ${cfg_lba} 0x1;' "$SRC/fp5.env" \
    || bad "cfg_write is not exactly one 4 KiB scsi write"
grep -q '^cfg_locate=.*setexpr cfg_lba ${cfg_start} + ${cfg_blk_off}' "$SRC/fp5.env" \
    || bad "cfg_locate does not put the record 80 MiB into the U-Boot slot"
grep -q '^cfg_locate=.*scsi read ${cfg_addr} ${cfg_lba} 0x1' "$SRC/fp5.env" \
    || bad "cfg_locate does not read the settings record it located"
grep -q '^slot_decide=.*setenv other_slot B; setenv other_id 2;' "$SRC/fp5.env" \
    || bad "slot detection does not derive the numeric other-slot target"
grep -qx 'loc_set_secondary=setenv want ${loc_want}; run cfg_set_secondary' "$SRC/fp5.env" \
    || bad "Set as Secondary does not pass the location's numeric target"
if grep -qF 'holds U-Boot; the firmware is not a boot target' "$SRC/fp5.env"; then
    bad "a Set entry or a boot target still calls a U-Boot location invalid"
fi
# The slot the menu offers must come from evidence: the class test when
# exactly one boot_* holds U-Boot, otherwise the bootloader's own record of
# this boot - ABL's FDT slot suffix first, then the A/B control block in misc,
# whose slot_suffix sits at +0x800 followed by BOOT_CTRL_MAGIC at +0x804
# (deps/u-boot/include/android_bootloader_message.h, boot/android_ab.c).  The
# 0x3d6/0xbd6 offsets this file used to probe were never checked against any
# source and matched nothing on the phone, so two flashed slots kept deciding A.
grep -q '^misc_magic=0x42414342$' "$SRC/fp5.env" \
    || bad "the misc probe does not validate BOOT_CTRL_MAGIC"
grep -q '^misc_scan=.*setexpr misc_a ${misc_probe} + 0x800;' "$SRC/fp5.env" \
    || bad "the misc probe does not read the A/B control block at +0x800"
grep -q '^misc_scan=.*setexpr misc_g ${misc_a} + 0x4;' "$SRC/fp5.env" \
    || bad "the misc probe does not check BOOT_CTRL_MAGIC at +0x804"
grep -q '^misc_read=.*scsi read ${misc_probe} ${misc_lba} 0x2; then run misc_scan' "$SRC/fp5.env" \
    || bad "the misc probe does not read then decode the metadata block"
if grep -q '^misc_[a-z]*=.*scsi write' "$SRC/fp5.env"; then
    bad "the misc probe must never write to misc"
fi
if grep -q '^slot_record_[ab]=' "$SRC/fp5.env"; then
    bad "the dead stored-record slot tie-break is back"
fi
grep -q '^slot_decide=.*setenv slot_source image;.*run misc_read' "$SRC/fp5.env" \
    || bad "slot detection does not fall through to the A/B metadata"
grep -q '^slot_decide=.*setenv uboot_slot ${slot_suffix}' "$SRC/fp5.env" \
    || bad "slot detection does not take the slot from the A/B metadata"
# Auto-Boot shows the images and no text (owner, 2026-12-02): boot_loading
# silences the console after the draw, boot_stored marks the automatic path
# quiet, and boot_embedded must not take the console back on that path.  The
# menu clears the flag, so a chosen Boot Embedded Image keeps its status lines.
grep -q '^boot_loading=.*setenv stdout nulldev; setenv stderr nulldev$' "$SRC/fp5.env" \
    || bad "boot_loading does not silence the console after drawing the loading image"
grep -q '^boot_stored=setenv boot_quiet 1;' "$SRC/fp5.env" \
    || bad "the automatic boot path is not marked quiet"
grep -q '^menucmd=setenv boot_quiet;' "$SRC/fp5.env" \
    || bad "the menu does not clear the quiet flag"
grep -q '^boot_embedded=if test -z "${boot_quiet}"; then setenv stdout vidconsole;' "$SRC/fp5.env" \
    || bad "boot_embedded takes the console back on the automatic path"
# Slot information is read-only (owner, 2026-12-02): detection reads boot_* and
# misc and must never store a slot in the record.
if grep -q '^cfg_encode=.*cfg_slot' "$SRC/fp5.env"; then
    bad "cfg_encode derives cfg_slot: slot information must never be written"
fi
if awk -F= '/^misc_|^slot_|^android_pick/ {print}' "$SRC/fp5.env" | grep -q 'scsi write\|part write\|saveenv'; then
    bad "a slot-detection entry writes to storage; slot detection must be read-only"
fi
if grep -q 'setenv want ${other_slot}' "$SRC/fp5.env"; then
    bad "cfg_learn receives a slot letter instead of a boot target"
fi
grep -q '^cfg_set_primary=.*setenv cfg_primary ${want}' "$SRC/fp5.env" \
    || bad "Set as Primary does not write the numeric boot target"
grep -q '^cfg_set_secondary=.*setenv cfg_secondary ${want}' "$SRC/fp5.env" \
    || bad "Set as Secondary does not write the numeric boot target"
if grep -q '^cfg_sanitize=.*run sd_find' "$SRC/fp5.env"; then
    bad "cfg_sanitize still clears a stored SD target when the card is absent"
fi
# Owner 2026-12-02: "setting the secondary boot still does not work, it just
# says (not set) after setting it".  A Boot Options page is one location, so
# Set as Primary then Set as Secondary store the same target; the old duplicate
# clear erased the second choice.  The record now keeps it and boot_stored skips
# a secondary that repeats the primary.
if grep -q '^cfg_sanitize=.*if test "${cfg_secondary}" = "${cfg_primary}"' "$SRC/fp5.env"; then
    bad "cfg_sanitize still clears a secondary that repeats the primary"
fi
grep -qF 'if test "${secondary_id}" != "${primary_id}"; then run boot_target_${secondary_id}' "$SRC/fp5.env" \
    || bad "boot_stored boots the same target twice instead of skipping the duplicate secondary"
grep -q '^cfg_encode=.*mw.l ${e} ${cfg_primary} 1' "$SRC/fp5.env" \
    || bad "cfg_encode does not write the live primary value"
grep -q '^cfg_encode=.*mw.l ${e} ${cfg_secondary} 1' "$SRC/fp5.env" \
    || bad "cfg_encode does not write the live secondary value"
if grep -q '^cfg_encode=.*${primary_id}' "$SRC/fp5.env"; then
    bad "cfg_encode writes the stale primary_id mirror instead of the live value"
fi
grep -q 'the block read back from storage does not decode' "$SRC/fp5.env" \
    || bad "cfg_save does not report a record that failed to decode from storage"
grep -q '^android_boot=run android_boot_b$' "$SRC/fp5.env" \
    || bad "the console command alias android_boot is not slot b"
grep -q '^android_set_addrs=' "$SRC/fp5.env" \
    || bad "the entry does not re-assert its staging addresses"
grep -q '^android_pick=.*if part start scsi 4 boot_a' "$SRC/fp5.env" \
    || bad "android_pick does not try the boot LUN (scsi 4) first"
grep -q '^android_boot_b=.*if test -z "${slot_ready}"; then scsi scan' "$SRC/fp5.env" \
    || bad "android_boot_b scans the SCSI bus after slot detection already ran"
grep -q '^android_boot_a=.*if test -z "${slot_ready}"; then scsi scan' "$SRC/fp5.env" \
    || bad "android_boot_a scans the SCSI bus after slot detection already ran"
grep -q 'setenv fdt_high 0xffffffffffffffff' "$SRC/fp5.env" \
    || bad "the handoff does not keep the FDT at fdt_addr_r (fdt_high)"
grep -q 'fdt addr ${fdt_addr_r} 0x100000' "$SRC/fp5.env" \
    || bad "the handoff FDT window is not 1 MiB"
grep -q 'run android_mem_fix' "$SRC/fp5.env" \
    || bad "the Android stage does not patch the vendor DTB /memory"
grep -q 'cmem_len} == 0x30' "$SRC/fp5.env" \
    || bad "the /memory repair has no 48-byte (three-bank) branch"
grep -q '^android_boot_fail=setenv stdout vidconsole; setenv stderr vidconsole; echo Android did not start$' "$SRC/fp5.env" \
    || bad "Android refusal does not restore the panel and return to the caller"
grep -q '^android_bounds=.*setexpr need ${rd_off} + ${grs}.*${bsz}' "$SRC/fp5.env" \
    || bad "the Android stage has no partition-size bound before cp.b"
if grep -q 'hdr_ver} -lt 3' "$SRC/fp5.env"; then
    bad "Android still refuses a boot header below v3"
fi
grep -q 'run android_dt_fix' "$SRC/fp5.env" \
    || bad "the Android stage does not remove the board fstab / apply the DTBO"
grep -q '^android_blk_verify=' "$SRC/fp5.env" \
    || bad "the Android stage has no watchdog verification step"
grep -q 'run android_dt_disable_blockers; run android_blk_verify' "$SRC/fp5.env" \
    || bad "the Android stage does not verify the watchdog step"
blockers=$(grep '^android_dt_disable_blockers=' "$SRC/fp5.env")
printf '%s\n' "$blockers" | grep -q 'fdt set /soc/qcom,wdt@17c10000 status "disabled"' \
    || bad "the TZ-owned watchdog is not disabled"
if printf '%s\n' "$blockers" | grep -qE 'fdt set /soc/qcom,.*(lat|qoslat|kgsl-ddr-qos) status "disabled"'; then
    bad "a devfreq voter is disabled; the DDR fix makes the monitors register"
fi
grep -q '^android_ddr_fix=.*fdt get value ddr_rb /memory ddr_device_type' "$SRC/fp5.env" \
    || bad "the DDR fix has no read-back"
grep -q '^android_ddr_fix=.*setenv ddr_ok 1' "$SRC/fp5.env" \
    || bad "the DDR fix does not set ddr_ok"
grep -q '^android_dt_fix=.*fdt get value ddr_final /memory ddr_device_type' "$SRC/fp5.env" \
    || bad "the DT fix does not re-read the DDR type after the overlay"
grep -q '^android_boot_loaded=.*test -z "${ddr_ok}"' "$SRC/fp5.env" \
    || bad "the Android boot does not refuse a missing DDR type"
if grep -q 'fdt set /soc/qcom,cpu-cpu-llcc-bw status' "$SRC/fp5.env"; then
    bad "the cpu-cpu-llcc-bw bandwidth voter is disabled; it removes LLCC bandwidth"
fi
if grep -q 'fdt set /soc/qcom,cpu-llcc-ddr-bw status' "$SRC/fp5.env"; then
    bad "the cpu-llcc-ddr-bw bandwidth voter is disabled; it removes DDR bandwidth"
fi
if grep -q 'fdt set /soc/qcom,snoop-l3-bw status' "$SRC/fp5.env"; then
    bad "the snoop-l3-bw bandwidth voter is disabled; it removes L3 bandwidth"
fi
grep -q 'if test -n "${ddr_ok}"; then setenv dt_ok 1' "$SRC/fp5.env" \
    || bad "the Android navigation still allows a boot with the DDR step missing"
grep -q 'record-size "<0x40000>"' "$SRC/fp5.env" \
    || bad "the Android stage does not size the ramoops record area"
grep -q 'console-size "<0x40000>"' "$SRC/fp5.env" \
    || bad "the Android stage does not size the ramoops console area"
grep -q 'pmsg-size "<0x100000>"' "$SRC/fp5.env" \
    || bad "the Android stage does not size the ramoops pmsg area"
grep -q 'run android_fw_reserve' "$SRC/fp5.env" \
    || bad "the Android stage does not add the missing firmware reservations"
grep -q 'fdt set /reserved-memory/ablu_firm_0 reg "<0x0 0x80600000 0x0 0x100000>"' "$SRC/fp5.env" \
    || bad "the xbl firmware reservation is not the 1 MiB gap ending at the vendor xbl_aop_mem"
grep -q 'ablu_firm_1' "$SRC/fp5.env" \
    || bad "the firmware reservation has no hole node"
grep -q 'ablu_firm_2' "$SRC/fp5.env" \
    || bad "the firmware reservation has no adsp-rpc node"
grep -q 'ablu_firm_3' "$SRC/fp5.env" \
    || bad "the firmware reservation has no rmtfs node"
grep -q 'adsp-rpc-remote-heap' "$SRC/fp5.env" \
    || bad "the firmware reservation has no adsp-rpc-remote-heap node"
grep -q 'rmtfs 0xf8500000' "$SRC/fp5.env" \
    || bad "the firmware reservation has no rmtfs range"
grep -q 'not booting: the firmware reservations were not applied' "$SRC/fp5.env" \
    || bad "the Android boot gate does not refuse a missing firmware reservation"
grep -q 'ramoops moved to 0x9d380000-0x9d580000' "$SRC/fp5.env" \
    || bad "the Android stage does not move ramoops out of the vendor_boot staging area"
grep -q '<0x0 0x9d380000 0x0 0x200000>' "$SRC/fp5.env" \
    || bad "the relocated ramoops range is not 0x9d380000+0x200000"
grep -q 'qcom,qup_uart@994000' "$SRC/fp5.env" \
    || bad "the Android stage does not disable the unclocked debug UART"
grep -q 'fdt set /soc/qcom,qup_uart@99c000 status "okay"' "$SRC/fp5.env" \
    || bad "the Android stage does not enable the Bluetooth HS UART"
grep -q 'enabled the Bluetooth HS UART at 0x99c000' "$SRC/fp5.env" \
    || bad "the Android stage does not report the HS UART enable"
grep -q 'status "disabled"' "$SRC/fp5.env" \
    || bad "the debug UART disable does not set status disabled"
grep -q 'fdt set /chosen bootargs ""' "$SRC/fp5.env" \
    || bad "the Android bootargs do not clear the vendor earlycon bootargs"
if grep -q 'earlycon=' "$SRC/fp5.env"; then
    bad "Android bootargs still include earlycon on the unclocked UART"
fi
grep -q 'run android_board_id' "$SRC/fp5.env" \
    || bad "the Android stage does not copy the ABL qcom,board-id"
grep -q 'board-id: copied' "$SRC/fp5.env" \
    || bad "the Android handoff has no board-id copy confirmation"
grep -q 'run android_bootargs' "$SRC/fp5.env" \
    || bad "the Android stage does not build the bootargs"
grep -q '^kernel_addr_r=0xB4080000$' "$SRC/fp5.env" \
    || bad "kernel_addr_r is not in the first-bank free window"
grep -q '^ramdisk_addr_r=0xB7000000$' "$SRC/fp5.env" \
    || bad "ramdisk_addr_r is not in the first-bank free window"
if grep -Eq '^(boot_addr_r|vendor_boot_addr_r|dtbo_addr_r|kernel_addr_r|ramdisk_addr_r|fdt_addr_r|fdtoverlay_addr_r)=0xC0000000$' "$SRC/fp5.env"; then
    bad "a staging address is removed@c0000000, which aborts on the FP5"
fi
grep -qF 'TFTP + Network Console=setenv menu_back comms; run net_console_start; run net_boot' "$SRC/fp5.env" \
    || bad "the Communications page has no TFTP entry"
grep -q '^cdc_connect_timeout=30$' "$SRC/fp5.env" \
    || bad "USB CDC enumeration timeout is not 30 seconds"
grep -q '^net_console_env=.*setenv ipaddr 10.10.10.1;.*setenv ncip 10.10.10.2$' "$SRC/fp5.env" \
    || bad "the network console does not set the static U-Boot/host addresses"
if grep -q '^boot_auto=.*net_console_probe' "$SRC/fp5.env"; then
    bad "boot_auto still starts the netconsole probe"
fi
grep -q 'androidboot.fstab_suffix=default' "$SRC/fp5.env" \
    || bad "Android bootargs do not set the vendor ramdisk fstab suffix"
grep -q '^android_bootargs=.*setenv bootargs' "$SRC/fp5.env" \
    || bad "Android bootargs are not built"
if grep -q 'abootimg get cmdline' "$SRC/fp5.env"; then
    bad "Android bootargs still use the removed abootimg get cmdline patch"
fi
grep -q '^android_boot_cmd=bootm$' "$SRC/fp5.env" \
    || bad "the Android boot does not use stock bootm"
grep -q '\${android_boot_cmd} \${boot_addr_r} \${boot_addr_r} \${fdt_addr_r}' "$SRC/fp5.env" \
    || bad "the Android bootm does not pass the boot image as its ramdisk argument"
grep -q '^android_boot_m=' "$SRC/fp5.env" \
    || bad "the Android stock-bootm entry is missing"
grep -q 'log_buf_len=256K panic=20' "$SRC/fp5.env" \
    || bad "Android bootargs do not keep a 256 KiB log and a 20 s panic"
grep -q 'init=/init ro rootwait' "$SRC/fp5.env" \
    || bad "Android bootargs do not pass init=/init ro rootwait; the Android ramdisk has only /init and the kernel's default init paths omit it, so the kernel reports no working init and panics"
if ls "$SRC"/patches/u-boot/0002-* >/dev/null 2>&1; then
    bad "patch 0002 is still present; stock bootm replaces it"
fi
if ls "$SRC"/patches/u-boot/0004-* >/dev/null 2>&1; then
    bad "patch 0004 is still present; stock bootm merges the vendor cmdline"
fi
if ls "$SRC"/patches/u-boot/0001-* >/dev/null 2>&1; then
    bad "patch 0001 is still present; the console uses static addresses"
fi
if ls "$SRC"/patches/u-boot/0006-* >/dev/null 2>&1; then
    bad "patch 0006 is still present; netconsole starts only on demand"
fi
grep -q 'usb_net_keepalive' "$SRC/fp5.env" \
    || bad "USB startup does not keep the gadget alive after the DHCP lease"
# Slot detection must read the bootloader's own record, read-only (owner,
# 2026-12-02): ABL's DTB carries what ABL actually booted, and the A/B control
# block in misc is the second source.  Neither path may write.
#
# The record is the cmdline ABL hands over, not a /firmware/android property:
# tmp/ablchosen.log and tmp/abl-live.dts, both read from this phone's tree at
# prevbl_fdt_addr, carry androidboot.slot_suffix=_a / _b on /chosen/bootargs and
# no slot_suffix under /firmware/android at all.  hush has no substring search,
# so the cmdline is split by `for` and each token compared whole.
grep -qF 'if fdt get value abl_cmdline /chosen bootargs' "$SRC/fp5.env" \
    || bad "slot detection does not read ABL's handed-over cmdline"
grep -qF 'for abl_t in ${abl_cmdline}; do' "$SRC/fp5.env" \
    || bad "the ABL cmdline is not scanned token by token"
grep -qF '= "androidboot.slot_suffix=_a"; then setenv abl_pick A' "$SRC/fp5.env" \
    || bad "the ABL cmdline scan does not recognise _a"
grep -qF '= "androidboot.slot_suffix=_b"; then setenv abl_pick B' "$SRC/fp5.env" \
    || bad "the ABL cmdline scan does not recognise _b"
if grep -qF '/firmware/android slot_suffix' "$SRC/fp5.env"; then
    bad "slot detection still reads /firmware/android/slot_suffix, which this phone's ABL never sets"
fi
grep -q 'setenv slot_source cmdline' "$SRC/fp5.env" \
    || bad "slot detection does not prefer the ABL cmdline source"
grep -q 'setexpr misc_a ${misc_probe} + 0x800' "$SRC/fp5.env" \
    || bad "the misc A/B control block is not read at 0x800 (bootloader_message_ab.slot_suffix)"
grep -q '^bootcmd=run boot_auto$' "$SRC/fp5.env" \
    || bad "bootcmd does not run boot_auto"
grep -q '^bootmenu_delay=-1$' "$SRC/fp5.env" \
    || bad "the boot menu has a countdown"
if grep -q '^splashimage=' "$SRC/fp5.env"; then
    bad "splashimage is set: stdio init would draw a splash before the settings are read"
fi
grep -q '^splash_bmp=0x9D800000$' "$SRC/fp5.env" \
    || bad "the splash blob buffer is not the 0x9D800000 free window"
grep -q '^splash_off=0x500$' "$SRC/fp5.env" \
    || bad "the splash blob offset is not 0x500 4096-byte blocks (5,242,880 bytes)"
grep -q '^menu_wait_polls=0x8$' "$SRC/fp5.env" \
    || bad "the splash window is not eight polls"
grep -q '^menu_wait_step=0.25$' "$SRC/fp5.env" \
    || bad "the splash-window poll step is not 0.25 seconds"
grep -qF 'while itest ${menu_wait_i} -lt ${menu_wait_polls}; do if button "Volume up"; then setenv boot_menu 1' "$SRC/fp5.env" \
    || bad "boot_wait does not poll Volume Up during the 2 s splash"
grep -qF 'sleep ${menu_wait_step}; setexpr menu_wait_i ${menu_wait_i} + 0x1' "$SRC/fp5.env" \
    || bad "boot_wait does not sleep the 0.25 s step between Volume Up samples"
grep -q '^boot_wait=.*setenv boot_menu 1' "$SRC/fp5.env" \
    || bad "boot_wait does not turn a Volume Up press into a menu request"
if grep -q '^boot_wait=.*fastboot' "$SRC/fp5.env"; then
    bad "boot_wait still starts fastboot; Volume Up must open the menu"
fi
if grep -q '^boot_wait=.*Volume Down' "$SRC/fp5.env"; then
    bad "boot_wait still treats Volume Down as a startup interrupt"
fi
grep -q '^boot_auto=.*run boot_setup' "$SRC/fp5.env" \
    || bad "boot_auto does not run boot_setup"
grep -qF 'if test "${cfg_autooff}" = 1; then if test "${cfg_fastbooton}" = 1; then run boot_fastboot; else run menucmd; fi; else run boot_splash;' "$SRC/fp5.env" \
    || bad "the Auto-Boot-off path does not start fastboot when Fastboot on Startup is on"
grep -qF 'run boot_splash; if test -z "${boot_menu}"; then run boot_wait; fi; if test -n "${boot_menu}"; then run menucmd; else run boot_stored; fi' "$SRC/fp5.env" \
    || bad "the Auto-Boot path does not splash, wait, honour Volume Up, then boot stored"
grep -q '^boot_splash=.*bmp display ${splash_bmp} 0 0' "$SRC/fp5.env" \
    || bad "boot_splash does not draw the splash blob"
grep -q '^splash_read=.*run splash_probe' "$SRC/fp5.env" \
    || bad "splash_read does not call the blob probe"
grep -q '^splash_probe=.*0x4c355046' "$SRC/fp5.env" \
    || bad "the splash probe does not check the FP5L magic"
grep -q '^boot_auto=.*run boot_stored' "$SRC/fp5.env" \
    || bad "boot_auto has no stored-target branch"
# Startup fastboot and the stored-target fallback are checked in the
# automatic-start section below.
if grep -q '^boot_auto=.*run menu_run' "$SRC/fp5.env"; then
    bad "boot_auto runs menu_run, which draws to nulldev, instead of menucmd"
fi
# The separate loading screen is drawn after the 2 s wait and before Android
# staging, from the blob appended at 4 MiB; a missing blob falls back to text.
grep -q '^loading_off=0x400$' "$SRC/fp5.env" \
    || bad "the loading blob is not at 4 MiB in 4096-byte blocks (0x400)"
grep -q '^loading_read=.*run loading_probe' "$SRC/fp5.env" \
    || bad "loading_read does not call the blob probe"
grep -q '^loading_probe=.*0x4c355046' "$SRC/fp5.env" \
    || bad "the loading probe does not check the FP5L magic"
probe=$(grep '^loading_probe=' "$SRC/fp5.env" || true)
probe_if=$(printf '%s\n' "$probe" | tr ';' '\n' | grep -cw 'if' || true)
probe_fi=$(printf '%s\n' "$probe" | tr ';' '\n' | grep -cw 'fi' || true)
[ "$probe_if" -eq "$probe_fi" ] \
    || bad "loading_probe has $probe_if if keywords and $probe_fi fi keywords"
grep -q '^boot_loading=.*run loading_read; cls; if test -n "${loading_ready}"; then if bmp display ${loading_bmp} 0 0' "$SRC/fp5.env" \
    || bad "boot_loading does not clear the splash before drawing the loading image or fallback"
grep -q '^boot_target_1=.*run boot_loading; run android_boot_a; setenv stdout vidconsole; setenv stderr vidconsole' "$SRC/fp5.env" \
    || bad "slot A does not draw the loading image and restore output on failure"
grep -q '^boot_target_2=.*run boot_loading; run android_boot_b; setenv stdout vidconsole; setenv stderr vidconsole' "$SRC/fp5.env" \
    || bad "slot B does not draw the loading image and restore output on failure"
grep -q '^android_boot_fail=setenv stdout vidconsole; setenv stderr vidconsole; echo Android did not start$' "$SRC/fp5.env" \
    || bad "Android refusal does not restore the panel before returning to the caller"
grep -q '^menucmd=.*setenv stdout vidconsole${nc_out}.*run menu_run$' "$SRC/fp5.env" \
    || bad "menucmd does not switch output to the panel and start menu_run"
if grep -Eq '^bootcmd=.*(boot_wait|usb_net|dhcpd)' "$SRC/fp5.env"; then
    bad "bootcmd still contains the splash wait or starts USB/DHCP directly"
fi
grep -q '^net_console_start=.*run net_console_env;.*setenv nc_out ,nc' "$SRC/fp5.env" \
    || bad "the network console is not the static-address nc console"
if grep -q 'dhcpd' "$SRC/fp5.env"; then
    bad "the environment still starts the DHCP server"
fi
if grep -q '^android_kernel_copy_cmd=' "$SRC/fp5.env"; then
    bad "the removed hand kernel copy is still defined"
fi
if grep -q '^android_booti_cmd=' "$SRC/fp5.env"; then
    bad "the removed explicit booti variable is still defined"
fi
if grep -q 'run android_boot_v3' "$SRC/fp5.env"; then
    bad "the removed android_boot_v3 path is still called"
fi
grep -q 'setexpr rd_len ${vrs} + ${grs}' "$SRC/fp5.env" \
    || bad "the Android stage does not record the composite ramdisk length"
if grep -q 'console=tty0' "$SRC/fp5.env"; then
    bad "Android bootargs contain console=tty0, which the known-good ABL cmdline does not"
fi
if grep -q 'fbcon=nodefer' "$SRC/fp5.env"; then
    bad "Android bootargs contain fbcon=nodefer, which the known-good ABL cmdline does not"
fi
grep -q 'androidboot.dtbo_idx=0' "$SRC/fp5.env" \
    || bad "Android bootargs do not report the applied DTBO index"
# Four parameters the stock vendor_boot cmdline carries and this handoff must
# keep (see the comment above android_bootargs); dropping one is silent.
for tok in 'msm_rtb.filter=0x237' 'swiotlb=0' 'cgroup.memory=nokmem,nosocket'; do
    grep -qF "$tok" "$SRC/fp5.env" \
        || bad "Android bootargs lost the stock vendor parameter $tok"
done
# A distributable image must not carry one phone's identifiers (owner, 2026-11-27).
grep -q 'androidboot.serialno=${serial#}' "$SRC/fp5.env" \
    || bad "the Android serial is not taken from U-Boot's own serial#"
if grep -Eq 'androidboot\.serialno=[0-9a-fA-F]|WifiMac=[0-9a-fA-F][0-9a-fA-F]:|androidboot\.CID=|androidboot\.LOCALE=' "$SRC/fp5.env"; then
    bad "the environment hardcodes a per-device serial, MAC, CID or locale"
fi
# Owner rule 2026-11-27: no startup path may run an interactive write.  The
# settings record is written only by a menu action the user picked (Settings,
# or the boot they chose and had U-Boot remember), and the one write is one
# 4 KiB block in the detected U-Boot slot.
if grep -Eq '^(boot_|linux_boot|slot_)[^=]*=.*run (cfg_save|cfg_write|ums_internal|ums_sd)' "$SRC/fp5.env"; then
    bad "the automatic boot path calls an interactive storage write"
fi
# Owner 2026-12-02: Fastboot on Startup is a stored setting, gated to the
# Auto-Boot-off path.  It is safe because device removal is off: fb_usb.c's
# udc_device_put() is a no-op, so cancelling fastboot leaves the DWC3 probed and
# the menu's UMS, Network Console, USB Serial Console and Fastboot all work.
grep -q '^boot_fastboot=run fastboot_start; run menucmd$' "$SRC/fp5.env" \
    || bad "the startup fastboot branch has no menu fallback"
grep -qF 'if test "${cfg_autooff}" = 1; then if test "${cfg_fastbooton}" = 1; then run boot_fastboot; else run menucmd' "$SRC/fp5.env" \
    || bad "boot_auto does not gate startup fastboot on Fastboot on Startup"
if grep -q '^boot_fastboot=.*fastboot usb' "$SRC/fp5.env"; then
    bad "boot_fastboot runs fastboot directly instead of fastboot_start"
fi
grep -q '^boot_stored=.*run boot_target_${primary_id}' "$SRC/fp5.env" \
    || bad "the stored-target branch does not boot the stored primary"
grep -q '^boot_stored=.*run boot_target_${secondary_id}' "$SRC/fp5.env" \
    || bad "the stored-target branch does not fall back to the secondary"
if grep -q '^boot_auto=.*fastboot usb' "$SRC/fp5.env"; then
    bad "boot_auto runs fastboot without the Volume Up gate"
fi
grep -q '^fastboot_start=.*press any key when done' "$SRC/fp5.env" \
    || bad "the fastboot prompt does not say a key ends the session"
if grep -q '^menucmd=.*fastboot' "$SRC/fp5.env"; then
    bad "menucmd starts fastboot"
fi
if grep -qE 'fastboot_stopped|fastboot_done|fastboot_want|net_console_ready|Fastboot Startup|^cfg_fastboot=' "$SRC/fp5.env"; then
    bad "a removed fastboot/startup setting is still present"
fi
grep -q '^cfg_defaults=.*setenv cfg_autooff 0;.*setenv cfg_fastbooton 0$' "$SRC/fp5.env" \
    || bad "Auto-Boot must default to enabled and Fastboot on Startup to off"
grep -qF 'setexpr cfg_fastbooton ${q7} / 0x2' "$SRC/fp5.env" \
    || bad "cfg_decode does not read Fastboot on Startup from bit 1"
grep -qF 'itest ${q7} -le 3' "$SRC/fp5.env" \
    || bad "the record verifier does not accept both 0x18 bits"
grep -qF 'setexpr cfg_autooff ${q7} % 0x2' "$SRC/fp5.env" \
    || bad "cfg_decode does not read Auto-Boot from bit 0 of the 0x18 word"
grep -qF 'setexpr cfg_bits ${cfg_fastbooton} * 0x2' "$SRC/fp5.env" \
    || bad "cfg_encode does not write Fastboot on Startup as bit 1 of the 0x18 word"
grep -qF 'setexpr cfg_bits ${cfg_bits} + ${cfg_autooff}' "$SRC/fp5.env" \
    || bad "cfg_encode does not combine both 0x18 bits"
grep -q '^cfg_encode=.*mw.l ${e} ${cfg_bits} 1' "$SRC/fp5.env" \
    || bad "cfg_encode does not write the 0x18 word"
grep -q '^fastboot_start=.*setenv stdin serial,button-kbd' "$SRC/fp5.env" \
    || bad "fastboot does not put Volume Up on stdin"
grep -q '^fastboot_drain=sleep 0\.25$' "$SRC/fp5.env" \
    || bad "fastboot has no post-abort input drain"
grep -q '^fastboot_start=.*fastboot usb 0; echo "Fastboot stopped"; run fastboot_drain$' "$SRC/fp5.env" \
    || bad "fastboot_start does not drain the keyed-abort sequence"
if grep -q '^fastboot_start=.*if fastboot usb 0' "$SRC/fp5.env"; then
    bad "fastboot_start still has an if wrapper"
fi

# No custom option may disable write support (PROJECT.md §2.2, owner 2026-11-24).
if grep -qE '^# CONFIG_(MMC|CMD_MMC|DFU|CMD_DFU|USB_FUNCTION|CMD_USB_MASS_STORAGE|EFI_CAPSULE|EFI_RUNTIME_UPDATE|CMD_GPT|CMD_SAVEENV|CMD_NVEDIT_EFI|CMD_UMS|ENV_IS_NOWHERE|EXT4_WRITE|CMD_EXT4_WRITE) is not set' \
        "$SRC/fp5.config"; then
    bad "project fragment disables write support"
fi
if grep -qx '# CONFIG_FASTBOOT is not set' "$SRC/fp5.config"; then
    bad "project fragment disables fastboot"
fi
gate "config gate" "$g"

# --- gate: embedded environment --------------------------------------------
# The built-in default environment must equal the generated env byte for byte:
# src/fp5.env for a no-embed build, src/fp5.env plus embedded_support=1 for an
# embedded build.
g=$fails
if [ -f "$UBUILD/include/generated/defaultenv_autogenerated.h" ]; then
    sh "$TOOLS/check-env.sh" "$ENVFILE" \
        "$UBUILD/include/generated/defaultenv_autogenerated.h" "$UBUILD" \
        || bad "default environment differs"
else
    bad "no generated default environment"
fi
gate "env gate" "$g"

# --- gate: image header -----------------------------------------------------
g=$fails
if [ -f "$IMAGE" ]; then
    magic=$(dd if="$IMAGE" bs=1 count=8 2>/dev/null || true)
    ver=$(od -An -tu4 -j40 -N4 "$IMAGE" | tr -d ' ')
    page=$(od -An -tu4 -j36 -N4 "$IMAGE" | tr -d ' ')
    hsz=$(od -An -tu4 -j1644 -N4 "$IMAGE" | tr -d ' ')
    ks=$(od -An -tu4 -j8 -N4 "$IMAGE" | tr -d ' ')
    ds=$(od -An -tu4 -j1648 -N4 "$IMAGE" | tr -d ' ')
    osv=$(od -An -tu4 -j44 -N4 "$IMAGE" | tr -d ' ')
    koff=$page
    doff=$(( page + (ks + page - 1) / page * page ))
    kgz=$(od -An -tx1 -j"$koff" -N2 "$IMAGE" | tr -d ' \n')
    dfdt=$(od -An -tx1 -j"$doff" -N4 "$IMAGE" | tr -d ' \n')
    fsz=$(wc -c < "$IMAGE")
    isz=$(( page + (ks + page - 1) / page * page + (ds + page - 1) / page * page ))
    lsz=0
    if [ -f "$UBUILD/loading.bmp.gz" ]; then lsz=$(wc -c < "$UBUILD/loading.bmp.gz"); fi
    loff=4194304
    lhdr=16
    ssz=0
    if [ -f "$UBUILD/splash.bmp.gz" ]; then ssz=$(wc -c < "$UBUILD/splash.bmp.gz"); fi
    soff=5242880
    shdr=16
    sexp=$(( soff + shdr + ssz ))
    printf 'image: header v%s page %s header_size %s kernel %s at %s dtb %s at %s os_version 0x%X\n' \
        "$ver" "$page" "$hsz" "$ks" "$koff" "$ds" "$doff" "$osv"
    printf 'loading: FP5L header + %s gzip bytes at %s\n' "$lsz" "$loff"
    printf 'splash: FP5L header + %s gzip bytes at %s\n' "$ssz" "$soff"
    [ "$magic" = "ANDROID!" ] || bad "bad boot image magic"
    [ "$ver $page $hsz" = "2 4096 1660" ] || bad "header is not v2/4096/1660"
    # The field is deliberately zero: with vbmeta_a carrying the installed
    # Android's security_patch, ABL takes the keymaster patch level from the
    # vbmeta property and the phone boots and mounts /data (measured
    # 2026-11-27 with a flashed U-Boot whose os_version is 0).
    [ "$osv" = "0" ] || bad "os_version is $osv, not 0 (ABL reads the level from vbmeta_a)"
    [ "$kgz" = "1f8b" ] || bad "kernel at $koff is not gzip"
    [ "$dfdt" = "d00dfeed" ] || bad "dtb at $doff has no FDT magic"
    dd if="$IMAGE" bs=1 skip="$doff" count="$ds" 2>/dev/null \
        | cmp -s - "$UBUILD/u-boot.dtb" || bad "dtb differs from u-boot.dtb"
    [ "$lsz" -gt 0 ] || bad "no loading.bmp.gz to append"
    [ "$lsz" -le 1048560 ] || bad "loading gzip is $lsz bytes; a 1 MiB slot less the 16-byte header is 1,048,560"
    [ "$ssz" -gt 0 ] || bad "no splash.bmp.gz to append"
    [ "$ssz" -le 1048560 ] || bad "splash gzip is $ssz bytes; a 1 MiB slot less the 16-byte header is 1,048,560"
    [ "$(( soff + shdr + ssz ))" -le "$EMBED_OFF" ] \
        || bad "the splash blob ends at $(( soff + shdr + ssz )), past the embedded payload at $EMBED_OFF"
    [ "$loff" -ge "$isz" ] || bad "loading offset $loff overlaps the kernel/DTB sections ending at $isz"
    [ "$soff" -ge "$(( loff + lhdr + lsz ))" ] || bad "splash offset $soff overlaps the loading blob"
    if [ "$embedded" = 1 ]; then
        [ -n "$embed_size" ] || bad "embedded build has no payload size"
        [ "$fsz" = "$embed_size" ] \
            || bad "image is $fsz bytes, expected $embed_size (base sections, blobs and FP5A payload)"
    else
        [ "$fsz" = "$sexp" ] \
            || bad "image is $fsz bytes, expected $sexp (sections, padding and both blobs, no embedded payload)"
        [ "$fsz" -lt "$EMBED_OFF" ] \
            || bad "no-embed image reaches the embedded offset $EMBED_OFF"
    fi
    [ "$fsz" -lt "$CFG_OFF_BYTES" ] || bad "image reaches the 80 MiB settings block"
    lmagic=$(dd if="$IMAGE" bs=1 skip="$loff" count=4 2>/dev/null || true)
    lver=$(od -An -tu4 -j$((loff + 4)) -N4 "$IMAGE" | tr -d ' ')
    lsize=$(od -An -tu4 -j$((loff + 8)) -N4 "$IMAGE" | tr -d ' ')
    lgz=$(od -An -tx1 -j$((loff + 16)) -N2 "$IMAGE" | tr -d ' \n')
    [ "$lmagic" = "FP5L" ] || bad "no FP5L magic at the 4 MiB loading offset"
    [ "$lver" = "1" ] || bad "loading header version is $lver, not 1"
    [ "$lsize" = "$lsz" ] || bad "loading header size $lsize != appended gzip size $lsz"
    [ "$lgz" = "1f8b" ] || bad "loading payload is not gzip"
    smagic=$(dd if="$IMAGE" bs=1 skip="$soff" count=4 2>/dev/null || true)
    sver=$(od -An -tu4 -j$((soff + 4)) -N4 "$IMAGE" | tr -d ' ')
    ssize=$(od -An -tu4 -j$((soff + 8)) -N4 "$IMAGE" | tr -d ' ')
    sgz=$(od -An -tx1 -j$((soff + 16)) -N2 "$IMAGE" | tr -d ' \n')
    [ "$smagic" = "FP5L" ] || bad "no FP5L magic at the splash offset"
    [ "$sver" = "1" ] || bad "splash header version is $sver, not 1"
    [ "$ssize" = "$ssz" ] || bad "splash header size $ssize != appended gzip size $ssz"
    [ "$sgz" = "1f8b" ] || bad "splash payload is not gzip"
    # The environment reads in 4096-byte blocks; tie its constants to the packer.
    embed_env=$(sed -n 's/^embedded_off=//p' "$SRC/fp5.env")
    [ -n "$embed_env" ] || bad "no embedded_off in the environment"
    [ "$((embed_env * 4096))" = "$EMBED_OFF" ] \
        || bad "embedded_off $embed_env x 4096 != the packer's byte offset $EMBED_OFF"
    soff_env=$(sed -n 's/^splash_off=//p' "$SRC/fp5.env")
    [ "$((soff_env * 4096))" = "$soff" ] \
        || bad "splash_off $soff_env x 4096 != the packed splash offset $soff"
    loff_env=$(sed -n 's/^loading_off=//p' "$SRC/fp5.env")
    [ "$((loff_env * 4096))" = "$loff" ] \
        || bad "loading_off $loff_env x 4096 != the packed loading offset $loff"
else
    bad "no image to inspect"
fi
gate "image gate" "$g"

# --- gate: splash is a drawn blob, never compiled ---------------------------
# A compiled BMP would be drawn by common/stdio.c at stdio init, before bootcmd
# reads the settings record, so Auto-Boot off could not suppress it.  Find the
# whole BMP inside u-boot-nodtb.bin; it must not be there.
g=$fails
if [ -f "$UBUILD/u-boot-nodtb.bin" ] && [ -f "$UBUILD/splash.bmp" ]; then
    ssz=$(wc -c < "$UBUILD/splash.bmp")
    sfound=
    offs=$(grep -abo -F 'BM' "$UBUILD/u-boot-nodtb.bin" | cut -d: -f1 || true)
    for off in $offs; do
        if cmp -s -n "$ssz" -i "0:$off" "$UBUILD/splash.bmp" "$UBUILD/u-boot-nodtb.bin"; then
            sfound=$off
            break
        fi
    done
    if [ -n "$sfound" ]; then
        bad "the splash BMP is compiled into u-boot-nodtb.bin at 0x$sfound; stdio init would draw it"
    else
        printf 'splash: not compiled; drawn from the appended blob only\n'
    fi
else
    bad "no splash.bmp or u-boot-nodtb.bin to inspect"
fi
gate "splash gate" "$g"

# --- gate: embedded payload and image size ----------------------------------
# A no-embed build ends at the splash payload and has no embedded_support
# variable; it must not reserve the 6 MiB payload area.  An embedded build has
# exactly the FP5A header and the three gzip streams build.sh appended.  The
# old unconditional "no Android image" rule is replaced by the owner's
# 2026-12-02 all-or-none embedding request; no payload is compiled into
# u-boot-nodtb.bin, and Boot Embedded reads the payload back through scsi read.
g=$fails
if [ -f "$IMAGE" ] && [ -f "$UBUILD/u-boot-nodtb.bin" ]; then
    noembed_img=$(wc -c < "$IMAGE")
    noembed_ub=$(wc -c < "$UBUILD/u-boot-nodtb.bin")
    printf 'image: %s bytes, u-boot-nodtb %s bytes, embedded %s\n' \
        "$noembed_img" "$noembed_ub" "$embedded"
    [ "$noembed_ub" -lt 16777216 ] || bad "u-boot-nodtb.bin exceeds 16 MiB"
    [ "$noembed_img" -lt "$CFG_OFF_BYTES" ] \
        || bad "flashable image reaches the 80 MiB settings block"
    if [ "$embedded" = 1 ]; then
        [ "$noembed_img" -gt "$EMBED_OFF" ] || bad "embedded image does not reach the payload offset"
        emagic=$(dd if="$IMAGE" bs=1 skip="$EMBED_OFF" count=4 2>/dev/null || true)
        ever=$(od -An -tu4 -j$((EMBED_OFF + 4)) -N4 "$IMAGE" | tr -d ' ')
        ehsz=$(od -An -tu4 -j$((EMBED_OFF + 8)) -N4 "$IMAGE" | tr -d ' ')
        eboff=$(od -An -tu4 -j$((EMBED_OFF + 16)) -N4 "$IMAGE" | tr -d ' ')
        ebgz=$(od -An -tu4 -j$((EMBED_OFF + 20)) -N4 "$IMAGE" | tr -d ' ')
        evoff=$(od -An -tu4 -j$((EMBED_OFF + 24)) -N4 "$IMAGE" | tr -d ' ')
        evgz=$(od -An -tu4 -j$((EMBED_OFF + 28)) -N4 "$IMAGE" | tr -d ' ')
        edoff=$(od -An -tu4 -j$((EMBED_OFF + 32)) -N4 "$IMAGE" | tr -d ' ')
        edgz=$(od -An -tu4 -j$((EMBED_OFF + 36)) -N4 "$IMAGE" | tr -d ' ')
        [ "$emagic" = "FP5A" ] || bad "no FP5A magic at the embedded offset"
        [ "$ever" = "1" ] || bad "embedded header version is $ever, not 1"
        [ "$ehsz" = "$EMBED_HDR" ] || bad "embedded header size is $ehsz, not $EMBED_HDR"
        [ "$eboff" -ge "$EMBED_HDR" ] || bad "boot gzip starts inside the header"
        [ "$evoff" -ge "$((eboff + ebgz))" ] || bad "vendor_boot gzip overlaps boot"
        [ "$edoff" -ge "$((evoff + evgz))" ] || bad "dtbo gzip overlaps vendor_boot"
        [ "$((eboff % 4096))" -eq 0 ] || bad "boot gzip is not 4 KiB aligned"
        [ "$((evoff % 4096))" -eq 0 ] || bad "vendor_boot gzip is not 4 KiB aligned"
        [ "$((edoff % 4096))" -eq 0 ] || bad "dtbo gzip is not 4 KiB aligned"
        [ "$noembed_img" = "$((EMBED_OFF + edoff + edgz))" ] \
            || bad "image is $noembed_img bytes, expected $((EMBED_OFF + edoff + edgz)) from the FP5A header"
        for pair in "$eboff:$ebgz:boot" "$evoff:$evgz:vendor_boot" "$edoff:$edgz:dtbo"; do
            o=${pair%%:*}; rest=${pair#*:}; z=${rest%%:*}; name=${rest#*:}
            gz=$(dd if="$IMAGE" bs=1 skip=$((EMBED_OFF + o)) count=2 2>/dev/null | od -An -tx1 | tr -d ' \n')
            [ "$gz" = "1f8b" ] || bad "$name payload at +$o is not gzip"
        done
        grep -qx 'embedded_support=1' "$ENVFILE" \
            || bad "the embedded build environment has no embedded_support=1"
    else
        [ "$noembed_img" -lt "$EMBED_OFF" ] \
            || bad "no-embed image reaches the embedded payload offset $EMBED_OFF"
        if grep -qx 'embedded_support=1' "$ENVFILE"; then
            bad "a no-embed build still advertises embedded_support=1"
        fi
    fi
else
    bad "no image or u-boot-nodtb.bin to measure"
fi
if grep -Eq '(host[[:space:]]+load|load[[:space:]]+hostfs|fatload|ext4load)' "$SRC/fp5.env"; then
    bad "environment loads a boot image from a host or filesystem"
fi
gate "embedded/image size gate" "$g"

# --- gate: nothing the image runs writes to storage -------------------------
# PROJECT.md §2.2: write-capable commands exist, but the only environment
# entries that act on storage are cfg_write (one settings block), ums_internal,
# ums_sd and fastboot_start; fastboot_start is also the startup USB channel.
# tools/check-readonly.sh audits every entry and their callers.
g=$fails
sh "$TOOLS/check-readonly.sh" "$SRC/fp5.env" || bad "environment writes to storage"
gate "read-only gate" "$g"

echo
if [ "$fails" -eq 0 ]; then echo "ALL GATES PASSED"; else echo "GATES FAILED ($fails)"; fi
[ "$fails" -eq 0 ]
