# U-Boot patches

Patches that modify U-Boot are kept here and applied by CMake to a temporary
copy of the U-Boot source in `build/uboot-src`.  The fetched source under
`deps/` is never modified.

The active patch folders are:

- `patches/master/` — applied when building the U-Boot main branch.
- `patches/release/` — applied when building the latest U-Boot release.

Each folder holds three patches:

- `fp5-dts-rtc-allow-set-time-and-usb-host-role.patch` — the DTS patch.  It
  applies to both the current main branch and the current release, so the same
  file is kept in both folders.  The filename is kept for continuity; the
  patch no longer adds `allow-set-time` (see below).
- `fp5-usb-composite-fastboot-ums.patch` — the owner-authorized composite
  gadget, fastboot download-recovery, active-slot `getvar` and console-record
  overflow recovery patch.  The main and release copies differ where the
  upstream files differ (the release tree has no SuperSpeed UMS descriptors
  and keeps its plain fastboot loop in `cmd/fastboot.c`).
- `fp5-slot-mark-successful-gpt.patch` — the owner-authorized 2026-12-22
  ABL slot-success patch.  It edits `cmd/gpt.c` and applies identically to
  main and the current release because that file is identical in both cached
  trees.  It adds `slot_mark_successful`, the only command that sets bit 54
  (`successful`) in a GPT entry.  `src/fp5.env` calls it only with direct ABL
  cmdline evidence that the running U-Boot slot is the active slot.

## DTS patch

It edits one file in the U-Boot tree:
`dts/upstream/src/arm64/qcom/qcm6490-fairphone-fp5.dts`.

- Adds `role-switch-default-mode = "host"` to `&usb_1`, which already has
  `dr_mode = "otg"` and `usb-role-switch`.

The earlier `allow-set-time` property on `&pmk8350_rtc` was removed on
2026-12-18.  The PMK8350 RTC is shared with the modem and is read-only at the
SPMI arbiter: the kernel's `rtc-pm8xxx` write to control register `0x6146` is
rejected with `disallowed SPMI write to sid=0, addr=0x6146`.  Without
`allow-set-time`, `rtc-pm8xxx` takes the nvmem/UEFI offset path and returns
`-ENODEV` without any SPMI write.  The filename is kept for continuity.

`role-switch-default-mode` is read by the Linux `dwc3` driver when the kernel
boots with the U-Boot control DTB.  U-Boot's own drivers do not read it (it has
no PM8xxx RTC driver, and `dwc3_generic` stays peripheral for
`dr_mode = "otg"`).

## Composite fastboot + UMS patch

It edits eight files in the U-Boot tree:

- `drivers/usb/gadget/f_fastboot.c` — registers the combined
  `usb_dnl_fastboot_ums` bind callback, which adds `f_fastboot` and then
  `f_mass_storage` to one configuration.  If no UMS device is available or
  the mass-storage function fails to bind, the configuration keeps fastboot
  and exports no UMS disk.  Fastboot reset now triggers detach instead of
  unregistering the composite from inside a completion callback.  It also
  adds a 5 s download inactivity timeout (`FASTBOOT_DOWNLOAD_TIMEOUT_MS`):
  after the host answers `DATA` and then stops sending image data, the
  pending OUT request is dequeued, the download counters are cleared and the
  request is re-queued with `rx_handler_command()` as its completion.  The
  first packet after an idle gap of at least 5 s is handled as a command
  instead of image data, and any short printable fastboot command packet
  received during an active download is also handled as a command so
  repeated probes cannot keep resetting the timeout.  The state is cleared on download
  completion, on unbind, on disable and on alternate-setting changes.
- `drivers/usb/gadget/f_mass_storage.c` — `sleep_thread()` observes
  `g_dnl_detach()` and, with `CONFIG_CMD_UMS_ABORT_KEYED`, any physical key, so
  a key press cancels a blocked UMS or composite session.  It also calls
  `fastboot_usb_poll()` after handling USB interrupts so a composite session
  recovers during the UMS wait loop.  It clears the global common pointer on
  unbind, releases the common state if `fsg_add()` fails, and uses each LUN's
  own block size.
- `include/fastboot.h` — declares `fastboot_data_reset()` and
  `fastboot_usb_poll()`.
- `include/usb_mass_storage.h` — exports `ums_init()`, `ums_fini()` and
  `ums_get()` for the composite command.
