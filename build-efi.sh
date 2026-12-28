#!/bin/bash
# Builds the OpenCore boot files for an ASUS ROG Strix G713PV into a folder.
#
#   bash build-efi.sh <output folder> [cores]           DEBUG_LOG=1 in front keeps OpenCore's log file per start
#
# cores: 16 for a Ryzen 9 7940HX or 7945HX (default), 12 for a 7845HX.
#
# The base is https://github.com/Tao0803nji/Asus-ROG-Strix-G713PV-Hackintosh at a fixed commit, downloaded and checked
# file by file (that repository carries no licence, so its files are not copied here). The changes below are applied on
# top; each says what was observed on the laptop that made it necessary. Uses only tools every Mac has.
set -eu
export LC_ALL=C

EFI_COMMIT=fce8b1457d07c2790421bfb029fc065c7f538548
EFI_URL=https://codeload.github.com/Tao0803nji/Asus-ROG-Strix-G713PV-Hackintosh/tar.gz/$EFI_COMMIT
EFI_LIST_SHA=606cd1b161d26a75ed3b9061a0545545c43f4b445f517b298fc80b3c42118e36

HERE=$(cd "$(dirname "$0")" && pwd)
OUT=${1:?usage: build-efi.sh <output folder> [cores]}
CORES=${2:-16}
case "$CORES" in 12) CPUNAME="AMD Ryzen 9 7845HX";; 16) CPUNAME="AMD Ryzen 9 7940HX";; *) echo "cores must be 12 or 16"; exit 2;; esac
PB=/usr/libexec/PlistBuddy
BOOTARGS=7C436110-AB2A-4BBB-A880-FE41995C9F82
REVARGS=4D1FDA02-38C7-4A6A-9CC6-4BCCA8B30102

die() { echo "STOPPED: $*" >&2; exit 1; }
# index of the array entry whose <key> equals <value>:  idx Kernel:Add BundlePath Lilu.kext
idx() {
  local i=0 v
  while v=$("$PB" -c "Print :$1:$i:$2" "$C" 2>/dev/null); do
    [ "$v" = "$3" ] && { echo "$i"; return 0; }; i=$((i + 1))
  done
  die "no entry with $2 = $3 in $1"
}
kext()  { "$PB" -c "Set :Kernel:Add:$(idx Kernel:Add BundlePath "$1"):Enabled $2" "$C"; }
table() { "$PB" -c "Set :ACPI:Add:$(idx ACPI:Add Path "$1"):Enabled $2" "$C"; }

# ---- the author's files, checked ------------------------------------------------------------------------------------
rm -rf "$OUT"; mkdir -p "$OUT"
curl -fsSL --retry 4 --connect-timeout 20 "$EFI_URL" | tar -xz -C "$OUT" --strip-components 1 || die "could not download the boot files"
[ "$(cd "$OUT" && find EFI -type f | sort | tr '\n' '\0' | xargs -0 shasum -a 256 | shasum -a 256 | cut -d' ' -f1)" = "$EFI_LIST_SHA" ] \
  || die "the downloaded boot files are not the reviewed version"
find "$OUT" -mindepth 1 -maxdepth 1 ! -name EFI -exec rm -rf {} +
C="$OUT/EFI/OC/config.plist"

# ---- processor ------------------------------------------------------------------------------------------------------
# The author's laptop has 12 cores. The four cpuid_cores_per_package patches carry the count as the byte after the opcode.
n=0; i=0
while cm=$("$PB" -c "Print :Kernel:Patch:$i:Comment" "$C" 2>/dev/null); do
  case "$cm" in *cpuid_cores_per_package*)
    hex=$(plutil -extract "Kernel.Patch.$i.Replace" raw -o - "$C" | base64 -d | xxd -p)
    [ "${hex:2:2}" = 0c ] || die "core-count patch $i does not look as expected ($hex)"
    new=$(printf '%s%02x%s' "${hex:0:2}" "$CORES" "${hex:4}" | xxd -r -p | base64)
    plutil -replace "Kernel.Patch.$i.Replace" -data "$new" "$C"; n=$((n + 1));;
  esac
  i=$((i + 1))
