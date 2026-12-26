#!/bin/bash
# Installs macOS on the ASUS ROG Strix G713PV's internal SSD, from the stick make-stick.sh wrote.
#
# Start the laptop from the stick, wait for the macOS installer, open Utilities > Terminal and run:
#     sh /Volumes/G713PV/install.sh
#
# It ERASES the laptop's internal SSD (after showing it and counting down), copies the installer and the first-start
# package to it, puts the boot files on it and starts Apple's installer. Everything after that runs by itself.
#
#     sh /Volumes/G713PV/install.sh --check     shows what it would do and changes nothing
#     sh /Volumes/G713PV/install.sh --finish    after the install, if the laptop ends at a black screen with no
#                                               account: puts the first-start package's files on the SSD by hand
#
# The stick is read in 64 MB pieces with the position saved on the SSD, because this laptop has dropped USB sticks
# during long reads. After a drop it waits for the stick and goes on; after a restart it goes on from the same place
# and does not erase again.
set -u

VOLS=${TEST_VOLS:-/Volumes}          # changed only by the tests
HERE=$(cd "$(dirname "$0")" && pwd)
STICK=${HERE##*/}                    # the name of the stick's volume this script is on
NAME="Macintosh HD"
APP="Install macOS Tahoe.app"
DMG="$APP/Contents/SharedSupport/SharedSupport.dmg"
PKG=first-start.pkg
MB=1048576
PIECE=64                             # megabytes per read
PAUSE=1                              # seconds between reads; grows after each drop
NAP=${TEST_NAP:-3}
DROPS=0

say()  { echo "$*"; }
stop() { echo; echo "STOPPED: $*"; exit 1; }
size() { ls -ln "$1" 2>/dev/null | awk '{print $5; exit}'; }

# ---- reading the stick ----------------------------------------------------------------------------------------------
# After a drop, dead entries stay in /Volumes and macOS can still answer from memory for a file that is gone, so a
# source counts only if the piece needed next can really be read from it. A connection that failed is remembered as
# dead by its device name, until nothing is mounted from it any more (macOS then reuses the name).
DEAD=" "; SRC=""
device_of() { mount | awk -v p=" on $1 (" 'index($0, p) {print $1; exit}'; }
volume_of() { local p=${1#$VOLS/}; echo "$VOLS/${p%%/*}"; }

mark_dead() {
  local d; [ -n "$SRC" ] || return 0
  d=$(device_of "$(volume_of "$SRC")"); [ -n "$d" ] && DEAD="$DEAD$d "
  SRC=""; DROPS=$((DROPS + 1))
}

find_source() {   # path-on-the-stick  piece-number  -> SRC
  local f d keep=" " all
  SRC=""; all=$(mount)
  for d in $DEAD; do case "$all" in *"$d on "*) keep="$keep$d ";; esac; done
  DEAD=$keep
  for f in "$VOLS"/*/"$1"; do
    case "$f" in "$TARGET"/*) continue;; esac
    [ -f "$f" ] || continue
    d=$(device_of "$(volume_of "$f")"); case "$DEAD" in *" ${d:-none} "*) continue;; esac
    if dd if="$f" of=/dev/null bs=$MB skip=$(( $2 * PIECE )) count=1 2>/dev/null; then SRC=$f; return 0; fi
  done
  return 1
}

wait_for_stick() {   # path-on-the-stick  piece-number
  local told=0 polls=0 dev
  while ! find_source "$1" "$2"; do
    if [ $told = 0 ]; then
      echo
      say ">>> The laptop lost the stick. UNPLUG it, count to five, and PLUG IT IN again (any port)."
      say "    Nothing is lost. Waiting for it..."
      told=1
    fi
    polls=$((polls + 1))
    if [ $((polls % 20)) = 0 ]; then
      say ">>> The laptop still does not see the stick. Restart it, start the installer from the stick again"
      say "    and run this command again. It goes on from the same place."
    fi
    sleep "$NAP"
    # Recovery normally mounts it by itself; this helps when it does not
    for dev in $(diskutil list external physical 2>/dev/null | awk '/Apple_HFS|Microsoft Basic Data/ {print $NF}'); do
      diskutil mount "$dev" >/dev/null 2>&1
    done
  done
  if [ $told = 1 ]; then
    [ $PAUSE -lt 6 ] && PAUSE=$((PAUSE + 1))
    say "    Stick found, going on."
  fi
}

copy_big() {   # path-on-the-stick  md5  : to the same path on the SSD, resumable
  local rel=$1 want=$2 dest="$TARGET/$1" state="$TARGET/.g713pv/$(echo "$1" | tr '/ ' '__')" n=0 total pieces got
  [ -f "$state.ok" ] && return 0
  [ -f "$state" ] && n=$(cat "$state"); case "$n" in ''|*[!0-9]*) n=0;; esac
  wait_for_stick "$rel" "$n"
  total=$(size "$SRC"); case "$total" in ''|*[!0-9]*) stop "the size of $rel could not be read";; esac
  pieces=$(( (total + PIECE * MB - 1) / (PIECE * MB) ))
  mkdir -p "$(dirname "$dest")" || stop "cannot write to \"$NAME\""
  [ $n -gt 0 ] && [ "$n" -lt "$pieces" ] && say "Going on from $(( n * PIECE / 1000 )) GB."
  say "Copying ${rel##*/} ($(( total / 1000000 )) MB)..."
  while [ $n -lt $pieces ]; do
    if dd if="$SRC" of="$dest" bs=$MB skip=$((n * PIECE)) seek=$((n * PIECE)) count=$PIECE conv=notrunc 2>/dev/null; then
      n=$((n + 1)); echo $n > "$state" || stop "cannot write to \"$NAME\""
      printf '\r  %d%%  (%d of %d pieces)   ' $((n * 100 / pieces)) $n $pieces
      sleep "${TEST_PAUSE:-$PAUSE}"
    else
      mark_dead; sleep 1; wait_for_stick "$rel" "$n"
    fi
  done
  echo; sync
  got=$(size "$dest")
  [ "$got" = "$total" ] || { rm -f "$state"; stop "the copy of ${rel##*/} has the wrong size. Run this again."; }
  got=$(md5 -q "$dest")
  if [ "$got" != "$want" ]; then
    rm -f "$state"
    echo "  expected $want"; echo "  got      $got"
    stop "the copy of ${rel##*/} is not identical, so it will not be used. Run this again."
  fi
  touch "$state.ok"
}

try_small() {   # the installer app without its 18 GB image, from SRC
  local f name src=${SRC%/Contents/*}
  mkdir -p "$TARGET/$APP/Contents/SharedSupport" || stop "cannot write to \"$NAME\""
  for f in "$src"/Contents/*; do
    name=${f##*/}; [ "$name" = SharedSupport ] && continue
    rm -rf "$TARGET/$APP/Contents/$name"
    cp -Rp "$f" "$TARGET/$APP/Contents/" 2>/dev/null || return 1
  done
  for f in "$src"/Contents/SharedSupport/*; do
    [ "${f##*/}" = SharedSupport.dmg ] && continue
    [ -e "$f" ] || continue
    cp -Rp "$f" "$TARGET/$APP/Contents/SharedSupport/" 2>/dev/null || return 1
  done
  [ -x "$TARGET/$APP/Contents/Resources/startosinstall" ]
}

