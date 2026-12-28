#!/bin/bash
# Installs macOS on the ASUS ROG Strix G713PV's internal SSD, from the stick make-stick.sh wrote.
#
# Start the laptop from the stick, wait for the macOS installer, open Utilities > Terminal and run:
#     sh /Volumes/G713PV/install.sh
#
# It ERASES the laptop's internal SSD (after showing it and counting down), copies the installer and the first-start
# package to it, puts the boot files on it and starts Apple's installer. Everything after that runs by itself.
#
#     sh /Volumes/G713PV/install.sh --check     shows what it would do and changes nothing on the SSD. If macOS is
#                                               installed there, it also shows what that installation recorded and
#                                               copies the records to the stick (folder "records")
#
# If the laptop then stays at a black screen with a cursor for more than 15 minutes, start it from the stick and run
# the same command again: it sees that macOS is installed, shows what the first start recorded, and puts the
# first-start files in place itself if Apple's installer did not.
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
SEED=first-start.tar
OWNER=${TEST_OWNER:-0:0}             # changed only by the tests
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

# ---- the rescue: the first-start files, placed by hand -----------------------------------------------------------------
# Apple's installer is given first-start.pkg and installs it at the first start of the installed macOS. If that did not
# happen, first-start.tar holds the same files laid out as they must lie on the SSD: /Library/G713PV and a launch
# daemon that runs first-start.sh. launchd runs a daemon only if root owns its file, hence the check.
owner() { ls -ln "$1" 2>/dev/null | awk '{print $3; exit}'; }
seed() {   # the volume's root
  local d="$1/Library/LaunchDaemons/org.g713pv.first-start.plist" g="$1/Library/G713PV"
  tar -xpf "$TARGET/$SEED" -C "$1" || stop "the first-start files could not be unpacked"
  [ -f "$g/first-start.sh" ] && [ -f "$d" ] || stop "the first-start files did not unpack as expected"
  chown -R "$OWNER" "$g" "$d" 2>/dev/null
  if [ "$(owner "$d")" != "${OWNER%%:*}" ]; then   # a volume that ignores ownership
    diskutil enableOwnership "$1" >/dev/null 2>&1; chown -R "$OWNER" "$g" "$d"
    [ "$(owner "$d")" = "${OWNER%%:*}" ] || stop "the first-start files cannot be given to root on \"${1##*/}\""
  fi
  chmod 644 "$d"; chmod 600 "$g/user.plist" 2>/dev/null
  sync
}

# What an installation already on the SSD recorded: Apple's installer about the first-start package, and the first
# start itself. Changes nothing on the SSD; the records are also copied to the stick, to be read on another computer.
# Sized for the installer's 30-line Terminal: the last lines are the ones that say where it stopped.
last() { awk -v n="$2" '{a[NR] = $0} END {for (i = NR - n + 1; i <= NR; i++) if (i > 0) print "    " substr(a[i], 1, 232)}' "$1"; }
show_record() {   # the data volume
  local g="$1/Library/G713PV" d="$1/Library/LaunchDaemons/org.g713pv.first-start.plist" log="$1/private/var/log/install.log"
  say "macOS on the SSD. Top of its data volume: $(ls -A "$1" | tr '\n' ' ')"
  say "Accounts: $(ls "$1/private/var/db/dslocal/nodes/Default/users" 2>/dev/null | grep -v '^_' | tr '\n' ' '); setup screens: $([ -f "$1/private/var/db/.AppleSetupDone" ] && echo "marked done" || echo "still to come")"
  if [ -f "$log" ]; then
    say "Apple's installer about the first-start package (install.log, $(size "$log") bytes):"
    grep -E 'first-start|g713pv|boot-install' "$log" > /tmp/g713pv-lines 2>/dev/null
    if [ -s /tmp/g713pv-lines ]; then awk '{print substr($0, 12)}' /tmp/g713pv-lines > /tmp/g713pv-short; last /tmp/g713pv-short 4
    else say "    nothing: the package is not mentioned in it."; fi
  else say "No install.log on it."; fi
  if [ -f "$g/first-start.sh" ]; then
    say "The first-start files are on the SSD: $(ls "$g" | tr '\n' ' ')"
    if [ -f "$d" ]; then say "Its launch daemon: $(ls -ln "$d" | awk '{print $1, $3 ":" $4}')"
    else say "Its launch daemon is gone (it is removed when the first start has finished)."; fi
    if [ -f "$g/first-start.log" ]; then
      say "What the first start recorded:"; last "$g/first-start.log" 8
      [ ! -f "$g/driver-setup.log" ] || { say "The driver setup's last lines:"; last "$g/driver-setup.log" 3; }
    else say "The first start has recorded nothing: it has not run."; fi
  else say "The first-start files are NOT on the SSD."; fi
  mkdir -p "$HERE/records" 2>/dev/null && cp "$log" "$g/first-start.log" "$g/driver-setup.log" "$HERE/records/" 2>/dev/null
  sync; [ -z "$(ls "$HERE/records" 2>/dev/null)" ] || say "Copied to the stick, folder records: $(ls "$HERE/records" | tr '\n' ' ')"
}

