#!/bin/bash
# Makes a USB stick that installs macOS 26 (Tahoe) on an ASUS ROG Strix G713PV in one go.
# Run it on a Mac, in Terminal, WITHOUT sudo (it asks for your password when it needs it):
#
#   bash make-stick.sh            macOS 26.7.5, the version all of this was tested with
#   bash make-stick.sh 26.7.6     that version instead (untested: the kernel patches and the NVIDIA driver may not fit)
#
# It asks for the account to create on the laptop, shows Apple's licence, downloads what is needed (macOS from Apple,
# the boot files and the NVIDIA driver from their authors, each checked against a known checksum) and writes the stick.
# It erases only the USB stick you choose, after you confirm. On the laptop the stick's install.sh ERASES the internal
# SSD: see README.md before you use it.
set -u
export LC_ALL=C

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
TESTED=26.7.5
DRIVER=3.4.1
NM=https://github.com/nullmoth/nvidia-macos-driver/releases/download/v$DRIVER
APP_SHA=ab58ea9331c6aad342dfcce639b33cab374677f7767b297e5f4cf50713c76dbe
PKG_SHA=10919508bb2e3927e638f90b7b9e95af4aff96107fbd0821dea4c68866d55e2e
FW=NVIDIA-Linux-x86_64-620.70.06.run
FW_URL=https://download.nvidia.com/XFree86/Linux-x86_64/620.70.06/$FW
FW_SHA=29118e3abd08c07559bcca3d9c76238d039490af0362a2e5bcfcbe7204afd4b1

APPS=/Applications
WORK=${G713PV_WORK:-$HOME/Library/Caches/G713PV-MacOS}
INSTALLER="$APPS/Install macOS Tahoe.app"
DMG="$INSTALLER/Contents/SharedSupport/SharedSupport.dmg"

ok()   { echo "  OK    $*"; }
step() { echo; echo "== $*"; }
die()  { echo; echo "STOPPED: $*"; exit 1; }
sha()  { shasum -a 256 "$1" | cut -d' ' -f1; }
info() { diskutil info -plist "$1" 2>/dev/null | plutil -extract "$2" raw -o - - 2>/dev/null; }

fetch() {   # url  file  sha256
  if [ -f "$2" ] && [ "$(sha "$2")" = "$3" ]; then ok "$(basename "$2") (already downloaded)"; return 0; fi
  echo "  downloading $(basename "$2")"
  curl -fL --retry 4 --connect-timeout 20 -# -o "$2.part" "$1" || die "could not download $1. Run this again; finished downloads are kept."
  [ "$(sha "$2.part")" = "$3" ] || die "$(basename "$2") is not the reviewed file (checksum differs)."
  mv "$2.part" "$2"; ok "$(basename "$2")"
}

# ---- what to set up on the laptop -----------------------------------------------------------------------------------
answers() {
  step "The laptop"
  local a pw pw2
  printf "Processor: 1) Ryzen 9 7940HX or 7945HX (16 cores)   2) Ryzen 9 7845HX (12 cores)   [1]: "; read -r a
  case "${a:-1}" in 1) CORES=16;; 2) CORES=12;; *) die "type 1 or 2.";; esac
  echo "If the laptop has two internal SSDs, name the one to ERASE exactly as Disk Utility shows it (for example"
  printf "MTFDKBA1T0QFM-1BD1AABGB). With one SSD, just press Enter: "; read -r SSD

  step "The account to create on the laptop (an administrator)"
  printf "Account name (lower case, no spaces, e.g. alex): "; read -r SHORT
  printf "Full name (Enter for %s): " "$SHORT"; read -r FULL; [ -n "$FULL" ] || FULL=$SHORT
  printf "Password: "; stty -echo; read -r pw; stty echo; echo
  printf "The same password again: "; stty -echo; read -r pw2; stty echo; echo
  [ "$pw" = "$pw2" ] || die "the two passwords differ."
  mkdir -p "$WORK" && chmod 700 "$WORK" || die "cannot write to $WORK"
  # only a salted hash of the password leaves this function
  printf '%s' "$pw" | perl "$HERE/lib/user-record.pl" "$SHORT" "$FULL" > "$WORK/user.plist" || die "the account could not be prepared."
  chmod 600 "$WORK/user.plist"; ok "account \"$SHORT\" prepared (the password is kept only as a salted hash)"

  step "Following the first start from another computer (optional)"
  echo "Until the NVIDIA driver is installed the laptop's screen stays black. With Remote Login on and a network, you"
  echo "can watch it from this Mac:  ssh $SHORT@<the laptop>  tail -f /Library/G713PV/first-start.log"
  rm -f "$WORK/remote-login" "$WORK/wifi-name" "$WORK/wifi-password"
  printf "Turn on Remote Login (SSH) on the laptop? It stays on until you turn it off in System Settings. [y/N]: "; read -r a
  case "$a" in y|Y|yes) : > "$WORK/remote-login";; esac
  echo "An Ethernet cable needs nothing. For Wi-Fi, the network's password is stored on the stick, readable by anyone"
  echo "who has the stick. The laptop deletes its own copy after use; the stick keeps it until you erase the stick."
  printf "Wi-Fi network for the laptop to join (Enter for none): "; read -r a
  if [ -n "$a" ]; then
    printf '%s' "$a" > "$WORK/wifi-name"
    printf "Its password: "; stty -echo; read -r pw; stty echo; echo
    printf '%s' "$pw" > "$WORK/wifi-password"; chmod 600 "$WORK/wifi-name" "$WORK/wifi-password"
  fi
}

