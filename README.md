# G713PV-MacOS

macOS 26 (Tahoe) on an ASUS ROG Strix G713PV, installed from one USB stick.

> **Status: not finished.** The boot files run a G713PV (Ryzen 9 7940HX, RTX 4060, BIOS 334) from its internal SSD
> with graphics, Wi-Fi and charger detection working. The laptop still has intermittent freezes that are being
> investigated, and the unattended install has not yet completed a run from an empty SSD. Do not rely on it.

## What it does

`make-stick.sh`, run on a Mac, asks for the account to create on the laptop, downloads macOS from Apple and the
boot files and NVIDIA driver from their authors, and writes the stick. On the laptop, one command in the installer's
Terminal erases the internal SSD and installs everything: macOS, the boot files, the account and the NVIDIA driver.

    bash make-stick.sh                      # on the Mac
    sh /Volumes/G713PV/install.sh           # on the laptop: started from the stick, Utilities > Terminal

`sh /Volumes/G713PV/install.sh --check` shows which disk it would erase and changes nothing.

## What is in here

| File | Runs on | Does |
|---|---|---|
| `make-stick.sh` | Mac | Asks, downloads, checks, writes the stick |
| `build-efi.sh` | Mac | Builds the OpenCore boot files: the author's EFI at a fixed commit plus the changes below |
| `lib/user-record.pl` | Mac | Turns the account name and password into macOS's own account record; the password is kept only as a salted hash |
| `stick/install.sh` | Laptop, in the installer | Erases the SSD, copies the installer in resumable pieces, starts Apple's installer |
| `stick/first-start.sh` | Laptop, first start | Creates the account, installs the NVIDIA driver, restarts |
| `acpi/` | | Sources and builds of the two firmware tables rewritten for BIOS 334 |
| `kext/FCHWatchdog/` | Laptop, in the kernel | Source and build of the hardware watchdog driver (see below) |

## Changes to the author's EFI

Each is a commented step in `build-efi.sh`, with what was observed on the laptop.

| Change | Why |
|---|---|
| Core count 12 to 16 | 7940HX and 7945HX have 16 cores; the author's 7845HX has 12 |
| `SSDT-ADP0` rewritten | The author's version takes a lock (`MUEX`) that BIOS 334 does not have, so macOS reported battery power with the charger in |
| `SSDT-EC` rewritten, off for now | The author's version targets `LPC0`; this firmware calls it `SBRG`. Not yet tried |
| `AMDRyzenCPUPowerManagement`, `SMCAMDProcessor` off | The first stops all processor threads several times a second; macOS panicked in that call (`mp_rv_action`) |
| Verbose and debug-logging boot arguments removed | Not needed on a daily machine. Removing them did not stop the start-up crashes |
| `debug=0x100` removed | It makes macOS stop at a crash screen for ever |
| `-vi2c-force-polling` removed | The touchpad works on its interrupt line |
| `FCHWatchdog` added | See below |
| Menu timeout 5 s, OpenCore's own "EFI" entry hidden | So the laptop starts without choosing |
| Basic display driver allowed until the NVIDIA driver is in | The installer has no NVIDIA driver |

## Hardware watchdog

A crash or freeze used to leave the laptop stuck until the power button was held. `FCHWatchdog` arms the timer built
into the AMD chipset: the kernel resets it every 15 seconds, and when the kernel stops doing so for 120 seconds the
chipset resets the machine. It follows Linux's `sp5100_tco` driver for the same hardware.

    sudo sysctl debug.fchwdt_stop=1         # test: the laptop must restart by itself within two minutes
    ioreg -c FCHWatchdog -r -w0             # ResetByWatchdog = Yes: the watchdog ended the previous start

After such a reset macOS would hold the login for 60 seconds behind a "You shut down your computer because of a
problem" prompt; `first-start.sh` turns that prompt off (`SkipRestartTALWarning`), so the desktop comes back unattended.

It does not cover a hang before the driver has started (the firmware, the boot menu, the first seconds of macOS), nor
a macOS whose kernel still runs while its apps are stuck. It is stopped during sleep and at power-off. Sleep and
power-off have not been tested with it yet.

## Not included

Nothing from Apple, NullMoth, the EFI's author or the kext authors is stored here: the scripts download each from its
source and check it against a pinned checksum. The EFI base is
[Tao0803nji/Asus-ROG-Strix-G713PV-Hackintosh](https://github.com/Tao0803nji/Asus-ROG-Strix-G713PV-Hackintosh)
(no licence, so not redistributed); the NVIDIA driver is [NullMoth's](https://github.com/nullmoth/nvidia-macos-driver).

## Before you use it

- **`install.sh` erases the laptop's internal SSD.** With two internal SSDs, `make-stick.sh` asks which one.
- **Apple's licence** allows macOS only on Apple-branded computers. `make-stick.sh` shows it and asks you to accept it.
- **Serial numbers** are the author's placeholders. Set your own before signing in to an Apple Account.
- **Leave `DisableVariableWrite` on.** With macOS allowed to write the firmware's settings memory this laptop crashed
  at start-up about 5 times in 25 (suspected, not proven, to be the writes), and the NVIDIA driver's boot guard could
  switch the driver off. The cost: a crash leaves no saved report, and macOS settings that live in that memory (the
  startup-disk choice, for one) do not persist.
- The NVIDIA driver needs some of macOS's protections lowered. Do not make this your only computer for sensitive work.