boot_files() {   # the stick's boot files, onto the startup partition of DISK
  local esp=/tmp/g713pv-esp i
  say "Putting the boot files on the SSD..."
  mkdir -p "$esp"
  diskutil mount -mountPoint "$esp" "${DISK}s1" >/dev/null || stop "the SSD's startup partition could not be opened"
  # the installer's system has no cmp (found on the laptop: "cmp: command not found"); md5 it has
  cp -R "$HERE/EFI" "$esp/" && i=$(md5 -q "$HERE/EFI/OC/config.plist") && [ -n "$i" ] && [ "$i" = "$(md5 -q "$esp/EFI/OC/config.plist")" ] \
    || stop "the boot files could not be copied"
  sync; diskutil unmount "$esp" >/dev/null
}

# A macOS on the SSD that was never set up is this stick's to finish only if it is the stick's version (the boot files
# are made for one). A stick without the version file is an older one and finishes what it finds.
same_version() {
  local want have f="$VOLS/$NAME/System/Library/CoreServices/SystemVersion.plist"
  want=$(cat "$HERE/answers/macos-version" 2>/dev/null) || return 0
  [ -f "$f" ] || diskutil mount "$NAME" >/dev/null 2>&1
  have=$(sed -n '/ProductVersion/{n;s/.*<string>\(.*\)<\/string>.*/\1/p;}' "$f" 2>/dev/null)
  # only a version that was read and differs may lead to erasing
  [ -n "$have" ] || stop "the version of the macOS on the SSD could not be read. Nothing was changed."
  [ "$want" = "$have" ]
}

# The second run, on an installed system: shows what the first start recorded; if the first-start files are not there,
# puts this stick's boot files and the first-start files on the installed system, and they run at its next start.
finish() {
  local want data="$VOLS/$NAME - Data"
  show_record "$data"
  [ ! -f "$data/Library/G713PV/first-start.sh" ] || exit 0
  say "Apple's installer did not install the first-start package; putting its files on the SSD."
  want=$(tr -d ' \r\n' < "$HERE/answers/first-start.md5" 2>/dev/null)
  echo "$want" | grep -Eq '^[0-9a-f]{32}$' || stop "the stick's checksums are missing. Make it again with make-stick.sh."
  TARGET=$data; mkdir -p "$TARGET/.g713pv" || stop "cannot write to \"$NAME - Data\""
  disk_of_target; boot_files            # the first start has not run, so nothing has changed them yet
  # the copy made before the install is normally still there, at the top of the data volume
  if [ "$(md5 -q "$TARGET/$SEED" 2>/dev/null)" != "$want" ]; then rm -f "$TARGET/.g713pv/$SEED" "$TARGET/.g713pv/$SEED.ok"; copy_big "$SEED" "$want"; fi
  seed "$data"
  say "OK: the first-start files are on the SSD. Now hold the power button until the laptop is off, pull the stick"
  say "and switch on. The first start creates the account, installs the NVIDIA driver and restarts once more."
}