copy_small() {
  local tries=0
  [ -f "$TARGET/.g713pv/small.ok" ] && return 0
  say "Copying the installer's small files..."
  wait_for_stick "$DMG" 0
  until try_small; do
    tries=$((tries + 1)); [ $tries -le 15 ] || stop "the installer's small files could not be copied"
    mark_dead; sleep 1; wait_for_stick "$DMG" 0
  done
  touch "$TARGET/.g713pv/small.ok"
}

# ---- the SSD --------------------------------------------------------------------------------------------------------
internal_disks() {   # whole disks that are not USB and not removable
  local d i
  for d in $(diskutil list physical 2>/dev/null | awk '/^\/dev\/disk[0-9]+ / {print $1}'); do
    not_usb "$d" && echo "${d#/dev/}"
  done
}
field() { diskutil info "$1" 2>/dev/null | sed -n "s|^ *$2: *||p" | head -1; }   # "|": one field name contains "/"
not_usb() { ! diskutil info "$1" 2>/dev/null | grep -Eq 'Protocol: *(USB|Secure Digital|Disk Image)|Removable Media: *Removable'; }

# The whole disk "Macintosh HD" is on, worked out from the mounted volume every time: disk numbers change between starts.
disk_of_target() {
  local store whole
  store=$(field "$TARGET" 'APFS Physical Store'); whole=$(field "$store" 'Part of Whole')
  echo "$whole" | grep -Eq '^disk[0-9]+$' || stop "the disk \"$NAME\" is on could not be worked out"
  not_usb "$whole" || stop "\"$NAME\" is on $whole, which is not an internal disk. Nothing was written."
  [ "$(field "${whole}s1" 'Partition Type')" = EFI ] || stop "$whole has no startup partition where one is expected"
  DISK=$whole
}

