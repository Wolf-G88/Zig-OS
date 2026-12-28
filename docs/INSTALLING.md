# Installing Zig OS

## Before you start

- **Installing erases the whole drive.** Everything on the drive you pick
  (Windows, other systems, files) is deleted. Copy anything you want to keep
  to a USB stick or another drive first. The installer lists the partitions it
  will delete, and nothing is written until you type `ERASE`.
- **Dual boot is not available at this time.** Zig OS takes the whole drive.
  Other drives in the same computer, and their boot entries, are left alone.
- **Secure Boot:** Zig OS starts with Secure Boot on for most laptops. If your
  computer refuses to start it (a "security violation" or "invalid signature"
  message, or it goes straight back to the old system), turn Secure Boot off in
  the firmware setup (usually F2, F10, F12 or Del at power-on), then try again.
- If the installer does not see the drive, set the SATA mode in the firmware
  setup to **AHCI** (some laptops ship with "RAID" or "Intel RST").

## Start from the USB stick or CD

1. Write the ISO to a USB stick (Ventoy, balenaEtcher, Rufus in "DD image"
   mode) or burn it to a CD-R.
2. Start the computer from it (the boot menu key is often F12, F9, F10 or Esc).
3. The live desktop starts. Try Wi-Fi, sound and the touchpad.
4. Open the menu and pick **Install Zig OS**.

## The installer questions

1. Which disk (the number from the list).
2. Computer name, your name, login name.
3. Password: leave it empty to start straight to the desktop.
4. Time zone: pick a number from the list or type a name such as `Europe/Madrid`.
5. **Will this disk go into an older computer without UEFI (about 2012 or
   older)?** Answer `y` if the drive will end up in an old BIOS-only PC
   (for example an HP EliteBook 8440p). It does no harm on most newer PCs.
6. Swap file size (0 is fine with 4 GB of RAM or more).
7. Type `ERASE` to start.

## Moving the drive to another computer

An installed drive starts on other computers too (BIOS or UEFI). On a UEFI
computer, Zig OS adds its own "Zig OS" boot entry the first time it starts
there. Drivers are picked for the new hardware at every start.

**After a BIOS reset** (or an empty BIOS battery) the "Zig OS" entry can be gone. The
drive still starts by itself through its backup boot file, and Zig OS puts the entry back.
Some Acer laptops used to list that backup under another system's name ("Linpus Lite");
since V1.4 it has a name Acer's firmware does not label. An update cleans up the old entry.

**Acer laptops with built-in (eMMC) storage** list the backup as a second, unreadable line.
When the BIOS battery works, Zig OS removes the backup there after its first normal start,
so only "Zig OS" is listed. If the BIOS is ever reset and the laptop then finds nothing to
start, start it from the Zig OS stick and run **Repair or update Zig OS**; your files stay.

## When something goes wrong

- **Safe mode:** uses basic graphics and skips add-ons. On a UEFI computer,
  press **Esc** a few times right after power-on and pick
  *Zig OS - safe mode* from the menu. On an older BIOS computer, hold
  **Shift** while it starts; at the `boot:` prompt type `safe` and press Enter.
- **Repair:** Settings > Update > **Repair Zig OS** downloads the current
  version again and reinstalls the system. Your files, accounts, saved
  passwords, Wi-Fi and settings are kept.
- **Repair without internet:** start from the Zig OS USB stick and pick
  **Repair or update Zig OS** in the menu. Files and settings are kept.
- If the computer cannot find the Zig OS drive at start-up, a help screen
  explains the usual fixes (AHCI mode, cable or adapter, power cycle).