done
[ $n = 4 ] || die "expected 4 core-count patches, found $n"
"$PB" -c "Set :NVRAM:Add:$REVARGS:revcpuname $CPUNAME" "$C"

# ---- drivers --------------------------------------------------------------------------------------------------------
# AMDRyzenCPUPowerManagement stops every processor thread 1 to 20 times a second (mp_rendezvous_no_intrs on a timer).
# On a 7940HX macOS panicked in exactly that call ("mp_rv_action() entry"), about a minute after starting.
# SMCAMDProcessor needs it. Cost: no CPU temperature readout, and idle power saving is macOS's basic one.
kext AMDRyzenCPUPowerManagement.kext false
kext SMCAMDProcessor.kext false
# Built for NVIDIA driver 3.1; this setup installs a newer one.
kext SMCNvidiaGPU.kext false
# USB port map: the author's marks the webcam's and Bluetooth's controller (XHC0) as USB-C sockets and two of the
# four USB-A ports (XHC1) as internal. BIOS 334's own table (_UPC in the DSDT) says XHC0 is not connectable and all
# of XHC1 is USB-A. The laptop's USB-C sockets are on a USB4 controller that macOS does not show; they are not mapped.
U="$OUT/EFI/OC/Kexts/UTBMap.kext/Contents/Info.plist"
for p in HS01 HS02 SS01 SS02; do
  "$PB" -c "Set :IOKitPersonalities:XHC0:IOProviderMergeProperties:ports:$p:UsbConnector 255" \
        -c "Set :IOKitPersonalities:XHC1:IOProviderMergeProperties:ports:$p:UsbConnector 3" "$U"
done

# ---- display --------------------------------------------------------------------------------------------------------
# The installer has no NVIDIA driver, so it needs macOS's basic display driver. It is blocked again once the NVIDIA
# driver is installed (first-start.sh does that), because the two then compete for the screen.
"$PB" -c "Set :Kernel:Block:$(idx Kernel:Block Identifier com.apple.iokit.IONDRVSupport):Enabled false" "$C"

# ---- start-up -------------------------------------------------------------------------------------------------------
# The author starts in verbose mode with four debug-logging switches; a daily machine does not need them. Removing
# them did not stop the intermittent start-up crashes (see README), so they are not their cause.
# debug=0x100 makes macOS stop at a crash screen for ever; without it macOS tries to restart after a crash.
# -vi2c-force-polling makes the touchpad driver read the pad on a timer; the pad works on its interrupt line without it.
a=" $("$PB" -c "Print :NVRAM:Add:$BOOTARGS:boot-args" "$C") "
for x in -v pci_log=0x201 pci_log_mode=0x6 -FIDebug -cirrusdbg debug=0x100 -vi2c-force-polling; do
  case "$a" in *" $x "*) a=${a/ $x / };; *) die "boot argument $x is not in the author's settings";; esac
