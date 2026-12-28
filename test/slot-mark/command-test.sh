#!/usr/bin/env bash
# Sandbox U-Boot tests for slot_mark_successful (requires UB/DTB sandbox build).
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
cd "$ROOT"
export WORK="$ROOT/tmp/gptwork"
. "$ROOT/test/slot-mark/gptfix.sh"
UB=${UB:-$ROOT/tmp/slot-mark-sandbox-build/u-boot}
DTB=${DTB:-$ROOT/tmp/slot-mark-sandbox-build/u-boot.dtb}
T="$ROOT/tmp/mark-tests"
mkdir -p "$T"
pass=0
fail=0

ok() { pass=$((pass + 1)); echo "PASS $1"; }
bad() { fail=$((fail + 1)); echo "FAIL $1: $2" >&2; }

run_mark() { # run_mark <image> <slot> [blocksize]
    img=$1
    slot=$2
    blksz=${3:-4096}
    case "$img" in /*) full=$img ;; *) full=$ROOT/$img ;; esac
    set +e
    "$UB" -d "$DTB" -c "host bind 0 $full $blksz; slot_mark_successful host 0 $slot" > "$T/out.log" 2>&1
    rc=$?
    set -e
}

run_mark_dev() { # run_mark_dev <image> <dev> <slot> <blksz>
    img=$1
    dev=$2
    slot=$3
    blksz=${4:-4096}
    case "$img" in /*) full=$img ;; *) full=$ROOT/$img ;; esac
    set +e
    "$UB" -d "$DTB" -c "host bind 0 $full $blksz; slot_mark_successful host $dev $slot" > "$T/out.log" 2>&1
    rc=$?
    set -e
}

expect_refuse() { # expect_refuse <name> <image> <slot> <msg>
    name=$1
    img=$2
    slot=$3
    msg=$4
    cp "$img" "$T/before.img"
    run_mark "$img" "$slot"
    if [ "$rc" -ne 0 ] && grep -aqF "$msg" "$T/out.log"; then
        if cmp -s "$T/before.img" "$img"; then
            ok "$name"
        else
            bad "$name" "image changed on refusal"
        fi
    else
        bad "$name" "rc=$rc output=$(grep -a 'slot_mark_successful' "$T/out.log" | tr -d '\r' | tail -1)"
    fi
}

allowed_diff() { # allowed_diff <before> <after> <pri-attr-off> <bak-attr-off> <pri-header-off> <bak-header-off>
    before=$1
    after=$2
    pri_attr=$3
    bak_attr=$4
    pri=$5
    bak=$6
    cmp -l "$before" "$after" | awk -v pa="$pri_attr" -v ba="$bak_attr" -v p="$pri" -v b="$bak" '
        {
            o = $1 - 1
            ok = (o == pa || o == ba)
            if (!ok && o >= p + 16 && o <= p + 19) ok = 1
            if (!ok && o >= p + 88 && o <= p + 91) ok = 1
            if (!ok && o >= b + 16 && o <= b + 19) ok = 1
            if (!ok && o >= b + 88 && o <= b + 91) ok = 1
            if (!ok) { print "unexpected diff at " o; bad = 1 }
        }
        END { exit bad }
    '
}

# 1. No active slot.
make_fixture "$ROOT/tmp/fixture.img" "$UB" "$DTB"
cp "$ROOT/tmp/fixture.img" "$T/none.img"
expect_refuse "no-active" "$T/none.img" a "exactly one boot slot must have the active bit set"

# 2. Active A + full ABL attributes 0x3F; marks only bit 54 and both CRCs.
make_fixture "$ROOT/tmp/fixture.img" "$UB" "$DTB"
set_attrs "$ROOT/tmp/fixture.img" 0x003F000000000000 0
cp "$ROOT/tmp/fixture.img" "$T/before.img"
run_mark "tmp/fixture.img" a
if [ "$rc" -eq 0 ] && grep -aqF "boot_a successful=1 written to GPT primary and backup" "$T/out.log"; then
    attr=$(od -An -tx1 -j $((8192 + 54)) -N1 "$ROOT/tmp/fixture.img" | tr -d ' \n')
    if [ "$attr" = "7f" ] && allowed_diff "$T/before.img" "$ROOT/tmp/fixture.img" $((8192 + 54)) $((1019 * 4096 + 54)) 4096 $((1023 * 4096)); then
        ok "mark-a-preserves-other-bits"
    else
        bad "mark-a-preserves-other-bits" "attr=$attr or unexpected bytes changed"
    fi
else
    bad "mark-a-preserves-other-bits" "rc=$rc"
fi

# 3. Already successful: no write, no file change.
cp "$ROOT/tmp/fixture.img" "$T/success.img"
cp "$T/success.img" "$T/before.img"
run_mark "tmp/mark-tests/success.img" a
if [ "$rc" -eq 0 ] && grep -aqF "boot_a already has successful=1; no write" "$T/out.log" &&
   cmp -s "$T/before.img" "$T/success.img"; then
    ok "already-successful-no-write"
else
    bad "already-successful-no-write" "rc=$rc"
fi

# 4. Wrong running slot.
expect_refuse "wrong-slot" "$T/success.img" b "running slot b does not match the active GPT slot"

# 5. Active B, slot B succeeds, A untouched.
make_fixture "$ROOT/tmp/fixture.img" "$UB" "$DTB"
set_attrs "$ROOT/tmp/fixture.img" 0 0x003F000000000000
cp "$ROOT/tmp/fixture.img" "$T/before.img"
run_mark "tmp/fixture.img" b
if [ "$rc" -eq 0 ] && grep -aqF "boot_b successful=1 written" "$T/out.log"; then
    a_attr=$(od -An -tx1 -j $((8192 + 54)) -N1 "$ROOT/tmp/fixture.img" | tr -d ' \n')
    b_attr=$(od -An -tx1 -j $((8192 + 128 + 54)) -N1 "$ROOT/tmp/fixture.img" | tr -d ' \n')
    if [ "$a_attr" = "00" ] && [ "$b_attr" = "7f" ] &&
       allowed_diff "$T/before.img" "$ROOT/tmp/fixture.img" $((8192 + 128 + 54)) $((1019 * 4096 + 128 + 54)) 4096 $((1023 * 4096)); then
        ok "mark-b"
    else
        bad "mark-b" "a_attr=$a_attr b_attr=$b_attr"
    fi
else
    bad "mark-b" "rc=$rc"
fi

# 6. Both active.
make_fixture "$ROOT/tmp/fixture.img" "$UB" "$DTB"
set_attrs "$ROOT/tmp/fixture.img" 0x003F000000000000 0x003F000000000000
cp "$ROOT/tmp/fixture.img" "$T/both.img"
expect_refuse "both-active" "$T/both.img" a "exactly one boot slot must have the active bit set"

# 7. Active A with priority 1, B inactive with other bits set.
make_fixture "$ROOT/tmp/fixture.img" "$UB" "$DTB"
set_attrs "$ROOT/tmp/fixture.img" 0x0005000000000000 0x003B000000000000
cp "$ROOT/tmp/fixture.img" "$T/active-a-only.img"
cp "$ROOT/tmp/fixture.img" "$T/before.img"
run_mark "tmp/mark-tests/active-a-only.img" a
if [ "$rc" -eq 0 ] && grep -aqF "boot_a successful=1 written" "$T/out.log"; then
    a_attr=$(od -An -tx1 -j $((8192 + 54)) -N1 "$ROOT/tmp/mark-tests/active-a-only.img" | tr -d ' \n')
    b_attr=$(od -An -tx1 -j $((8192 + 128 + 54)) -N1 "$ROOT/tmp/mark-tests/active-a-only.img" | tr -d ' \n')
    if [ "$a_attr" = "45" ] && [ "$b_attr" = "3b" ] && allowed_diff "$T/before.img" "$T/active-a-only.img" $((8192 + 54)) $((1019 * 4096 + 54)) 4096 $((1023 * 4096)); then
        ok "only-target-active-slot-marked"
    else
        bad "only-target-active-slot-marked" "a_attr=$a_attr b_attr=$b_attr"
    fi
else
    bad "only-target-active-slot-marked" "rc=$rc"
fi

# 8. Active A but unbootable.
make_fixture "$ROOT/tmp/fixture.img" "$UB" "$DTB"
set_attrs "$ROOT/tmp/fixture.img" 0x0084000000000000 0
cp "$ROOT/tmp/fixture.img" "$T/unboot.img"
expect_refuse "unbootable-refused" "$T/unboot.img" a "is marked unbootable"

# 9. Unbootable already successful is still refused.
make_fixture "$ROOT/tmp/fixture.img" "$UB" "$DTB"
set_attrs "$ROOT/tmp/fixture.img" 0x00C4000000000000 0
cp "$ROOT/tmp/fixture.img" "$T/unboot-succ.img"
expect_refuse "unbootable-successful-refused" "$T/unboot-succ.img" a "is marked unbootable"

# 10. Corrupt primary header CRC.
make_fixture "$ROOT/tmp/fixture.img" "$UB" "$DTB"
set_attrs "$ROOT/tmp/fixture.img" 0x003F000000000000 0
printf '\001' | dd of="$ROOT/tmp/fixture.img" bs=1 seek=$((4096 + 56)) conv=notrunc status=none
cp "$ROOT/tmp/fixture.img" "$T/badhdr.img"
expect_refuse "primary-header-crc-refused" "$T/badhdr.img" a "primary GPT header CRC is wrong"

# 11. Corrupt backup header CRC.
make_fixture "$ROOT/tmp/fixture.img" "$UB" "$DTB"
set_attrs "$ROOT/tmp/fixture.img" 0x003F000000000000 0
printf '\001' | dd of="$ROOT/tmp/fixture.img" bs=1 seek=$((1023 * 4096 + 56)) conv=notrunc status=none
cp "$ROOT/tmp/fixture.img" "$T/badhdrb.img"
expect_refuse "backup-header-crc-refused" "$T/badhdrb.img" a "backup GPT header CRC is wrong"

# 12. Primary entry attr changed without array CRC update.
make_fixture "$ROOT/tmp/fixture.img" "$UB" "$DTB"
set_attrs "$ROOT/tmp/fixture.img" 0x003F000000000000 0
printf '\100' | dd of="$ROOT/tmp/fixture.img" bs=1 seek=$((8192 + 54)) conv=notrunc status=none
cp "$ROOT/tmp/fixture.img" "$T/badarray.img"
expect_refuse "primary-array-crc-refused" "$T/badarray.img" a "GPT entry array CRC mismatch"

# 12b. Backup entry attr changed without backup array CRC update.
make_fixture "$ROOT/tmp/fixture.img" "$UB" "$DTB"
set_attrs "$ROOT/tmp/fixture.img" 0x003F000000000000 0
printf '\100' | dd of="$ROOT/tmp/fixture.img" bs=1 seek=$((1019 * 4096 + 54)) conv=notrunc status=none
cp "$ROOT/tmp/fixture.img" "$T/badarrayb.img"
expect_refuse "backup-array-crc-refused" "$T/badarrayb.img" a "GPT entry array CRC mismatch"

# 13. Backup array valid by itself but differs from primary (boot_b attr differs).
make_fixture "$ROOT/tmp/fixture.img" "$UB" "$DTB"
set_attrs "$ROOT/tmp/fixture.img" 0x003F000000000000 0
img="$ROOT/tmp/fixture.img"
blocks=1024
bak_lba=1019
dd if="$img" bs=4096 skip="$bak_lba" count=4 of="$T/entb.bin" status=none
write_le64 "$T/entb.bin" $((128 + 48)) 0x0002000000000000
dd if="$T/entb.bin" bs=1 count=$((128 * 128)) of="$T/liveb.bin" status=none
acrc=$(crc32_file "$T/liveb.bin")
dd if="$img" bs=4096 skip=$((blocks - 1)) count=1 of="$T/hdrb.bin" status=none
patch_header "$T/hdrb.bin" "$acrc"
dd if="$T/entb.bin" of="$img" bs=4096 seek="$bak_lba" conv=notrunc status=none
dd if="$T/hdrb.bin" of="$img" bs=4096 seek=$((blocks - 1)) conv=notrunc status=none
cp "$img" "$T/differ.img"
expect_refuse "arrays-differ-refused" "$T/differ.img" a "primary and backup GPT headers disagree"

# 14. Missing boot_b.
truncate -s 4M "$ROOT/tmp/fixture.img"
"$UB" -d "$DTB" -c "host bind 0 $ROOT/tmp/fixture.img 4096; gpt write host 0 \"uuid_disk=375a56f7-d6c9-4e81-b5f0-09d41ca89efe;name=boot_a,start=1M,size=1M;\"" >/dev/null 2>&1
set_attrs "$ROOT/tmp/fixture.img" 0x003F000000000000 0
cp "$ROOT/tmp/fixture.img" "$T/missing.img"
expect_refuse "missing-boot-b-refused" "$T/missing.img" a "GPT lacks boot_a or boot_b"

# 15. Duplicate boot_a.
truncate -s 4M "$ROOT/tmp/fixture.img"
"$UB" -d "$DTB" -c "host bind 0 $ROOT/tmp/fixture.img 4096; gpt write host 0 \"uuid_disk=375a56f7-d6c9-4e81-b5f0-09d41ca89efe;name=boot_a,start=1M,size=1M;name=boot_a,start=2M,size=1M;\"" >/dev/null 2>&1
set_attrs "$ROOT/tmp/fixture.img" 0x003F000000000000 0
cp "$ROOT/tmp/fixture.img" "$T/dup.img"
expect_refuse "duplicate-boot-a-refused" "$T/dup.img" a "duplicate boot_a entry"

# 16. Wrong block size.
make_fixture "$ROOT/tmp/fixture.img" "$UB" "$DTB"
set_attrs "$ROOT/tmp/fixture.img" 0x003F000000000000 0
cp "$ROOT/tmp/fixture.img" "$T/blksz.img"
cp "$ROOT/tmp/fixture.img" "$T/before.img"
run_mark "tmp/mark-tests/blksz.img" a 512
if [ "$rc" -ne 0 ] && grep -aqF "block size is 512, need 4096" "$T/out.log" &&
   cmp -s "$T/before.img" "$T/blksz.img"; then
    ok "wrong-blocksize-refused"
else
    bad "wrong-blocksize-refused" "rc=$rc"
fi

# 17. Invalid arguments.
run_mark_dev "tmp/fixture.img" 0 c 4096
if [ "$rc" -ne 0 ] && grep -aqF "slot must be a or b" "$T/out.log"; then ok "invalid-slot"; else bad "invalid-slot" "rc=$rc"; fi
run_mark_dev "tmp/fixture.img" 0 aa 4096
if [ "$rc" -ne 0 ] && grep -aqF "slot must be a or b" "$T/out.log"; then ok "long-slot"; else bad "long-slot" "rc=$rc"; fi
run_mark_dev "tmp/fixture.img" x a 4096
if [ "$rc" -ne 0 ] && grep -aqF "is not a device number" "$T/out.log"; then ok "bad-devnum"; else bad "bad-devnum" "rc=$rc"; fi

# 18. Read-only backing file: write fails, command reports it and does not retry crash.
make_fixture "$ROOT/tmp/fixture.img" "$UB" "$DTB"
set_attrs "$ROOT/tmp/fixture.img" 0x003F000000000000 0
cp "$ROOT/tmp/fixture.img" "$T/ro.img"
cp "$T/ro.img" "$T/before.img"
chmod 444 "$T/ro.img"
run_mark "tmp/mark-tests/ro.img" a
chmod 644 "$T/ro.img"
if [ "$rc" -ne 0 ] && grep -aqF "FAILED: primary GPT entry write" "$T/out.log" &&
   cmp -s "$T/before.img" "$T/ro.img"; then
    ok "readonly-write-failure"
else
    bad "readonly-write-failure" "rc=$rc output=$(grep -a 'slot_mark_successful' "$T/out.log" | tr -d '\r' | tail -2 | tr '\n' ' ')"
fi

# 19. 96-entry table (factory entry count): live array is 0x3000 bytes (3 blocks).
make_fixture "$ROOT/tmp/fixture.img" "$UB" "$DTB"
set_attrs "$ROOT/tmp/fixture.img" 0x003F000000000000 0
img="$ROOT/tmp/fixture.img"
dd if="$img" bs=1 count=$((96 * 128)) skip=8192 of="$T/live96.bin" status=none
acrc=$(crc32_file "$T/live96.bin")
for off in 4096 $((1023 * 4096)); do
    dd if="$img" bs=4096 skip=$((off / 4096)) count=1 of="$T/h.bin" status=none
    write_le32 "$T/h.bin" 80 96
    patch_header "$T/h.bin" "$acrc"
    dd if="$T/h.bin" of="$img" bs=4096 seek=$((off / 4096)) conv=notrunc status=none
done
cp "$img" "$T/before.img"
cp "$img" "$T/96.img"
run_mark "tmp/mark-tests/96.img" a
if [ "$rc" -eq 0 ] && grep -aqF "boot_a successful=1 written" "$T/out.log"; then
    attr=$(od -An -tx1 -j $((8192 + 54)) -N1 "$T/96.img" | tr -d ' \n')
    if [ "$attr" = "7f" ] && allowed_diff "$T/before.img" "$T/96.img" $((8192 + 54)) $((1019 * 4096 + 54)) 4096 $((1023 * 4096)); then
        ok "96-entry-factory-count"
    else
        bad "96-entry-factory-count" "attr=$attr"
    fi
else
    bad "96-entry-factory-count" "rc=$rc output=$(grep -a 'slot_mark_successful' "$T/out.log" | tr -d '\r' | tail -1)"
fi

# 20. Active A with priority 0 is not an ABL active slot and is refused.
make_fixture "$ROOT/tmp/fixture.img" "$UB" "$DTB"
set_attrs "$ROOT/tmp/fixture.img" 0x0004000000000000 0
cp "$ROOT/tmp/fixture.img" "$T/prio0.img"
expect_refuse "active-priority-zero-refused" "$T/prio0.img" a "active boot_a has priority 0"

echo "RESULT pass=$pass fail=$fail"
[ "$fail" -eq 0 ]