main() {
  local check=0 want_dmg want_pkg i id data
  case "${1:-}" in
    '') ;;
    --check) check=1;;
    *) stop "\"$1\" is not an option of this script. Nothing was changed. Run it without an option to install, or with --check to see what it would do.";;
  esac
  TARGET="$VOLS/$NAME"
  [ -f "$HERE/answers/licence-agreed" ] || stop "this stick was made without agreeing to Apple's licence. Make it again with make-stick.sh."
  want_dmg=$(tr -d ' \r\n' < "$HERE/answers/installer.md5" 2>/dev/null); want_pkg=$(tr -d ' \r\n' < "$HERE/answers/first-start-pkg.md5" 2>/dev/null)
  echo "$want_dmg$want_pkg" | grep -Eq '^[0-9a-f]{64}$' || stop "the stick's checksums are missing. Make it again with make-stick.sh."
  # Which stick this is. An install begun from this very stick is carried on after a restart; one begun from another
  # (an older stick, an older script) is not: the SSD is erased again and the install starts clean.
  id=$(cat "$HERE/install.sh" "$HERE"/answers/* 2>/dev/null | md5 -q)
  [ -n "$id" ] || stop "this stick's files could not be read"

  # The second run. Apple's installer has finished: the SSD has a data volume, and either this stick's marker is on it
  # (the installer moves everything else that was on the SSD into "Previous Content", but a dot-folder stays;
  # first-start.sh removes the marker when it has finished, so a later run of this stick installs afresh), or the macOS
  # on it has never been set up: no account, its setup screens still to come. That one is finished, not installed again.
  data="$VOLS/$NAME - Data"
  [ -d "$data" ] || diskutil mount "$NAME - Data" >/dev/null 2>&1
  if [ -d "$data/Library/LaunchDaemons" ] && { [ "$(cat "$data/.g713pv/erased" 2>/dev/null)" = "$id" ] \
       || { [ ! -f "$data/private/var/db/.AppleSetupDone" ] && same_version; }; }; then
    say "macOS is installed on the SSD, but its first start has not finished. It is not erased or installed again."
    [ $check = 0 ] || { show_record "$data"; say "Check only: nothing was changed on the SSD."; exit 0; }
    finish; exit 0
  fi

  if [ "$(cat "$TARGET/.g713pv/erased" 2>/dev/null)" = "$id" ]; then
    say "Going on with the install started earlier on \"$NAME\" (it is not erased again)."
  else
    choose_disk
    say "The internal disk to ERASE:  $(field "$DISK" 'Device / Media Name'), $(field "$DISK" 'Disk Size' | sed 's/ (.*//'), $DISK"
    diskutil list "$DISK" | sed 's/^/    /'
    if [ $check = 1 ]; then
      find_source "$DMG" 0 && say "Installer on the stick:  $SRC" || say "Installer on the stick:  NOT FOUND"
      find_source "$PKG" 0 && say "First-start package:     $SRC" || say "First-start package:     NOT FOUND"
      if [ -d "$data/Library/LaunchDaemons" ]; then show_record "$data"
      else say "No installed macOS was found on the SSD (no volume \"$NAME - Data\")."; fi
      say "Check only: nothing was changed on the SSD."; exit 0
    fi
    say "EVERYTHING on it will be erased in 30 seconds. Press Ctrl-C now to stop."
    i=30; while [ $i -gt 0 ]; do printf '\r  %2d ' $i; sleep 1; i=$((i - 1)); done; echo
    diskutil eraseDisk APFS "$NAME" GPT "$DISK" || stop "the disk could not be erased"
    [ -d "$TARGET" ] || stop "\"$NAME\" did not appear after erasing"
    mkdir -p "$TARGET/.g713pv" && echo "$id" > "$TARGET/.g713pv/erased" || stop "cannot write to \"$NAME\""
  fi
  [ $check = 0 ] || { say "Check only: nothing was changed."; exit 0; }
  disk_of_target

  [ -f "$TARGET/.g713pv/efi.ok" ] || { boot_files; touch "$TARGET/.g713pv/efi.ok"; }

  copy_small
  copy_big "$DMG" "$want_dmg"
  copy_big "$PKG" "$want_pkg"
  say "OK: the installer and the first-start package on the SSD are identical to the ones on your Mac."

  if [ $DROPS -gt 0 ]; then
    # The installer's own system runs from the stick. Once the stick has dropped, Apple's installer started in this
    # session shows a black screen and never finishes (seen on this laptop).
    stop "the stick dropped $DROPS time(s) during the copy. Everything is copied, but this session can no longer be trusted: restart the laptop, start the installer from the stick again and run this command again. It goes straight to the install."
  fi

  # With the stick in, OpenCore's menu offers the stick's installer first and starts it after every restart (seen on
  # the laptop: the firmware block on macOS's writes keeps Apple's installer from naming the next entry). Without the
  # stick the SSD's entries are the only ones.
  echo; say "Starting Apple's installer. It prepares for a few minutes, then the laptop restarts."
  say ">>> When the screen goes dark for that restart, PULL THE STICK OUT. Everything is on the SSD now."
  say "    The laptop then goes on by itself: several restarts, then a black screen with a cursor for a few minutes"
  say "    (the account and the NVIDIA driver are being set up: do not switch off), and the login window. About 40"
  say "    minutes in all."
  say "    If OpenCore's menu comes up with the stick still in: choose nothing, hold the power button until the"
  say "    laptop is off, pull the stick, switch on. The install carries on from the SSD."
  "$TARGET/$APP/Contents/Resources/startosinstall" --volume "$TARGET" --agreetolicense --installpackage "$TARGET/$PKG" \
    || stop "Apple's installer did not start."
}

main "$@"; exit
