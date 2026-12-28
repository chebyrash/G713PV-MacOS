# G713PV-MacOS

macOS 26 (Tahoe) on an ASUS ROG Strix G713PV, installed from one USB stick.

> **Status: not finished.** The boot files run a G713PV (Ryzen 9 7940HX, RTX 4060, BIOS 334) from its internal SSD
> with graphics, Wi-Fi and charger detection working. The start-up crashes are gone in 120 test restarts; three rare
> faults remain open (about 1 restart in 150 crashes while shutting down) and sleep does not work (see Known faults),
> and the unattended install has not yet completed a run from an empty SSD. Do not rely on it.

## What it does

`make-stick.sh`, run on a Mac, asks for the account to create on the laptop, downloads macOS from Apple and the
boot files and NVIDIA driver from their authors, and writes the stick. On the laptop, one command in the installer's
Terminal erases the internal SSD and installs everything: macOS, the boot files, the account and the NVIDIA driver.

    bash make-stick.sh                      # on the Mac; macOS 26.7.5, the tested version, unless you name another
    sh /Volumes/G713PV/install.sh           # on the laptop: started from the stick, Utilities > Terminal

`sh /Volumes/G713PV/install.sh --check` shows which disk it would erase and changes nothing on the SSD. If macOS is already installed there, it also shows what that installation recorded and copies the records to the stick.

The account record and the NVIDIA driver travel in a package that Apple's installer installs during the first start of
the new macOS (it need not be signed: seen on the laptop). A freshly installed macOS first stops at its language
screen, which is black without a graphics driver, and installs that package only after it. The boot files set the
firmware setting `skip-language-setup`, which makes macOS skip the screen on a fresh installation (seen on the
laptop). That first start shows a black screen with a cursor for a minute or two, then the laptop restarts to the
login window. Pull the stick out when the laptop restarts after the install (the script says so): the next start then
comes from the SSD. If the screen stays black for more than 15 minutes, start from the stick and run the same command
again: it sees that macOS is installed, shows what the first start recorded, and puts the package's files in place
itself if Apple's installer did not.

If the laptop loses the stick while copying (it has, see Known faults), the script asks you to plug it in again and
goes on; at the end it then asks for one restart and the same command once more, because the installer's own system
runs from the stick.

## What is in here

| File | Runs on | Does |
|---|---|---|
| `make-stick.sh` | Mac | Asks, downloads, checks, writes the stick |
| `build-efi.sh` | Mac | Builds the OpenCore boot files: the author's EFI at a fixed commit plus the changes below |
| `lib/user-record.pl` | Mac | Turns the account name and password into macOS's own account record; the password is kept only as a salted hash |
| `stick/install.sh` | Laptop, in the installer | Erases the SSD, copies the installer in resumable pieces, starts Apple's installer |
| `stick/first-start.sh` | Laptop, first start | Creates the account, turns automatic macOS updates off, installs the NVIDIA driver, restarts |
| `acpi/` | | Sources and builds of the two firmware tables rewritten for BIOS 334 |
| `kext/FCHWatchdog/` | Laptop, in the kernel | Source and build of the hardware watchdog driver (see below) |
| `kext/MtkWirelessWifi/` | Laptop, in the kernel | The Wi-Fi driver with one patch, its build script and the built executable |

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
| USB port map corrected (six port types) | The author's marks the webcam and Bluetooth ports as USB-C and two USB-A ports as internal; the firmware's own table says otherwise. The USB-C sockets are on a USB4 controller macOS does not show |
| Kernel wait limits 4 s (`slto_us`, `tlbto_us`) | See Known faults: the start-up crash |
| Shutdown diagnostic off (`launchd_shutdown_report_timeout=600`) | See Known faults: the crash while shutting down |
| Wi-Fi driver replaced by a patched build of the same version | The author's hears no broadcast or multicast here, so nothing on the network can find the laptop. See `kext/MtkWirelessWifi` |
| `FCHWatchdog` added | See below |
| Firmware watchdog left on while OpenCore runs (`DisableWatchDog` false) | The only thing that could restart a start that stops in OpenCore. Over 400 test restarts ran with it. Whether this firmware's watchdog fires has not been tested; if it does, the laptop also restarts when left in OpenCore's menu for five minutes |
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
a macOS whose kernel still runs while its apps are stuck. It is stopped during sleep and at power-off. In the one
S3 sleep tried, sleep had switched the chipset's watchdog block off; the driver now switches it on again at every
wake. That the watchdog then fires after a wake, and power-off, have not been tested.

## Known faults

Counted with `60` restarts per set, the desktop left idle for 25 seconds each time; a start OpenCore logged beyond
the ones ordered is a failed start.