choose_disk() {   # -> DISK, or stops
  local all want
  all=$(internal_disks); want=$(cat "$HERE/answers/ssd-model" 2>/dev/null)
  if [ -n "$want" ]; then
    for DISK in $all; do [ "$(field "$DISK" 'Device / Media Name')" = "$want" ] && return 0; done
    stop "no internal disk called \"$want\" (the name given when the stick was made). Found: $(for d in $all; do field "$d" 'Device / Media Name'; done | tr '\n' ' ')"
  fi
  set -- $all
  [ $# = 1 ] || stop "this laptop has $# internal disks, so the one to erase must be named when the stick is made (make-stick.sh asks for it). Found: $(for d in $all; do field "$d" 'Device / Media Name'; done | tr '\n' ' ')"
  DISK=$1
}

# ---- after the install, if Apple's installer left the first-start package out -----------------------------------------
# The package is not signed, and Apple's installer may refuse it or skip it. macOS is then on the SSD with no account
# and no NVIDIA driver. Started from the stick again, this puts the package's files on the installed system; they run
# at its next start exactly as if the installer had installed them.
can_unpack() { command -v pkgutil >/dev/null 2>&1 && echo pkgutil && return 0; command -v tar >/dev/null 2>&1 && echo tar; }
finish() {
  local want tmp root p data="$VOLS/$NAME - Data"
  [ -d "$data" ] || diskutil mount "$NAME - Data" >/dev/null 2>&1
  [ -d "$data/Library/LaunchDaemons" ] || stop "the installed system's data volume (\"$NAME - Data\") was not found. Is macOS installed on the SSD?"
  [ ! -f "$data/Library/G713PV/first-start.sh" ] || { say "The first-start files are already on the SSD. Restart and choose \"$NAME\"."; exit 0; }
  want=$(tr -d ' \r\n' < "$HERE/answers/first-start.md5" 2>/dev/null)
  echo "$want" | grep -Eq '^[0-9a-f]{32}$' || stop "the stick's checksums are missing. Make it again with make-stick.sh."
  TARGET=$data; mkdir -p "$TARGET/.g713pv" || stop "cannot write to \"$NAME - Data\""
  # the copy made before the install is normally still there, at the top of the data volume
  if [ "$(md5 -q "$TARGET/$PKG" 2>/dev/null)" != "$want" ]; then rm -f "$TARGET/.g713pv/$PKG" "$TARGET/.g713pv/$PKG.ok"; copy_big "$PKG" "$want"; fi
  tmp="$TARGET/.g713pv/unpacked"; rm -rf "$tmp"; mkdir -p "$tmp/root" || stop "cannot write to \"$NAME - Data\""
  if command -v pkgutil >/dev/null 2>&1 && pkgutil --expand-full "$TARGET/$PKG" "$tmp/x" >/dev/null 2>&1; then root=$(echo "$tmp"/x/*.pkg/Payload)
  else   # tar reads the package's outer format too; macOS's tar then names the inner file "x.pkg/Payloadx.pkg/Payload"
    tar -xf "$TARGET/$PKG" -C "$tmp" 2>/dev/null
    for p in "$tmp"/*/Payload "$tmp"/*/*/Payload; do [ -f "$p" ] && tar -xpf "$p" -C "$tmp/root" 2>/dev/null && root="$tmp/root" && break; done
    [ -n "${root:-}" ] || stop "nothing here can open the package (pkgutil and tar both failed)"
  fi
  [ -f "$root/Library/G713PV/first-start.sh" ] && [ -f "$root/Library/LaunchDaemons/org.g713pv.first-start.plist" ] || stop "the package did not unpack as expected"
  cp -Rp "$root/Library/G713PV" "$data/Library/" && cp -p "$root/Library/LaunchDaemons/org.g713pv.first-start.plist" "$data/Library/LaunchDaemons/" \
    || stop "the first-start files could not be placed on the SSD"
  chown -R 0:0 "$data/Library/G713PV" "$data/Library/LaunchDaemons/org.g713pv.first-start.plist"
  chmod 644 "$data/Library/LaunchDaemons/org.g713pv.first-start.plist"; chmod 600 "$data/Library/G713PV/user.plist" 2>/dev/null
  rm -rf "$tmp"; sync
  say "OK: the first-start files are on the SSD. Restart and choose \"$NAME\": it creates the account, installs the"
  say "NVIDIA driver and restarts once more."
}

main() {
  local check=0 want_dmg want_pkg i esp
  [ "${1:-}" = --check ] && check=1
  [ "${1:-}" = --finish ] && { finish; exit 0; }
  TARGET="$VOLS/$NAME"
  [ -f "$HERE/answers/licence-agreed" ] || stop "this stick was made without agreeing to Apple's licence. Make it again with make-stick.sh."
  want_dmg=$(tr -d ' \r\n' < "$HERE/answers/installer.md5" 2>/dev/null); want_pkg=$(tr -d ' \r\n' < "$HERE/answers/first-start.md5" 2>/dev/null)
  echo "$want_dmg$want_pkg" | grep -Eq '^[0-9a-f]{64}$' || stop "the stick's checksums are missing. Make it again with make-stick.sh."

  if [ -f "$TARGET/.g713pv/erased" ]; then
    say "Going on with the install started earlier on \"$NAME\" (it is not erased again)."
  else
    choose_disk
    say "The internal disk to ERASE:  $(field "$DISK" 'Device / Media Name'), $(field "$DISK" 'Disk Size' | sed 's/ (.*//'), $DISK"
    diskutil list "$DISK" | sed 's/^/    /'
    if [ $check = 1 ]; then
      find_source "$DMG" 0 && say "Installer on the stick:  $SRC" || say "Installer on the stick:  NOT FOUND"
      find_source "$PKG" 0 && say "First-start package:     $SRC" || say "First-start package:     NOT FOUND"
      say "Tool for --finish here:  $(can_unpack || echo NONE)"
      say "Check only: nothing was changed."; exit 0
    fi
    say "EVERYTHING on it will be erased in 30 seconds. Press Ctrl-C now to stop."
    i=30; while [ $i -gt 0 ]; do printf '\r  %2d ' $i; sleep 1; i=$((i - 1)); done; echo
    diskutil eraseDisk APFS "$NAME" GPT "$DISK" || stop "the disk could not be erased"
    [ -d "$TARGET" ] || stop "\"$NAME\" did not appear after erasing"
    mkdir -p "$TARGET/.g713pv" && touch "$TARGET/.g713pv/erased" || stop "cannot write to \"$NAME\""
  fi
  [ $check = 0 ] || { say "Check only: nothing was changed."; exit 0; }
  disk_of_target

  if [ ! -f "$TARGET/.g713pv/efi.ok" ]; then
    say "Putting the boot files on the SSD..."
    esp=/tmp/g713pv-esp; mkdir -p "$esp"
    diskutil mount -mountPoint "$esp" "${DISK}s1" >/dev/null || stop "the SSD's startup partition could not be opened"
    cp -R "$HERE/EFI" "$esp/" && cmp -s "$HERE/EFI/OC/config.plist" "$esp/EFI/OC/config.plist" || stop "the boot files could not be copied"
    sync; diskutil unmount "$esp" >/dev/null
    touch "$TARGET/.g713pv/efi.ok"
  fi

  copy_small
  copy_big "$DMG" "$want_dmg"
  copy_big "$PKG" "$want_pkg"
  say "OK: the installer and the first-start package on the SSD are identical to the ones on your Mac."

  if [ $DROPS -gt 0 ]; then
    # The installer's own system runs from the stick. Once the stick has dropped, Apple's installer started in this
    # session shows a black screen and never finishes (seen on this laptop).
    stop "the stick dropped $DROPS time(s) during the copy. Everything is copied, but this session can no longer be trusted: restart the laptop, start the installer from the stick again and run this command again. It goes straight to the install."
  fi

  echo; say "Starting Apple's installer. The laptop restarts by itself several times; leave the stick in."
  say "It ends at the login window, about 40 minutes from now."
  "$TARGET/$APP/Contents/Resources/startosinstall" --volume "$TARGET" --agreetolicense --installpackage "$TARGET/$PKG" && exit 0
  echo; say "Apple's installer did not start with the first-start package. Starting it without the package."
  say "When macOS is installed, the laptop ends at a black screen (there is no account yet). Then start from the"
  say "stick again, open Utilities > Terminal and run:  sh $HERE/install.sh --finish"
  "$TARGET/$APP/Contents/Resources/startosinstall" --volume "$TARGET" --agreetolicense || stop "Apple's installer did not start."
}

main "$@"; exit