- `cmd/usb_mass_storage.c` — exports the UMS device-list helpers and adds the
  `fastboot_ums` command.  `fastboot_ums <controller> [<devtype>] <dev[:part]>`
  initializes the UMS backing device, registers `usb_dnl_fastboot_ums`, and
  services fastboot interrupts, `fastboot_usb_poll()` and `fsg_main_thread()`
  in one loop.  With no device argument, or when UMS setup or binding fails,
  the command keeps fastboot running with no UMS disk.  Any physical key,
  `g_dnl_detach()`, a cable error or a host SCSI eject ends the session and
  unregisters both functions.
- `drivers/fastboot/fb_command.c` — adds `fastboot_data_reset()`, which
  clears the previous `image_size`, the exported `filesize` and the static
  expected and received download byte counters without sending a response.
  In `fastboot_multiresponse()`, the OEM console branch maps
  `console_record_readline()` returning `-ENOSPC` (the record overflow flag
  `GD_FLG_RECORD_OVF` is set) to `console_record_reset()` plus an
  `INFO Console record overflowed; buffer cleared` response.  The next
  automatic multiresponse call finds the record empty and returns `OKAY`
  instead of stock U-Boot staying stuck on `Error reading console`.
- `drivers/fastboot/fb_getvar.c` — `getvar_current_slot()` reads
  `fastboot.current-slot` from the environment and returns it when non-empty;
  otherwise it keeps stock `"a"`.  `src/fp5.env` sets that variable from
  `slot_decide`'s `uboot_slot` (`B` gives `b`, everything else `a`).  This
  makes `fastboot getvar current-slot` and `fastboot getvar all` report the
  slot selected at boot (ABL's cmdline when both slots hold U-Boot).  Main
  uses `CONFIG_IS_ENABLED(ENV_SUPPORT, ...)` like the other getvars; the
  release calls `env_get()` directly.
- `drivers/fastboot/fb_usb.c` (main) and `cmd/fastboot.c` (release) — the
  plain fastboot USB service loop calls `fastboot_usb_poll()` after each
  interrupt.

The environment calls `fastboot_ums 0 scsi <LUN list>` for UFS and
`fastboot_ums 0 mmc <dev>` for MMC, or `fastboot_ums 0` with no device when
the selected UMS device is absent; the command keeps fastboot available with
no UMS disk whenever UMS cannot start.  The standalone `fastboot` and `ums`
commands keep their existing interfaces; standalone UMS also gains the
key/detach cancellation.

A host that is killed or times out during a fastboot `download` normally
leaves `rx_handler_dl_image()` installed, so later commands are consumed as
image data and are never answered.  The patch returns the gadget to command
mode after 5 s without download data, also treats the first packet after
an idle gap as a command, and recognizes a short printable fastboot command
packet during a download as a command.  It covers plain fastboot, the composite
`fastboot_ums` loop and the UMS `sleep_thread()` wait loop.  The reset clears
`fastboot_dl_active`, `fastboot_bytes_expected` and `fastboot_bytes_received`.
An SD write that is already running synchronously is not interrupted by this
timeout.

The console-record output buffer is 128 KiB
(`CONFIG_CONSOLE_RECORD_OUT_SIZE=0x20000`) in `src/fp5.config`; the full
`printenv` output is about 65 KiB, so the old 0x6000-byte (24 KiB) buffer
overflowed and set `GD_FLG_RECORD_OVF`.  With the larger buffer a full
`printenv` fits; if any output still overflows, the `oem console` branch above
clears the record and reports the overflow once.

## Slot success-mark patch

ABL stores A/B slot state in byte 54 of the GPT entry attributes at the start
and end of UFS LU4 (`scsi 4`), not inside the `boot_a`/`boot_b` partitions.
The bit is in the GPT entry for `boot_<slot>` in both the primary and backup
GPT copies.  Stock U-Boot cannot change one attribute bit safely: `gpt write`
rewrites the whole table from a partition list and clears all ABL attributes,
`gpt repair` overwrites one copy from the other, and stock `gpt` has no
attribute-set command (the optional `gpt set-bootable` sets the unrelated
legacy-BIOS bit 2 and is disabled on the phone).  A shell-only read-modify-
write would also have to parse both headers and the live entry array, validate
links and CRCs, recompute both CRCs over the live 96-entry length, and write
both copies; hush has no CRC command and no safe structured binary edit.
That is why the write logic is a U-Boot C patch and `.env` only decides when
to call it.

The patch adds the `slot_mark_successful <interface> <dev> <slot>` command to
`cmd/gpt.c`:

- Requires a 4096-byte block device and validates both GPT copies: `EFI PART`,
  revision 1.0, `header_size=92`, reserved word zero, 4096-byte blocks,
  reciprocal `my_lba`/`alternate_lba` (primary 1, backup `desc->lba-1`), valid
  usable range, 128-byte entries, live entry count from the headers (up to
  0x4000 bytes of entry array; factory uses 96 entries, U-Boot writes 128),
  entry arrays inside their reserved areas, both header CRCs and both array
  CRCs, matching common header fields, and byte-identical primary and backup
  entry arrays.
- Locates exactly one UTF-16LE `boot_a` and one `boot_b` entry by name; checks
  their type GUIDs and partition ranges; requires exactly one of them to have
  active bit 50 set; requires the requested running slot to match it; and
  requires that active entry to have nonzero priority (bits 48-49), as ABL's
  `GetActiveSlot` does.
- Refuses if the target has unbootable bit 55 set.  If successful bit 54 is
  already set it prints `already has successful=1; no write` and returns
  success without writing.
- Sets only bit 54 in the target entry of both in-memory entry arrays (all
  other bits and bytes are preserved), recomputes the array CRC over the live
  `num_entries * 128` bytes and each header CRC over 92 bytes, then writes in
  order: primary entry array, primary header, backup entry array, backup
  header.  It reads all four blocks back and verifies exact bytes, header and
  array CRCs, and that the target attribute changed by only the success bit.
  It refuses on any mismatch and does not retry with broader writes.
- The write path is the synchronous `blk_dwrite()` stack. U-Boot's SCSI
  `scsi_setup_write_ext()` sets the FUA bit in every WRITE(10) CDB, so each
  write requests bypass of the device write cache; an immediate `blk_dread()`
  read-back then verifies the device returned the written bytes. No separate
  cache-flush API exists in these trees and no other flush is claimed.

The environment helper `slot_mark` runs from `boot_setup` after `slot_detect`.
It calls the command only when `slot_source=cmdline` (ABL's own FDT cmdline
names the slot it loaded), `abl_pick` is set and equals `uboot_slot`, and
`a_dev`/`b_dev` are non-empty and equal. It works when only one slot holds
U-Boot (A or B) if the ABL cmdline matches that detected slot, and when both
slots hold U-Boot the ABL cmdline selects the running slot. An image-only
guess, mismatched cmdline, misc fallback, default, RAM/`fastboot boot`, a
U-Boot chainload, missing device or split device skips the call. A U-Boot
started from the other slot by `slot_boot` receives
`androidboot.u-boot-chainloaded=1` in `/chosen/bootargs`; `slot_abl` records it
in `abl_chain` and `slot_decide` sets `slot_source=chainload`, so the
chainloaded U-Boot does not call the command or print the failure notice: ABL
counts retries only for the active slot it loaded, and that slot's own U-Boot
performs the mark. The chainloaded non-active slot's `successful` bit stays
unset, and because the skip is compiled into each slot's built-in environment,
both slots must run the rebuilt image. The command's active-slot match stays
unchanged.
A failed call sets `slot_mark_status=failed`; `slot_mark_notice` prints
`GPT slot mark failed; ABL retry countdown continues` after the first screen is
drawn (splash, loading image, menu or fastboot image), because those screens
clear the panel; boot continues. When U-Boot runs from slot B, the embedded
Android images boot with `androidboot.slot_suffix=_b`, so Android's
`update_verifier` can skip first-boot verification because `boot_b` already
has the success bit; this same-slot consequence is accepted as part of the
running-slot mark.

## Applying by hand

From a U-Boot checkout on the main branch:

    patch -p1 < patches/master/fp5-dts-rtc-allow-set-time-and-usb-host-role.patch
    patch -p1 < patches/master/fp5-usb-composite-fastboot-ums.patch
    patch -p1 < patches/master/fp5-slot-mark-successful-gpt.patch

From a U-Boot release checkout:

    patch -p1 < patches/release/fp5-dts-rtc-allow-set-time-and-usb-host-role.patch
    patch -p1 < patches/release/fp5-usb-composite-fastboot-ums.patch
    patch -p1 < patches/release/fp5-slot-mark-successful-gpt.patch
