# fp5-uboot
U-Boot for the Fairphone 5

Example U-Boot that can boot Android without changing active slot.

The only part thoroughly tested was booting Android. In order for U-boot to boot android, the slot U-boot is on must have that slots vbmeta_x flashed to the same vbmeta image as the android slot.

Because this is a read-only implementation, nothing is ever written to let the ABL know it was a successful boot so the active slot will change after roughly 10 reboots. This is annoying but could probably be easily fixed. Finer polish like this is out of scope for now, I just needed to be able to boot android from u-boot.

Flashing the boot partition can be dangerous. If you can't read the source, configuration, or environment file and/or can't verify this won't brick your device then don't do this.

Configuration was created by AI, [wiki](https://wiki.postmarketos.org/wiki/Fairphone_5_(fairphone-fp5)) u-boot section written by me