licence() {
  step "Apple's software licence"
  echo "The install on the laptop runs without stopping, so Apple's licence has to be accepted here. It allows macOS"
  echo "only on Apple-branded computers; installing it on this laptop is outside it, and that is your decision."
  printf "Press Enter to read it (space scrolls, q ends)... "; read -r _
  "$INSTALLER/Contents/Resources/startosinstall" --license 2>/dev/null | less -E || die "the licence could not be shown."
  printf "Type AGREE to accept it: "; read -r a
  [ "$a" = AGREE ] || die "the licence was not accepted; nothing was written."
}

# ---- macOS from Apple -----------------------------------------------------------------------------------------------
have_installer() {
  [ -x "$INSTALLER/Contents/Resources/createinstallmedia" ] || return 1
  # a small "stub" app has no SharedSupport.dmg and cannot make a stick
  [ -n "$(find "$INSTALLER/Contents/SharedSupport" -name SharedSupport.dmg -size +10000000k 2>/dev/null)" ]
}

installer_version() {   # the macOS version inside the installer app, or nothing
  local m v; m=$(mktemp -d /tmp/macos-installer.XXXXXX)
  hdiutil attach -quiet -noverify -nobrowse -readonly -mountpoint "$m" "$DMG" >/dev/null 2>&1 || { rmdir "$m"; return 0; }
  v=$(plutil -extract Assets.0.OSVersion raw -o - "$m/com_apple_MobileAsset_MacSoftwareUpdate/com_apple_MobileAsset_MacSoftwareUpdate.xml" 2>/dev/null)
  hdiutil detach -quiet "$m" >/dev/null 2>&1 || hdiutil detach -force -quiet "$m" >/dev/null 2>&1; rmdir "$m" 2>/dev/null
  echo "$v" | grep -E '^26\.[0-9.]+$'
}

get_macos() {
  step "macOS 26 from Apple (about 18 GB)"
  local free list v have a
  list=$(softwareupdate --list-full-installers 2>/dev/null | sed -n 's/.*Version: \(26\.[0-9.]*\),.*/\1/p')
  [ -n "$list" ] || die "Apple offers no macOS 26 installer to this Mac."
  echo "$list" | grep -qxF "$WANT" || die "Apple does not offer macOS $WANT to this Mac. It offers: $(echo $list)"
  v=$WANT
  ok "version to use: macOS $v"
  if have_installer; then
    have=$(installer_version)
    if [ "$have" = "$v" ]; then ok "it is already in Applications"; return 0; fi
    echo; echo "Applications already holds a macOS installer: version ${have:-unknown}."
    printf "Type REPLACE to delete it and download %s: " "$v"; read -r a
    [ "$a" = REPLACE ] || die "nothing was changed."
    sudo rm -rf "$INSTALLER" || die "the old installer could not be deleted. Drag it to the Trash and run this again."
  fi
  free=$(df -k "$APPS" | awk 'NR==2{print int($4/1000000)}')
  [ "$free" -ge 40 ] || die "about 40 GB of free space is needed on this Mac for the download; it has $free GB."
  echo "  downloading macOS $v. This can take a long time; keep the Mac plugged in."
  sudo softwareupdate --fetch-full-installer --full-installer-version "$v" || die "the macOS download failed. Run this again."
  have_installer || die "the macOS installer is not complete in $APPS. Run this again."
  ok "macOS $v is ready"
}

