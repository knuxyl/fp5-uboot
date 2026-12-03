# fp5-uboot
U-Boot for the Fairphone 5

Example U-Boot that can boot Android without changing active slot.

> *** U-Boot Boot Menu ***\
> \
> &emsp;1. Boot Primary (Embedding)\
> &emsp;2. Boot Secondary (not set)\
> &emsp;3. Boot Embedded\
> &emsp;4. Android on Slot B\
> &emsp;5. EFI on SD Card\
> &emsp;6. Universal Mass Storage\
> &emsp;7. Communications\
> &emsp;8. Settings\
> &emsp;9. Reboot\
> &emsp;a. Power Off\
> &emsp;0. Exit\
> \
> Press UP/DOWN to move, ENTER to select, ESQ to quit
(Menu options are dynamic, it reads what OS is at that location)

Either boot Android's bootloader on Slot X or embed your android's boot, dtbo, and vendor_boot images directly into U-Boot. It is not required to embed android into U-Boot, it can work without it as long as it still has something somewhere else to boot.

ABL will automatically change the slot after some number of boots because U-Boot does not write anywhere so ABL doesn't see a successful boot which is why I added the option to embed android into U-Boot so U-Boot can be installed on both slots.

I currently have U-Boot on boot_x on both slots with my androids boot, dtbo, and vendor_boot embedded. I used Universal Mass Storage to dump my boot partition after I installed Magisk to get root. Then built U-Boot with it embedded and everything works as expected.

Some features
Fastboot, USC Serial, Netconsole, TFTPboot, Universal Mass Storage
Auto-boot, fastboot on startup
splash and loading image

Flashing the boot partition can be dangerous. If you can't read the source, configuration, or environment file and/or can't verify this won't brick your device then don't do this.

Configuration was created by AI, [wiki](https://wiki.postmarketos.org/wiki/Fairphone_5_(fairphone-fp5)) u-boot section written by me