| Fault | Seen | State |
|---|---|---|
| Crash 6 to 9 s into a start | 9 failed starts in 69 | None in 120 restarts with the kernel wait limits at 4 s |
| A start resets straight after OpenCore hands over to macOS, and starts again by itself | 2 in 441 starts (counted from OpenCore's logs: the next start begins 14 s after the handover) | Open. Costs about 25 s. No report is saved that early. Not tied to one kernel slide value |
| Crash while shutting down (it looks like a freeze) | 3 in 132 restarts with an external monitor, about 1 in 360 without | 1 in 150 with the shutdown diagnostic off. The kernel fault underneath is open. The watchdog resets it after two minutes |
| Black screen before macOS: the firmware hands OpenCore no display and OpenCore stops | 1 start in 416 | Open. The watchdog is not armed yet at that point |
| No sleep: Sleep only turns the screen off | Always | Open. See below |
| The laptop loses the USB stick during long reads in the installer | Every few GB on 26 Dec, in more than one port; the same stick read back whole on a Mac | Open, cause not found. `install.sh` reads in pieces, waits for the stick and carries on; after a drop it needs one restart and the same command again |

Sleep: BIOS 334 offers no S3 (a Modern Standby laptop; the DSDT carries the S3 state renamed `XS3X`), and macOS
refuses to sleep without it, so the laptop stays fully awake with a dark screen. What closing the lid does is
not tested; the author's settings hide the lid from macOS (`_LID` renamed to `XLID`). With the object renamed back by an
OpenCore ACPI patch (`0858533358120704` to `085F53335F120704` in the DSDT) macOS does enter S3 and wakes to a key in
the same session, with Wi-Fi, Bluetooth, webcam and keyboard back, but the internal panel stays black: the NVIDIA
driver resumes the card and then every mode set on the panel is refused (`display wake: head 0 ... FAILED`). Tried
once, 26 Dec 2026, driver 3.4.1; the patch is not in `build-efi.sh`. Going to sleep also took about 100 seconds.
Display sleep works: the panel went dark for four minutes and came back to a key press (once).

The crash while shutting down: about 400 processes exit within a tenth of a second of the shutdown command, and now
and then one of them leaves behind a record that says it still maps a memory page. Whatever next walks that page's
records crashes the kernel (`_phys_attribute_test`, page fault at address 0). The usual walker is macOS's own
shutdown diagnostic: two services do not quit when asked, launchd waits about 5 s, and after 2 s it starts `spindump`,
which runs `heap` on them. `launchd_shutdown_report_timeout=600` keeps that diagnostic from starting. With it 149 of
150 restarts were clean; the one crash was another kernel check meeting the same kind of record as a process exited
(`pmap_recycle_page: page ... is referenced`). In the one case traced, the record was `assistantd`'s, for the page
holding `libsystem_malloc`'s and `libdispatch`'s data, and the kernel had been asked to remove that process's mappings
over that address before it destroyed the address space. Why the record survived is not found. It has only been seen
while shutting down, as the background services stop (a restart from the menu quits the apps before that point;
that order was not tested); a read-only check of both volumes after these crashes and dozens of
forced resets found nothing wrong. With firmware writes blocked the crash saves no report and the laptop hangs until
the watchdog restarts it; expect the same when it was being switched off (not tested), so it would come back on.

The start-up crash: macOS gives a processor 0.5 s to answer another one and crashes when it does not. In the five
saved reports the processor that did not answer was thread 0 or 16 (one core), in another driver's hardware access
each time (an NVMe command submit three times, an ACPI port read, a VoodooI2C transfer), never in NVIDIA code. The
rate follows the NVIDIA driver all the same: 5 failed starts in 65 with only that driver added, none in 60 with it
parked and the other added drivers off. In every start the kernel log is silent for 0.7 s from about 5.3 s and for
1.3 s from about 7.6 s, while that driver sets the card up, and three of the five reports are half a second into
the first stretch. What holds hardware access up there is not established; the 4 s limits let the kernel wait it out.

## Not included

Nothing from Apple, NullMoth or the EFI's author is stored here: the scripts download each from its source and check
it against a pinned checksum. One driver is: `kext/MtkWirelessWifi/MtkWirelessWifi` is a build of
[Dino-VN/MtkWireless](https://github.com/Dino-VN/MtkWireless) 1.1.3 (GPL-2.0) with `group-rx.patch` applied;
`build.sh` beside it rebuilds it from that source. The EFI base is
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
- **macOS does not update itself.** The installation turns off automatic download and installation of macOS updates
  and security responses, because an update replaces the kernel the patches and the NVIDIA driver were made for.
  Before installing one by hand, check that NullMoth's driver supports that version, and keep a backup.
- The NVIDIA driver needs some of macOS's protections lowered. Do not make this your only computer for sensitive work.
