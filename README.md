# fp5-uboot

(please note that this is not a serious project with strict guidelines or community members. its just me talking to a computer)

U-Boot for the Fairphone 5 (Qualcomm QCM6490).

`fp5-uboot` is an example U-Boot configuration and environment for the
Fairphone 5. It is installed as an Android boot image in `boot_a` or
`boot_b`, is loaded by the stock ABL bootloader, and can boot Android
without changing the active slot.

<p align="center">
  <img src="media/splash.svg" alt="fp5-uboot splash (not ai created)" width="160">
  <img src="media/loading.svg" alt="fp5-uboot loading (not ai created)" width="160">
  <img src="media/fastboot.svg" alt="fp5-uboot fastboot (not ai created)" width="160">
</p>

> [!WARNING]
> Flashing a `boot` partition can make the device unbootable.
> Do not use this project unless you can read and verify the source,
> configuration, patches, and environment for yourself. There is no
> guarantee that it will not brick your device.
>
> Recovery from some ABL failures requires the 【entity-Fairphone¦canonical_name=Fairphone】 5 EDL
> Firehose programmer file, which is not publicly available and is
> only available to 【entity-Fairphone¦canonical_name=Fairphone】. A device in that state may require
> service from 【entity-Fairphone¦canonical_name=Fairphone】.

## Overview

The main design goal is simple:

**U-Boot must not write anywhere except the `boot_x` partition it was
installed on.**

In particular, it does not change the active slot. This was a deliberate
safety decision. There have been reports of a broken boot-control
application, possibly `qbootctl`, bricking devices by writing slot
metadata to other partitions. In those cases ABL could no longer boot,
and recovery required the unavailable EDL Firehose programmer.

`fp5-uboot` therefore treats the rest of the storage as read-only unless
the user explicitly selects a feature that exposes or modifies it, such
as Fastboot or USB Mass Storage.

## Boot menu

The boot menu is dynamic. Entries are generated from what is detected or
configured at each boot location, so the exact labels can differ between
installations and slots.

Example:

```text
*** U-Boot Boot Menu ***

 1. Boot Primary (Embedding)
 2. Boot Secondary (not set)
 3. Boot Embedded
 4. Android on Slot B
 5. EFI on SD Card
 6. Universal Mass Storage
 7. Communications
 8. Settings
 9. Reboot
 a. Power Off
 0. Exit

Press UP/DOWN to move, ENTER to select, ESC to quit
```

| Entry | Description |
| --- | --- |
| **Boot Primary** | Boot the configured primary target. The label in parentheses describes that target, for example `Embedding`. |
| **Boot Secondary** | Boot the configured secondary target, or `not set` if none is configured. |
| **Boot Embedded** | Boot the Android `boot`, `dtbo`, and `vendor_boot` images embedded in this U-Boot image. |
| **Android on Slot B** | Boot the Android installation on the other slot without changing the active slot. The slot letter depends on where U-Boot is running from. |
| **EFI on SD Card** | Boot an EFI payload, such as GRUB, from a microSD card. |
| **Universal Mass Storage** | Expose storage to a USB host as mass storage. See the warning below. |
| **Communications** | Console and network related options. |
| **Settings** | U-Boot and boot configuration options. |
| **Reboot** | Restart the device. |
| **Power Off** | Shut the device down. |
| **Exit** | Leave the menu. |

U-Boot on slot A cannot boot U-Boot on slot B, and U-Boot on slot B
cannot boot U-Boot on slot A. This prevents the two installations from
chainloading each other.

## Booting Android

There are two supported ways to boot Android. Embedding Android is
optional.

### 1. Boot Android from the other slot

Install U-Boot on one slot and leave Android's boot images on the other
slot. U-Boot loads Android from that other slot directly, without
writing new slot metadata and without changing which slot ABL considers
active.

This is the simplest setup, but see the ABL retry behaviour below.

### 2. Embed Android in U-Boot

Embed Android's `boot`, `dtbo`, and `vendor_boot` images directly in
the U-Boot image. The embedded images must come from the same Android
build and slot. Do not mix images from different 【entity-Android¦canonical_name=Android】 versions,
slots, or devices.

Embedding makes it possible to install U-Boot on both `boot_a` and
`boot_b`, because neither installation depends on finding an unmodified
【entity-Android¦canonical_name=Android】 `boot` partition on the other slot.

The final image must still fit in the 【entity-Fairphone¦canonical_name=Fairphone】 5 `boot` partition,
which is 96 MiB.

Embedding is not required. U-Boot can run without embedded Android
images as long as it has something else to boot, such as Android on the
other slot or an EFI payload on a microSD card.

## ABL slot switching

This has been fixed. U-boot now ONLY writes that a slot boot was successful.
~~ABL expects a successful boot to be recorded. Because `fp5-uboot`~~
~~intentionally writes nothing outside its own partition, ABL does not~~
~~see that successful-boot record.~~

~~As a result, after a number of boots ABL may automatically switch to~~
~~the other slot. This is expected behaviour for this design, not a sign~~
~~that U-Boot has modified the slot metadata.~~

~~Installing U-Boot with embedded 【entity-Android¦canonical_name=Android】 images on both slots avoids~~
~~depending on which slot ABL selects, because either slot starts U-Boot~~
~~and either copy can boot the embedded Android images.~~

## Example installation

The author's current setup is:

- U-Boot installed on both `boot_a` and `boot_b`
- 【entity-Android¦canonical_name=Android】 `boot`, `dtbo`, and `vendor_boot` embedded in U-Boot
- 【entity-Android¦canonical_name=Android】 rooted with Magisk