# ---- what goes on the stick -----------------------------------------------------------------------------------------
prepare() {
  step "Boot files, NVIDIA driver, first-start package"
  bash "$HERE/build-efi.sh" "$WORK/efi" "$CORES" >/dev/null || die "the boot files could not be built."
  ok "boot files built for $CORES cores"
  mkdir -p "$WORK/dl"
  fetch "$NM/1401-Mac-$DRIVER.dmg" "$WORK/dl/1401-Mac-$DRIVER.dmg" "$APP_SHA"
  fetch "$NM/nullmoth-nvidia-$DRIVER.tar.gz" "$WORK/dl/nullmoth-nvidia-$DRIVER.tar.gz" "$PKG_SHA"
  fetch "$FW_URL" "$WORK/dl/$FW" "$FW_SHA"

  # first-start.pkg: first-start.sh and what it needs, with a launch daemon that runs it. Apple's installer is given
  # the package and installs it during the first start of the installed macOS (seen on the laptop; it need not be
  # signed). launchd has read /Library/LaunchDaemons by then, so the package's own script starts the daemon.
  # Files put on the SSD before the install would not do: the installer moves them into "Previous Content".
  local r="$WORK/pkgroot" m
  rm -rf "$r"; mkdir -p "$r/Library/G713PV/driver" "$r/Library/LaunchDaemons"
  m=$(mktemp -d /tmp/1401-app.XXXXXX)
  hdiutil attach -quiet -nobrowse -readonly -mountpoint "$m" "$WORK/dl/1401-Mac-$DRIVER.dmg" || die "NullMoth's app image could not be opened."
  cp "$m/1401.app/Contents/Resources/nullmoth-setup.sh" "$m/1401.app/Contents/Resources/NullMothSafe.efi" "$r/Library/G713PV/driver/" || die "NullMoth's setup script was not found in its app."
  hdiutil detach -quiet "$m"; rmdir "$m" 2>/dev/null
  cp "$WORK/dl/nullmoth-nvidia-$DRIVER.tar.gz" "$WORK/dl/$FW" "$r/Library/G713PV/driver/"
  echo "$PKG_SHA" > "$r/Library/G713PV/driver/package.sha256"
  cp "$HERE/stick/first-start.sh" "$WORK/user.plist" "$r/Library/G713PV/"
  for f in remote-login wifi-name wifi-password; do [ ! -f "$WORK/$f" ] || { cp "$WORK/$f" "$r/Library/G713PV/"; chmod 600 "$r/Library/G713PV/$f"; }; done
  cat > "$r/Library/LaunchDaemons/org.g713pv.first-start.plist" <<'X'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>Label</key><string>org.g713pv.first-start</string>
<key>ProgramArguments</key><array><string>/bin/bash</string><string>/Library/G713PV/first-start.sh</string></array>
<key>RunAtLoad</key><true/>
</dict></plist>
X
  chmod 600 "$r/Library/G713PV/user.plist"; chmod 644 "$r/Library/LaunchDaemons/org.g713pv.first-start.plist"
  xattr -cr "$r"
  rm -rf "$WORK/pkgscripts"; mkdir -p "$WORK/pkgscripts"
  printf '%s\n' '#!/bin/bash' 'launchctl bootstrap system "$3/Library/LaunchDaemons/org.g713pv.first-start.plist"' 'exit 0' > "$WORK/pkgscripts/postinstall"
  chmod 755 "$WORK/pkgscripts/postinstall"
  pkgbuild --quiet --root "$r" --scripts "$WORK/pkgscripts" --identifier org.g713pv.first-start --version 1 --ownership recommended "$WORK/component.pkg" \
    && productbuild --quiet --package "$WORK/component.pkg" "$WORK/first-start.pkg" || die "the first-start package could not be built."
  # first-start.tar: the same files for install.sh's rescue run (the installer's system has nothing that opens a
  # package). Owned by root in the archive; only the two things themselves, so unpacking leaves /Library's own
  # folders alone.
  COPYFILE_DISABLE=1 tar -cf "$WORK/first-start.tar" --no-xattrs --no-mac-metadata --uid 0 --gid 0 -C "$r" \
    Library/G713PV Library/LaunchDaemons/org.g713pv.first-start.plist || die "the first-start files could not be packed."
  chmod 600 "$WORK/first-start.tar" "$WORK/first-start.pkg"
  rm -rf "$r" "$WORK/pkgscripts" "$WORK/component.pkg" "$WORK/user.plist" "$WORK/remote-login" "$WORK/wifi-name" "$WORK/wifi-password"
  ok "first-start package built ($(( $(stat -f %z "$WORK/first-start.pkg") / 1000000 )) MB)"
}

