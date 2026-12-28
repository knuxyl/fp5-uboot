#!/usr/bin/env bash
# Check the slot_mark environment gate without storage: only direct ABL
# cmdline evidence (slot_source=cmdline, abl_pick set, matching slot and one
# device) may call slot_mark_successful; a chainloaded U-Boot
# (slot_source=chainload from the chainload marker token) skips the call, and
# a failed call is reported on the panel while boot continues.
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

declare -A OTHER_ENV=()
setenv() {
    local name=$1
    shift
    if [[ "$name" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
        if [ "$#" -eq 0 ]; then
            unset "$name"
        else
            printf -v "$name" '%s' "$*"
        fi
    elif [ "$#" -eq 0 ]; then
        unset "OTHER_ENV[$name]"
    else
        OTHER_ENV["$name"]=$*
    fi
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

MARK_CALLS=()
slot_mark_successful() {
    MARK_CALLS+=("$*")
    return "${CASE_MARK_RC:-0}"
}

slot_abl() {
    setenv abl_pick "${STUB_ABL_PICK}"
    if [ -n "${STUB_CHAIN:-}" ]; then
        setenv abl_chain 1
    else
        setenv abl_chain
    fi
    if [ "${STUB_ABL_PICK}" = A ]; then
        setenv abl_suffix _a
    elif [ "${STUB_ABL_PICK}" = B ]; then
        setenv abl_suffix _b
    else
        setenv abl_suffix
    fi
}

misc_read() {
    setenv slot_suffix "${STUB_MISC}"
}

reset_case() {
    MARK_CALLS=()
    slot_mark_status=
    slot_mark_out=
    stdout=nulldev
    stderr=nulldev
    slot_source=cmdline
    abl_pick=B
    abl_chain=
    uboot_slot=B
    a_dev=4
    b_dev=4
}

reset_decide() {
    reset_case
    a_kind=none
    b_kind=none
    slot_source=
    uboot_slot=
    both_uboot=
    other_slot=
    other_id=
    other_dev=
    abl_pick=
    abl_suffix=
    abl_chain=
    slot_suffix=
    STUB_ABL_PICK=
    STUB_CHAIN=
    STUB_MISC=
    OTHER_ENV=([fastboot.current-slot]=stale)
}

assert() {
    local name=$1
    shift
    if "$@"; then
        echo "PASS $name"
    else
        echo "TEST ERROR: $name failed" >&2
        exit 1
    fi
}

check_call() {
    [ "${#MARK_CALLS[@]}" -eq 1 ] && [ "${MARK_CALLS[0]}" = "${1:-scsi 4 B}" ]
}

check_no_call() {
    [ "${#MARK_CALLS[@]}" -eq 0 ] && [ -z "${slot_mark_status}" ] && [ "$stdout" = nulldev ]
}

# Direct ABL cmdline evidence and one device: the command is called.
reset_case
CASE_MARK_RC=0
run slot_mark
assert mark-cmdline-ok check_call
[ "$slot_mark_status" = "ok" ] && [ "$stdout" = "nulldev" ] &&
    [ -z "$(run slot_mark_notice)" ] &&
    echo "PASS mark-cmdline-status" || { echo "TEST ERROR: mark-cmdline-status failed" >&2; exit 1; }

# A, uppercase slot argument.
reset_case
abl_pick=A
uboot_slot=A
CASE_MARK_RC=0
run slot_mark
assert mark-slot-a check_call "scsi 4 A"

# A failed write leaves slot_mark_status=failed and the notice prints only
# after the screen draw, while boot continues.
reset_case
CASE_MARK_RC=1
run slot_mark
assert mark-failure-called check_call
[ "$slot_mark_status" = "failed" ] && [ "$stdout" = "nulldev" ] ||
    { echo "TEST ERROR: mark-failure-status failed" >&2; exit 1; }
stdout=vidconsole
out=$(run slot_mark_notice)
stdout=nulldev
[[ "$out" == *"GPT slot mark failed; ABL retry countdown continues"* ]] &&
    echo "PASS mark-failure-reported" || { echo "TEST ERROR: mark-failure-reported failed" >&2; exit 1; }

# Every non-direct or ambiguous source must skip the command.
for source in image misc default none; do
    reset_case
    slot_source=$source
    CASE_MARK_RC=0
    run slot_mark
    assert "skip-source-$source" check_no_call
done

for skip in empty-abl-pick slot-mismatch empty-a-dev split-devices; do
    reset_case
    case "$skip" in
        empty-abl-pick) abl_pick= ;;
        slot-mismatch) uboot_slot=A ;;
        empty-a-dev) a_dev= ;;
        split-devices) b_dev=5 ;;
    esac
    CASE_MARK_RC=0
    run slot_mark
    assert "skip-$skip" check_no_call