done
a=${a# }; a=${a% }
# The start-up crashes: macOS gives a processor 0.5 s to answer another one (a lock, a TLB flush) and crashes when it
# does not. Measured: with both limits at 4 s, 120 restarts without a start-up crash; without them 9 failed starts
# in 69 under the same test, 5 in 65 with only the NVIDIA driver added, none in 60 with that driver parked and the
# other added drivers off.
# What the five saved reports show: the processor that did not answer was thread 0 or 16 (one core) each time, and
# it was never in NVIDIA code but in another driver's hardware access: an NVMe command submit (three times), an ACPI
# port read, a VoodooI2C transfer. Their times are 5.85, 5.93, 5.98, 6.27 and 8.52 s after start.
# What the kernel log shows in every start (67 checked): no line at all for 0.7 s from about 5.3 s and for 1.3 s
# from about 7.6 s, both while the NVIDIA driver sets the card up. Three of the five reports are half a second into
# the first stretch; the other two only near one. So the likely reading is that hardware access from that core is
# held up while the card is set up; what holds it up is not established.
a="$a slto_us=4000000 tlbto_us=4000000"
# The crash while shutting down (what looked like a freeze: with firmware writes blocked a crash saves nothing and
# hangs until the watchdog). Two services do not quit when asked, launchd waits about 5 s for them, and after 2 s it
# starts a diagnostic (spindump, which runs `heap` on them). `heap` asks the kernel about each memory page, and the
# kernel walks into a mapping record left behind by a process that exited a moment before: 3 crashes in 132 restarts.
# With this setting the diagnostic never starts. Measured: 149 of 150 restarts clean. The one crash was the same
# kind of leftover record met by another kernel check as a process exited, so this removes the common trigger, not
# the kernel fault underneath, which is not found (README, Known faults).
a="$a launchd_shutdown_report_timeout=600"
"$PB" -c "Set :NVRAM:Add:$BOOTARGS:boot-args $a" "$C"
# A freshly installed macOS starts at Apple's "hello" language screen and waits there. Without a graphics driver that
# screen is black, and the first-start package is queued behind it: loginwindow installs it only once the screen is
# done (the laptop's install.log: "hello started", then nothing for hours, at three starts). loginwindow leaves the
# screen out when this value reads as true (its should_run_language_chooser, in the laptop's log: "RLCT found",
# skipLanguageChooserNVRAMValue). The language set in prev-lang:kbd does not count on a fresh installation. The name
# is also listed under Delete, so that OpenCore sets the value at every start.
plutil -replace "NVRAM.Add.$BOOTARGS.skip-language-setup" -string true "$C"
plutil -insert "NVRAM.Delete.$BOOTARGS" -string skip-language-setup -append "$C"
# The author logs every start to the screen, a serial port and a file on the startup partition. Each file takes
# 256 KB: after 544 starts they filled 136 MB of that 196 MB partition on the laptop. Off for a daily machine.
# DEBUG_LOG=1 (also through make-stick.sh) keeps the file log, one opencore-*.txt per start in the partition's top
# folder: for a first install or a fault hunt, where a start that fails should leave a record.
"$PB" -c "Set :Misc:Debug:Target $([ -n "${DEBUG_LOG:-}" ] && echo 65 || echo 0)" "$C"
# 10 minutes in the author's settings. With the entry below hidden, the first entry is the right one.
"$PB" -c "Set :Misc:Boot:Timeout 5" "$C"
# OpenCore lists its own start-up file as an entry called "EFI". Choosing it only fails ("Already started").
printf Disabled > "$OUT/EFI/BOOT/.contentVisibility"

# ---- recovery from a crash or freeze --------------------------------------------------------------------------------
# The author blocks macOS's writes to the firmware's settings memory (Booter > Quirks > DisableVariableWrite), and that
# stays. With writes allowed for a few hours (to have crash reports saved there) this laptop crashed at start-up about
# 5 times in 25, four of them at 5.9-6.3 s, when the NVIDIA driver starts and writes its start counter there. Slow
# firmware writes are the leading suspect, not a proven cause: no report shows a write, and start-up crashes also
# happened with the block on. Allowed writes also let that driver's boot guard switch the driver off after two starts
# it did not count as good. The cost of the block: a crash leaves no saved report.
[ "$("$PB" -c "Print :Booter:Quirks:DisableVariableWrite" "$C")" = true ] || die "the author's settings no longer block firmware writes"
# After a crash macOS's own restart hung (seen without debug=0x100), and a freeze has nothing left to restart it:
# either way the laptop stayed stuck until the power button was held. FCHWatchdog (source in kext/FCHWatchdog) arms
# the chipset's hardware timer: 120 s without a sign of life from the kernel and the chipset resets the machine.
# Proven on the laptop by stopping the sign of life: reset after 114 s, back at the desktop by itself.
cp -R "$HERE/kext/FCHWatchdog/FCHWatchdog.kext" "$OUT/EFI/OC/Kexts/"
i=0; while "$PB" -c "Print :Kernel:Add:$i:BundlePath" "$C" >/dev/null 2>&1; do i=$((i + 1)); done
"$PB" -c "Add :Kernel:Add:$i dict" -c "Add :Kernel:Add:$i:Arch string x86_64" \
  -c "Add :Kernel:Add:$i:BundlePath string FCHWatchdog.kext" \
  -c "Add :Kernel:Add:$i:Comment string 'Hardware watchdog of the AMD chipset: resets a frozen or crashed macOS'" \
  -c "Add :Kernel:Add:$i:Enabled bool true" -c "Add :Kernel:Add:$i:ExecutablePath string Contents/MacOS/FCHWatchdog" \
  -c "Add :Kernel:Add:$i:MaxKernel string ''" -c "Add :Kernel:Add:$i:MinKernel string ''" \
  -c "Add :Kernel:Add:$i:PlistPath string Contents/Info.plist" "$C"

# The author also switches off the firmware's own five-minute watchdog for the time OpenCore runs. It is left on here:
# the test restarts on the laptop (over 400 counted) ran with it on, and it is the only thing that could restart a start that
# stops in OpenCore (the black screen before macOS, README). Whether this firmware's watchdog fires at all has not
# been tested. If it does, the laptop also restarts when left sitting in OpenCore's menu for five minutes.
"$PB" -c "Set :Misc:Debug:DisableWatchDog false" "$C"

# ---- firmware tables (BIOS 334) -------------------------------------------------------------------------------------
# The author's two tables name objects this firmware does not have (\_SB.PCI0.SBRG.MUEX, \_SB.PCI0.LPC0), so they failed:
# macOS reported battery power with the charger in. Sources are in acpi/.
cp "$HERE/acpi/SSDT-ADP0.aml" "$HERE/acpi/SSDT-EC.aml" "$OUT/EFI/OC/ACPI/"
table SSDT-EC.aml false   # not yet tried on the laptop; the author's version never loaded either

# ---- network --------------------------------------------------------------------------------------------------------
# The author's Wi-Fi driver (MtkWireless 1.1.3) hears no broadcast or multicast on this laptop: the MT7922 hands every
# such frame up still encrypted and the driver drops it. The internet works, but nothing on the network can find the
# laptop (no answer to ARP, no Bonjour, no IPv6 router announcement). The copy in kext/MtkWirelessWifi is the same
# version with one change: it decrypts those frames itself, as the driver already does for another key. Measured
# on the laptop with this very file: 336 of 336 such frames delivered, none failed; a Mac finds it again without help.
cp "$HERE/kext/MtkWirelessWifi/MtkWirelessWifi" "$OUT/EFI/OC/Kexts/MtkWirelessWifi.kext/Contents/MacOS/MtkWirelessWifi"
# Marks the Realtek port (\_SB.PCI0.GPP5.GLAN, path confirmed on the laptop) as built in, which Apple's services expect
# of en0. Not shown to be needed: macOS reports built-in = <00> for every firmware-named PCI device here, this one
# included, whatever OpenCore sets. Kept because the tested installation has it.
plutil -insert 'DeviceProperties.Add.PciRoot(0x0)/Pci(0x1,0x6)/Pci(0x0,0x0)' -dictionary "$C"
plutil -insert 'DeviceProperties.Add.PciRoot(0x0)/Pci(0x1,0x6)/Pci(0x0,0x0).built-in' -data AQ== "$C"

# ---- identity -------------------------------------------------------------------------------------------------------
# The author ships an all-zero UUID. Serial numbers are left as his placeholders: set your own before using an Apple
# Account (see README).
"$PB" -c "Set :PlatformInfo:Generic:SystemUUID $(uuidgen)" "$C"

plutil -lint "$C" >/dev/null || die "the settings file did not pass its check"
echo "boot files for $CORES cores are in $OUT"