choose_stick() {
  step "Choose the USB stick (it will be erased)"
  diskutil list external physical
  echo; printf "Type the stick's name, for example disk4: "; read -r DISK
  DISK=${DISK#/dev/}
  echo "$DISK" | grep -qE '^disk[0-9]+$' || die "'$DISK' is not a disk name like disk4. Nothing was erased."
  [ "$(info "$DISK" WholeDisk)" = true ] || die "$DISK was not found. Nothing was erased."
  [ "$(info "$DISK" Internal)" = false ] && [ "$(info "$DISK" BusProtocol)" = USB ] || die "$DISK is not an external USB stick. Nothing was erased."
  if diskutil list "$DISK" | grep -q Apple_APFS; then die "$DISK holds an APFS volume, so it looks like a Mac or backup drive. Nothing was erased. If it really is your stick, erase it in Disk Utility as 'MS-DOS (FAT)' first."; fi
  local size name; size=$(info "$DISK" TotalSize); name=$(info "$DISK" MediaName)
  case "$size" in ''|*[!0-9]*) die "the size of $DISK could not be read. Nothing was erased.";; esac
  [ "$size" -ge 29000000000 ] || die "$DISK is too small: a 32 GB stick or larger is needed. Nothing was erased."
  [ "$size" -le 280000000000 ] || die "$DISK is larger than 256 GB, which looks like a backup drive. Nothing was erased."
  echo; echo "EVERYTHING on $DISK ($name, $((size / 1000000000)) GB) will be erased."
  printf "Type ERASE to go on: "; read -r a
  [ "$a" = ERASE ] || die "nothing was erased."
}

find_part() {   # key  value  -> the partition of the stick that has it
  local i; for i in 1 2 3 4 5; do [ "$(info "${DISK}s$i" "$1")" = "$2" ] && { echo "${DISK}s$i"; return 0; }; done; return 1
}
mounted() {   # partition -> its mount point, mounting it if needed
  local m; m=$(info "$1" MountPoint); [ -n "$m" ] || { sudo diskutil mount "$1" >/dev/null; m=$(info "$1" MountPoint); }
  [ -d "$m" ] && echo "$m"
}