done

# slot_decide uses the ABL cmdline when one slot holds U-Boot and it matches
# the detected slot, and still skips the mark on mismatch, missing cmdline or
# non-cmdline fallbacks.
reset_decide
a_kind=uboot
b_kind=boot
STUB_ABL_PICK=A
run slot_decide >/dev/null
CASE_MARK_RC=0
run slot_mark
assert decide-single-uboot-a \
    test "$slot_source" = cmdline -a "$uboot_slot" = A -a "${OTHER_ENV[fastboot.current-slot]:-}" = a -a "${#MARK_CALLS[@]}" -eq 1 -a "${MARK_CALLS[0]}" = "scsi 4 A"

reset_decide
a_kind=boot
b_kind=uboot
STUB_ABL_PICK=B
run slot_decide >/dev/null
CASE_MARK_RC=0
run slot_mark
assert decide-single-uboot-b \
    test "$slot_source" = cmdline -a "$uboot_slot" = B -a "${OTHER_ENV[fastboot.current-slot]:-}" = b -a "${#MARK_CALLS[@]}" -eq 1 -a "${MARK_CALLS[0]}" = "scsi 4 B"

reset_decide
a_kind=uboot
b_kind=boot
STUB_ABL_PICK=B
run slot_decide >/dev/null
CASE_MARK_RC=0
run slot_mark
assert decide-single-uboot-mismatch-skip \
    test "$slot_source" = image -a "$uboot_slot" = A -a "${OTHER_ENV[fastboot.current-slot]:-}" = a
assert decide-single-uboot-mismatch-no-call check_no_call

reset_decide
a_kind=uboot
b_kind=boot
run slot_decide >/dev/null
CASE_MARK_RC=0
run slot_mark
assert decide-single-uboot-no-cmdline-skip \
    test "$slot_source" = image -a "$uboot_slot" = A -a "${OTHER_ENV[fastboot.current-slot]:-}" = a
assert decide-single-uboot-no-cmdline-no-call check_no_call

reset_decide
a_kind=uboot
b_kind=uboot
STUB_ABL_PICK=B
run slot_decide >/dev/null
CASE_MARK_RC=0
run slot_mark
assert decide-both-uboot-cmdline \
    test "$slot_source" = cmdline -a "$uboot_slot" = B -a "${OTHER_ENV[fastboot.current-slot]:-}" = b -a "${#MARK_CALLS[@]}" -eq 1 -a "${MARK_CALLS[0]}" = "scsi 4 B"

reset_decide
a_kind=uboot
b_kind=uboot
STUB_ABL_PICK=A
STUB_CHAIN=1
run slot_decide >/dev/null
CASE_MARK_RC=0
run slot_mark
assert decide-both-uboot-chainload-skip \
    test "$slot_source" = chainload -a "$uboot_slot" = A -a "${OTHER_ENV[fastboot.current-slot]:-}" = a
assert decide-both-uboot-chainload-no-call check_no_call

reset_decide
a_kind=uboot
b_kind=boot
STUB_ABL_PICK=A
STUB_CHAIN=1
run slot_decide >/dev/null
CASE_MARK_RC=0
run slot_mark
assert decide-single-uboot-chainload-skip \
    test "$slot_source" = chainload -a "$uboot_slot" = A -a "${OTHER_ENV[fastboot.current-slot]:-}" = a
assert decide-single-uboot-chainload-no-call check_no_call

