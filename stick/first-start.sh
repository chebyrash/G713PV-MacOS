#!/bin/bash
# Runs once, as root, at the first start of the newly installed macOS (install.sh puts it on the SSD from
# first-start.tar, with a launch daemon). It creates the account prepared on the Mac and installs the NVIDIA driver,
# then restarts. The screen is black with a cursor meanwhile: macOS 26 cannot draw its setup screens without a
# graphics driver.
#
# The record of what it did is /Library/G713PV/first-start.log.
D=/Library/G713PV
exec >>"$D/first-start.log" 2>&1
set -u
PATH=/usr/bin:/bin:/usr/sbin:/sbin
say() { echo "$(date '+%H:%M:%S') $*"; }
if [ -f "$D/done" ]; then
  # Finished before. If Apple's installer installs first-start.pkg only now (it hands it over at a login window, and a
  # freshly installed macOS without a graphics driver never got that far: seen on the laptop), the files are back.
  rm -rf "$D/driver" "$D/user.plist" "$D/wifi-name" "$D/wifi-password" "$D/remote-login" /Library/LaunchDaemons/org.g713pv.first-start.plist
  exit 0
fi
say "first start"

# The disk macOS runs from, and its startup (EFI) partition. With the stick still plugged in there are two such
# partitions; everything below uses this one.
store=$(diskutil info / | sed -n 's/^ *APFS Physical Store: *//p' | head -1)
whole=$(diskutil info "$store" | sed -n 's/^ *Part of Whole: *//p' | head -1)
esp=/Volumes/G713PV-ESP

# A stop leaves the screen black, so the record is also put where it can be read after starting from the stick:
# G713PV-first-start.log at the top of the SSD's startup partition.
keep_log() {
  [ "$1" = 0 ] && return
  mkdir -p "$esp"; diskutil mount -mountPoint "$esp" "${whole}s1" >/dev/null 2>&1
  cat "$D/first-start.log" "$D/driver-setup.log" > "$esp/G713PV-first-start.log" 2>/dev/null; sync
}
trap 'keep_log $?' EXIT

# ---- remote access, if it was asked for on the Mac ------------------------------------------------------------------
# First, so that the rest can be followed from another computer:  ssh <account>@<laptop>, tail -f the log above.
if [ -f "$D/remote-login" ]; then
  launchctl load -w /System/Library/LaunchDaemons/ssh.plist && say "Remote Login on"
  rm -f "$D/remote-login"
fi
if [ -f "$D/wifi-name" ]; then
  i=0; dev=""
  until dev=$(networksetup -listallhardwareports | awk '/Hardware Port: Wi-Fi/{getline; print $2}') && [ -n "$dev" ]; do
    i=$((i + 1)); [ $i -le 12 ] || break; sleep 5; done      # the Wi-Fi driver takes a while at a first start
  if [ -n "$dev" ]; then
    networksetup -setairportpower "$dev" on
    # the command prints nothing when it has joined, and its error otherwise; the network may not be in sight at once
    i=0
    while out=$(networksetup -setairportnetwork "$dev" "$(cat "$D/wifi-name")" "$(cat "$D/wifi-password" 2>/dev/null)" 2>&1)
          [ -n "$out" ] && [ $i -lt 6 ]; do i=$((i + 1)); sleep 10; done
    say "Wi-Fi ($dev): ${out:-joined $(cat "$D/wifi-name")}"
  else say "no Wi-Fi device appeared; going on without a network"; fi
fi

# ---- the account ----------------------------------------------------------------------------------------------------
# user.plist is the record macOS itself keeps for a local account, with the password as a salted hash.
NODE=/var/db/dslocal/nodes/Default
if [ -f "$D/user.plist" ]; then
  name=$(plutil -extract name.0 raw -o - "$D/user.plist") || { say "STOP the account record cannot be read"; exit 1; }
  install -m 600 -o root -g wheel "$D/user.plist" "$NODE/users/$name.plist" || { say "STOP the account record could not be placed"; exit 1; }
  killall opendirectoryd; sleep 5          # it reads the records when it starts
  i=0; until dscl . -read "/Users/$name" UniqueID >/dev/null 2>&1; do i=$((i + 1)); [ $i -le 30 ] || { say "STOP macOS does not see the account"; exit 1; }; sleep 2; done
  dscl . -append /Groups/admin GroupMembership "$name"
  createhomedir -c -u "$name" >/dev/null
  # After a crash or a watchdog reset macOS holds the login for 60 s behind a "because of a problem" prompt. Without
  # it the laptop is back at its desktop by itself (seen in loginwindow's log on the laptop).
  # Written as a file: at this point the account has no session, and `defaults` run as the account could not write
  # ("Could not write domain com.apple.loginwindow", seen on the laptop).
  p="/Users/$name/Library/Preferences/com.apple.loginwindow"
  defaults write "$p" SkipRestartTALWarning -bool true && chown "$name" "$p.plist" || say "the restart prompt could not be turned off"
  touch /var/db/.AppleSetupDone            # no first-run setup screens: there is an account now
  # Apple's installer leaves this cookie, and loginwindow then starts Setup Assistant for its terms screen however
  # AppleSetupDone is set ("Setup launch reason: terms and conditions", "System requires license: 1"; seen on the
  # laptop after a stick install: it sat at that screen until the cookie was removed). The licence was agreed by
  # install.sh (--agreetolicense), so the cookie goes.
  rm -f /var/db/.AppleSetupTermsOfService
  rm -f "$D/user.plist"
  say "account $name created (administrator)"