write_stick() {
  step "Writing the stick (20 minutes or more; do not unplug it)"
  local data efi m
  sudo diskutil partitionDisk "$DISK" GPT JHFS+ MACOSINSTALL 22g "MS-DOS FAT32" G713PV R || die "the stick could not be prepared"
  sleep 3
  [ -d /Volumes/MACOSINSTALL ] || die "the prepared stick did not appear. Unplug it, plug it in and run this again."
  sudo "$INSTALLER/Contents/Resources/createinstallmedia" --volume /Volumes/MACOSINSTALL --nointeraction \
    || die "Apple's tool could not write the installer. If macOS asked to let Terminal use a removable volume, allow it and run this again."
  ok "macOS installer written"

  data=$(find_part VolumeName G713PV) && m=$(mounted "$data") || die "the stick's second part could not be opened"
  mkdir -p "$m/answers" && cp "$HERE/stick/install.sh" "$WORK/first-start.pkg" "$WORK/first-start.tar" "$m/" && cp -R "$WORK/efi/EFI" "$m/" || die "copying to the stick failed"
  md5 -q "$DMG" > "$m/answers/installer.md5"; md5 -q "$WORK/first-start.tar" > "$m/answers/first-start.md5"
  md5 -q "$WORK/first-start.pkg" > "$m/answers/first-start-pkg.md5"
  date -u '+%Y-%m-%dT%H:%M:%SZ' > "$m/answers/licence-agreed"; echo "$WANT" > "$m/answers/macos-version"
  [ -z "$SSD" ] || printf '%s\n' "$SSD" > "$m/answers/ssd-model"
  efi=$(find_part Content EFI) && m=$(mounted "$efi") || die "the stick's startup part could not be opened"
  sudo cp -R "$WORK/efi/EFI" "$m/" && sync || die "copying the boot files failed"
  # macOS writes a "._name" file beside files it puts on a FAT volume (their extended attributes have nowhere else to
  # go, and cp -X does not stop it). Removed here, and left out of the check below, which once called a good stick bad.
  for efi in "$(find_part VolumeName G713PV)" "$(find_part Content EFI)"; do
    m=$(mounted "$efi") && sudo find "$m" -name '._*' -not -path '*/.Spotlight-V100/*' -not -path '*/.fseventsd/*' -delete 2>/dev/null
  done
  ok "boot files, install script and first-start package copied"

  # read everything back from the stick itself, not from this Mac's memory
  step "Checking the stick (reads 19 GB; do not unplug it)"
  cd /; sync
  diskutil unmountDisk "$DISK" >/dev/null 2>&1 || sudo diskutil unmountDisk force "$DISK" >/dev/null 2>&1 || die "the stick is in use. Close windows that show it and run this again."
  diskutil mountDisk "$DISK" >/dev/null 2>&1; sleep 3
  m=$(mounted "$(find_part VolumeName "Install macOS Tahoe")") || die "the installer part of the stick could not be opened"
  cmp "$DMG" "$m/Install macOS Tahoe.app/Contents/SharedSupport/SharedSupport.dmg" || die "the installer on the stick is DAMAGED. Use another stick."
  m=$(mounted "$(find_part VolumeName G713PV)") || die "the stick's second part could not be opened"
  cmp "$WORK/first-start.pkg" "$m/first-start.pkg" && cmp "$WORK/first-start.tar" "$m/first-start.tar" && cmp "$HERE/stick/install.sh" "$m/install.sh" \
    && diff -r -x '._*' "$WORK/efi/EFI" "$m/EFI" >/dev/null \
    || die "the stick did not keep its files correctly. Use another stick."
  m=$(mounted "$(find_part Content EFI)") || die "the stick's startup part could not be opened"
  sudo diff -r -x '._*' "$WORK/efi/EFI" "$m/EFI" >/dev/null || die "the stick did not keep the boot files correctly. Use another stick."
  ok "everything on the stick is identical to this Mac's copies"
  rm -f "$WORK/first-start.pkg" "$WORK/first-start.tar"          # they hold the account record
  for i in 1 2 3 4 5; do diskutil eject "$DISK" >/dev/null 2>&1; sleep 2; [ -z "$(info "$DISK" WholeDisk)" ] && { ok "stick ejected: you can unplug it"; return 0; }; done
  echo "  NOTE  the stick is still in use. Eject it in Finder BEFORE you unplug it."
}

main() {
  [ "$(uname)" = Darwin ] || die "this runs on a Mac."
  [ "$(id -u)" != 0 ] || die "run it without sudo:  bash make-stick.sh"
  WANT=${1:-$TESTED}
  case "$WANT" in 26.[0-9]*) ;; *) die "'$WANT' is not a macOS 26 version. Use for example 26.7.6, or nothing for $TESTED.";; esac
  caffeinate -i -w $$ &
  answers
  get_macos
  licence
  prepare
  choose_stick
  write_stick
  echo; echo "DONE. On the laptop: start from the stick, open Utilities > Terminal, run  sh /Volumes/G713PV/install.sh"
}

[ "${BASH_SOURCE[0]}" = "$0" ] && main "$@"