reset_decide
a_kind=uboot
b_kind=uboot
STUB_MISC=B
run slot_decide >/dev/null
CASE_MARK_RC=0
run slot_mark
assert decide-both-uboot-misc-fallback-skip \
    test "$slot_source" = misc -a "$uboot_slot" = B -a "${OTHER_ENV[fastboot.current-slot]:-}" = b
assert decide-both-uboot-misc-fallback-no-call check_no_call

reset_decide
a_kind=boot
b_kind=boot
run slot_decide >/dev/null
CASE_MARK_RC=0
run slot_mark
assert decide-no-uboot-skip \
    test "$slot_source" = none -a "$uboot_slot" = RAM -a "${OTHER_ENV[fastboot.current-slot]:-}" = a
assert decide-no-uboot-no-call check_no_call

# Real slot_boot_cmdline marks only a U-Boot target as chainloaded.
FDT_LAST=
fdt() { FDT_LAST="$*"; }
reset_case
ub_sfx=a
ub_kind=uboot
serial=
run slot_boot_cmdline
if [ "$FDT_LAST" = "set /chosen bootargs androidboot.slot_suffix=_a androidboot.u-boot-chainloaded=1" ]; then
    echo "PASS boot-cmdline-chainload-uboot"
else
    echo "TEST ERROR: boot-cmdline-chainload-uboot: $FDT_LAST" >&2
    exit 1
fi
reset_case
ub_sfx=b
ub_kind=boot
serial=
run slot_boot_cmdline
if [ "$FDT_LAST" = "set /chosen bootargs androidboot.slot_suffix=_b" ]; then
    echo "PASS boot-cmdline-chainload-non-uboot"
else
    echo "TEST ERROR: boot-cmdline-chainload-non-uboot: $FDT_LAST" >&2
    exit 1
fi

# Real slot_abl sets abl_chain from the chainload marker and still reads the slot.
(
    unset -f slot_abl
    fdt() {
        if [ "$1" = addr ]; then return 0; fi
        if [ "$1" = get ] && [ "$2" = value ] && [ "$5" = bootargs ]; then
            printf -v "$3" '%s' "androidboot.serialno=1 androidboot.u-boot-chainloaded=1 androidboot.slot_suffix=_a"
            return 0
        fi
        return 1
    }
    reset_decide
    prevbl_fdt_addr=0xafdfe000
    fdtcontroladdr=0x9fc00000
    run slot_abl
    [ "$abl_chain" = 1 ] && [ "$abl_pick" = A ] && [ "$abl_suffix" = _a ]
) && echo "PASS real-slot-abl-chainload-marker" || { echo "TEST ERROR: real-slot-abl-chainload-marker failed" >&2; exit 1; }

# End to end: real slot_boot_cmdline writes the marker, real slot_abl reads it,
# slot_decide sets slot_source=chainload and slot_mark makes no call.
(
    unset -f slot_abl
    FDT_BOOTARGS=
    fdt() {
        case "$1" in
            addr) return 0 ;;
            set)
                if [ "$2" = /chosen ] && [ "$3" = bootargs ]; then
                    FDT_BOOTARGS=$4
                    return 0
                fi
                return 1 ;;
            get)
                if [ "$2" = value ] && [ "$4" = /chosen ] && [ "$5" = bootargs ]; then
                    printf -v "$3" '%s' "$FDT_BOOTARGS"
                    return 0
                fi
                return 1 ;;
        esac
        return 1
    }
    reset_decide
    a_kind=uboot
    b_kind=uboot
    prevbl_fdt_addr=0xafdfe000
    fdtcontroladdr=0x9fc00000
    ub_sfx=a
    ub_kind=uboot
    serial=
    run slot_boot_cmdline
    run slot_decide >/dev/null
    CASE_MARK_RC=0
    run slot_mark
    [ "$slot_source" = chainload ] && [ "$uboot_slot" = A ] &&
        [ "${OTHER_ENV[fastboot.current-slot]:-}" = a ] &&
        [ "${#MARK_CALLS[@]}" -eq 0 ] && [ -z "$slot_mark_status" ]
) && echo "PASS chainload-end-to-end" || { echo "TEST ERROR: chainload-end-to-end failed" >&2; exit 1; }

echo "ALL SLOT MARK GATE CASES PASSED"
