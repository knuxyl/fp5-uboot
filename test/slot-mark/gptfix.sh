#!/usr/bin/env bash
# GPT fixture helpers for the sandbox slot_mark_successful tests.
set -eu

WORK=${WORK:-tmp/gptwork}
mkdir -p "$WORK"

u32_at() { od -An -tu4 -j"$2" -N4 "$1" | tr -d ' '; }
u64_at() { od -An -tu8 -j"$2" -N8 "$1" | tr -d ' '; }

crc32_file() {
    gzip -n -c "$1" | tail -c 8 | head -c 4 | od -An -tu4 | tr -d ' '
}

write_le32() { # write_le32 <file> <offset> <value>
    local value=$3
    printf "$(printf '\\%03o\\%03o\\%03o\\%03o' \
        $((value & 255)) $(((value >> 8) & 255)) \
        $(((value >> 16) & 255)) $(((value >> 24) & 255)))" |
        dd of="$1" bs=1 seek="$2" conv=notrunc status=none
}

write_le64() { # write_le64 <file> <offset> <value>
    local value=$3
    local low=$((value & 4294967295))
    local high=$(((value >> 32) & 4294967295))
    write_le32 "$1" "$2" "$low"
    write_le32 "$1" $(($2 + 4)) "$high"
}

patch_header() { # patch_header <header-block-file> <array-crc>
    header=$1
    array_crc=$2
    write_le32 "$header" 16 0
    write_le32 "$header" 88 "$array_crc"
    dd if="$header" bs=1 count=92 of="$WORK/hdr-live.bin" status=none
    header_crc=$(crc32_file "$WORK/hdr-live.bin")
    write_le32 "$header" 16 "$header_crc"
}

make_fixture() { # make_fixture <image> <uboot> <dtb>
    image=$1
    uboot=$2
    dtb=$3
    truncate -s 4M "$image"
    "$uboot" -d "$dtb" -c "host bind 0 $image 4096; gpt write host 0 \"uuid_disk=375a56f7-d6c9-4e81-b5f0-09d41ca89efe;name=boot_a,start=1M,size=1M;name=boot_b,start=2M,size=1M;\"" >/dev/null 2>&1
}

set_attrs() { # set_attrs <image> <boot_a attr u64> <boot_b attr u64>
    image=$1
    a_attr=$2
    b_attr=$3
    blocks=$(( $(wc -c < "$image") / 4096 ))
    pri_lba=$(u64_at "$image" $((4096 + 72)))
    num=$(u32_at "$image" $((4096 + 80)))
    esize=$(u32_at "$image" $((4096 + 84)))
    ent_blocks=$(((num * esize + 4095) / 4096))
    live_bytes=$((num * esize))

    dd if="$image" bs=4096 skip="$pri_lba" count="$ent_blocks" of="$WORK/entp.bin" status=none
    write_le64 "$WORK/entp.bin" 48 "$a_attr"
    write_le64 "$WORK/entp.bin" $((esize + 48)) "$b_attr"
    cp "$WORK/entp.bin" "$WORK/entb.bin"

    dd if="$WORK/entp.bin" bs=1 count="$live_bytes" of="$WORK/live.bin" status=none
    array_crc=$(crc32_file "$WORK/live.bin")

    dd if="$image" bs=4096 skip=1 count=1 of="$WORK/hdrp.bin" status=none
    patch_header "$WORK/hdrp.bin" "$array_crc"
    dd if="$image" bs=4096 skip=$((blocks - 1)) count=1 of="$WORK/hdrb.bin" status=none
    patch_header "$WORK/hdrb.bin" "$array_crc"
    bak_lba=$(u64_at "$WORK/hdrb.bin" 72)

    dd if="$WORK/entp.bin" of="$image" bs=4096 seek="$pri_lba" conv=notrunc status=none
    dd if="$WORK/hdrp.bin" of="$image" bs=4096 seek=1 conv=notrunc status=none
    dd if="$WORK/entb.bin" of="$image" bs=4096 seek="$bak_lba" conv=notrunc status=none
    dd if="$WORK/hdrb.bin" of="$image" bs=4096 seek=$((blocks - 1)) conv=notrunc status=none
}
