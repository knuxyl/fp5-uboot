# fp5-uboot
U-Boot for the Fairphone 5

Example U-Boot that can boot Android without changing active slot.

The only part thoroughly tested was booting Android. In order for U-boot to boot android, the slot U-boot is on must have that slots vbmeta_x flashed to the same vbmeta image as the android slot.

Flashing the boot partition can be dangerous. If you can't read the source, configuration, or environment file and/or can't verify this won't brick your device then don't do this.

Configuration was created by AI, [wiki page](https://wiki.postmarketos.org/wiki/Fairphone_5_(fairphone-fp5)) written by me