The workflow used was:

1. Install Magisk in 【entity-Android¦canonical_name=Android】 and confirm that root works.
2. Boot U-Boot and use Universal Mass Storage to dump the resulting
   【entity-Android¦canonical_name=Android】 `boot` partition from a host computer.
3. Build U-Boot with that `boot` image and the matching `dtbo` and
   `vendor_boot` images embedded.
4. Flash the resulting image to both boot slots.
5. Confirm that Android, including Magisk root, still boots normally.

Embedded images become stale when Android or Magisk is updated. After
an Android update, a Magisk update, or any change to `boot`, `dtbo`, or
`vendor_boot`, dump the new matching images and rebuild U-Boot. An
Android OTA may also overwrite a `boot` partition and remove U-Boot
from that slot.

Keep backups of the original `boot`, `dtbo`, and `vendor_boot` images
for both slots before flashing anything.

## Features

- **Dynamic boot menu**: entries reflect the operating systems and
  targets detected at each location
- **Android boot without slot switching**: boot Android from the other
  slot, or from images embedded in U-Boot
- **EFI boot from microSD**: boot an EFI payload such as GRUB from a
  removable card
- **Fastboot**: U-Boot's Fastboot gadget, distinct from ABL Fastboot
- **USB serial console**: U-Boot console over USB
- **Netconsole**: U-Boot console over the network
- **TFTPboot**: load images over TFTP for development and testing
  without flashing them first
- **Universal Mass Storage**: expose device storage to a USB host,
  useful for dumping partitions such as a 【entity-Magisk¦canonical_name=Magisk】-patched `boot` image
- **Auto-boot**: boot a default entry automatically
- **Fastboot on startup**: optionally enter Fastboot when U-Boot starts
- **Splash and loading images**: display images while U-Boot starts and
  while a target is loading

> [!CAUTION]
> Universal Mass Storage and Fastboot can write to storage. A host
> computer with write access can corrupt or erase partitions, including
> partitions needed by ABL. Only use these features with a host and
> commands you trust, and unmount or disconnect cleanly.

## Repository layout

| Path | Contents |
| --- | --- |
| `media/` | Screenshots and other images used in this README |
| `patches/` | Patches applied to upstream U-Boot |
| `src/` | Configuration, environment, and build inputs |
| `test/` | Test material |
| `README.md` | This document |

## Building

TODO: document the exact supported build procedure here, including:

- the upstream U-Boot version or commit this configuration targets
- required host packages and cross-compiler
- how the files in `src/` and `patches/` are applied
- how to build without embedded 【entity-Android¦canonical_name=Android】 images
- how to build with embedded `boot`, `dtbo`, and `vendor_boot` images
- the name and location of the resulting flashable image
- how to verify that the image fits in the 96 MiB `boot` partition

Upstream U-Boot contains a Fairphone 5 device tree at
`dts/upstream/src/arm64/qcom/qcm6490-fairphone-fp5.dts`. Background
notes on building U-Boot for this device are in the
[postmarketOS wiki](https://wiki.postmarketos.org/wiki/Fairphone_5_(fairphone-fp5)#U-Boot).

## Flashing

TODO: document the exact tested flashing procedure here, including:

- how to check the current slot with `fastboot getvar current-slot`
- whether `dtbo` must be erased, and on which slot
- the exact `fastboot flash` commands for slot A and slot B
- how to return to stock 【entity-Android¦canonical_name=Android】 boot images
- what to check on first boot

The bootloader must already be unlocked. Do not relock the bootloader
with a modified boot image installed.

## Safety checks before flashing

Before flashing an image built from this project, verify that:

- the image was built for the 【entity-Fairphone¦canonical_name=Fairphone】 5 and the intended slot layout
- embedded 【entity-Android¦canonical_name=Android】 images, if any, are a matching set from your device
- the configuration and environment contain no unexpected writes to
  `misc`, slot metadata, or any partition other than `boot_x`
- environment saving, boot counting, and slot selection do not write
  outside `boot_x`
- you have backups of both slots' original boot images
- you can still enter ABL Fastboot if U-Boot does not start

## Known limitations

~~- U-Boot on one slot cannot boot U-Boot on the other slot.~~ Fixed
~~- ABL may switch slots after repeated boots because U-Boot does not
  record a successful boot.~~ Fixed
- Embedded 【entity-Android¦canonical_name=Android】 images must be rebuilt after 【entity-Android¦canonical_name=Android】 or 【entity-Magisk¦canonical_name=Magisk】
  updates.
- Some ABL failures cannot be recovered without 【entity-Fairphone¦canonical_name=Fairphone】's EDL
  Firehose programmer file, which is not publicly available. This is why I limited U-boot's
  writes outside of the boot partition, it will only write that the boot was successful.

## Reporting problems

Include:

- the release, tag, or commit used
- which slot U-Boot was installed on, and whether it was on both slots
- whether Android images were embedded
- the Android version and whether Magisk was installed
- the exact menu entry selected
- console output from USB serial or Netconsole, if available

Do not upload embedded boot images from your own device unless you
understand what personal or device-specific data they may contain.

## Credits and provenance

The initial U-Boot configuration was created with AI assistance and
should be reviewed as such. The U-Boot section of the postmarketOS
【entity-Fairphone¦canonical_name=Fairphone】 5 wiki was written by the author of this project.

TODO: add a `LICENSE` file and state the licence for the configuration,
environment, patches, and media in this repository.