fi

# ---- macOS updates --------------------------------------------------------------------------------------------------
# A macOS update replaces the kernel that the OpenCore patches and the NVIDIA driver were made for, so macOS must not
# download or install one by itself; a fresh installation is set to do both. Security responses are included, because
# they change system files and restart. macOS still checks and shows what is available, and malware definitions
# (XProtect) still update.
for k in AutomaticDownload AutomaticallyInstallMacOSUpdates CriticalUpdateInstall; do
  defaults write /Library/Preferences/com.apple.SoftwareUpdate "$k" -bool false
done
say "automatic macOS updates off"

# ---- the NVIDIA driver ----------------------------------------------------------------------------------------------
# NullMoth's own setup script, as its app runs it: installs the driver, places NMTrust.kext and blocks macOS's basic
# display driver in the OpenCore settings this Mac started from. NVIDIA's package beside the driver package is the
# firmware source, so nothing is downloaded.
# The settings to change are named, not left to the script to find: with the stick still plugged in there are two
# OpenCore partitions, and the one that matters is on the disk macOS runs from.
if [ ! -f /Library/NullMoth/driver-version ]; then
  pkg=$(ls "$D"/driver/nullmoth-nvidia-*.tar.gz | head -1)
  mkdir -p "$esp"
  diskutil mount -mountPoint "$esp" "${whole}s1" >/dev/null && [ -f "$esp/EFI/OC/config.plist" ] \
    || { say "STOP the OpenCore settings on ${whole}s1 (the disk macOS runs from) were not found"; exit 1; }
  say "installing the NVIDIA driver from ${pkg##*/}, OpenCore settings on ${whole}s1"
  bash "$D/driver/nullmoth-setup.sh" --pkg "$pkg" --sha "$(cat "$D/driver/package.sha256")" --tool "$D/driver/NullMothSafe.efi" \
    --config "$esp/EFI/OC/config.plist" > "$D/driver-setup.log" 2>&1
  tail -1 "$D/driver-setup.log" | grep -q '^RESULT ok' \
    || { say "STOP the driver setup did not finish: $(grep -E '^STOP' "$D/driver-setup.log" | tail -1)"; exit 1; }
  # Without these two the next start has the driver and macOS's basic display driver competing for the screen.
  c="$esp/EFI/OC/config.plist"; PB=/usr/libexec/PlistBuddy; block=""; trust=""; i=0
  while v=$("$PB" -c "Print :Kernel:Block:$i:Identifier" "$c" 2>/dev/null); do
    [ "$v" = com.apple.iokit.IONDRVSupport ] && block=$("$PB" -c "Print :Kernel:Block:$i:Enabled" "$c"); i=$((i + 1)); done
  i=0; while v=$("$PB" -c "Print :Kernel:Add:$i:BundlePath" "$c" 2>/dev/null); do
    [ "$v" = NMTrust.kext ] && trust=$("$PB" -c "Print :Kernel:Add:$i:Enabled" "$c"); i=$((i + 1)); done
  [ "$block" = true ] && [ "$trust" = true ] && [ -d "$esp/EFI/OC/Kexts/NMTrust.kext" ] \
    || { say "STOP the driver is installed but the OpenCore settings were not changed (display block: ${block:-missing}, NMTrust: ${trust:-missing}); not restarting"; exit 1; }
  sync; diskutil unmount "$esp" >/dev/null
  say "driver installed, OpenCore settings checked"
fi

# ---- tidy up and restart --------------------------------------------------------------------------------------------
# What install.sh put on the empty disk. Apple's installer moves what it finds on the disk into "Previous Content" at
# the top of the data volume (19 GB, seen on the laptop); on a disk erased just before, all of that is install.sh's.
V=/System/Volumes/Data
# The Wi-Fi name and password go only now: a start that stopped above must be able to join again when it is repeated.
rm -rf "$V/Previous Content" "$V/.g713pv" "$V/first-start.tar" "$D/driver" "$D/wifi-name" "$D/wifi-password"
touch "$D/done"
rm -f /Library/LaunchDaemons/org.g713pv.first-start.plist
say "done, restarting"
shutdown -r now
