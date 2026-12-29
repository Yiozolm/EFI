#!/bin/bash
# Replace macOS Tahoe's default 4K software-decoded Aerial/dynamic wallpaper with a crisp
# static 3200x2000 image (from Apple's own DefaultDesktop.heic) on both desktop and login screen.
#
# Adapted from UniXNU-xiaomipad8pro's tooling/k27/still-wallpaper.sh & account_seed.py.
# On nullarc (no VCN hardware video decode), dynamic Aerial wallpapers burn CPU + GPU + RAM
# bandwidth continuously on the desktop and lock screen.
#
# Fully reversible: backs up existing Index.plist and /private/var/db/Wallpapers before editing.
#
# Usage:
#   sudo bash Tools/power/still-wallpaper.sh --status
#   sudo bash Tools/power/still-wallpaper.sh --dry-run
#   sudo bash Tools/power/still-wallpaper.sh --apply
#   sudo bash Tools/power/still-wallpaper.sh --restore
set -euo pipefail

MODE="${1:---status}"
STATE_DIR="/private/var/db/redmibook-power"
BACKUP_DIR="$STATE_DIR/wallpaper-backup"
ASSET_DIR="/usr/local/share/redmibook-power/wallpaper"
WP_DB="/private/var/db/Wallpapers"
STOCK_HEIC="/System/Library/CoreServices/DefaultDesktop.heic"
PANEL_W=3200
PANEL_H=2000

say() {
  printf 'still-wallpaper: %s\n' "$*"
  logger -t redmibook-still-wallpaper "$*" 2>/dev/null || true
}

require_root() {
  if [[ "$EUID" -ne 0 ]]; then
    echo "still-wallpaper: run with sudo" >&2
    exit 1
  fi
}

is_dynamic_plist() {
  local f="$1"
  [[ -f "$f" ]] || return 1
  grep -a -Eq 'WallpaperAerials|com\.apple\.wallpaper\.choice\.(aerials|sequoia|tahoe|sonoma|dynamic|macintosh)' "$f" ||
    plutil -p "$f" 2>/dev/null | grep -Eq 'WallpaperAerials|com\.apple\.wallpaper\.choice\.(aerials|sequoia|tahoe|sonoma|dynamic|macintosh)|"Provider" => "default"'
}

iter_local_users() {
  local f uid gid guid home
  for f in /private/var/db/dslocal/nodes/Default/users/*.plist; do
    [[ -f "$f" ]] || continue
    uid=$(plutil -extract uid.0 raw -o - "$f" 2>/dev/null) || continue
    [[ "$uid" =~ ^[0-9]+$ && "$uid" -ge 501 ]] || continue
    guid=$(plutil -extract generateduid.0 raw -o - "$f" 2>/dev/null) || continue
    [[ "$guid" =~ ^[0-9A-Fa-f]{8}-([0-9A-Fa-f]{4}-){3}[0-9A-Fa-f]{12}$ ]] || continue
    gid=$(plutil -extract gid.0 raw -o - "$f" 2>/dev/null) || gid=20
    home=$(plutil -extract home.0 raw -o - "$f" 2>/dev/null) || continue
    [[ -d "$home/Library" ]] || continue
    printf '%s\t%s\t%s\t%s\n' "$uid" "$gid" "$(printf '%s' "$guid" | tr 'a-f' 'A-F')" "$home"
  done
}

build_assets() {
  install -d -o root -g wheel -m 755 "$ASSET_DIR"
  local png="$ASSET_DIR/still.png"
  local img_url="file://$ASSET_DIR/still.png"

  if [[ -f "$STOCK_HEIC" ]]; then
    local tmp="$ASSET_DIR/.still.$$.png"
    rm -f "$tmp"
    if sips -s format png --resampleHeight "$PANEL_H" "$STOCK_HEIC" --out "$tmp" >/dev/null 2>&1 &&
       sips -c "$PANEL_H" "$PANEL_W" "$tmp" >/dev/null 2>&1 && [[ -s "$tmp" ]]; then
      mv -f "$tmp" "$png"
      chmod 644 "$png"
      chown root:wheel "$png"
      img_url="file:///System/Library/CoreServices/DefaultDesktop.heic"
      say "generated ${PANEL_W}x${PANEL_H} static PNG from $STOCK_HEIC"
    else
      rm -f "$tmp"
    fi
  fi

  python3 -I - "$ASSET_DIR" "$img_url" "$PANEL_W" "$PANEL_H" <<'PY'
import datetime, os, plistlib, struct, sys, zlib
from urllib.parse import quote

out_dir, img_url, w, h = sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4])
png_path = os.path.join(out_dir, "still.png")

if not os.path.isfile(png_path) or os.path.getsize(png_path) == 0:
    # Fallback: dark slate solid PNG matching native 3200x2000 panel
    row = b"\x00" + bytes((0x1E, 0x22, 0x2A)) * w
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF)
    png = (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0))
        + chunk(b"IDAT", zlib.compress(row * h, 6))
        + chunk(b"IEND", b"")
    )
    with open(png_path, "wb") as f:
        f.write(png)
    os.chmod(png_path, 0o644)
    img_url = "file://" + quote(png_path)

bplist = lambda v: plistlib.dumps(v, fmt=plistlib.FMT_BINARY, sort_keys=True)
when = datetime.datetime(2026, 11, 21, 0, 0, 0)
choice = {
    "Configuration": bplist({"type": "imageFile", "url": {"relative": img_url}}),
    "Files": [{"relative": img_url}],
    "Provider": "com.apple.wallpaper.choice.image",
}
linked = {
    "Linked": {
        "Content": {"Choices": [choice], "EncodedOptionValues": "$null", "Shuffle": "$null"},
        "LastSet": when,
        "LastUse": when,
    },
    "Type": "linked",
}
meta = bplist({
    "Content": {
        "Choices": [choice],
        "OptionValues": "$null",
        "Shuffle": "$null",
        "UseAsDesktopWallpaperAndScreenSaverWallpaper": False,
    }
})
index = bplist({
    "AllSpacesAndDisplays": linked,
    "Displays": {},
    "Spaces": {},
    "SystemDefault": linked,
})
for name, blob in (("Metadata.plist", meta), ("Index.plist", index)):
    p = os.path.join(out_dir, name)
    with open(p, "wb") as f:
        f.write(blob)
    os.chmod(p, 0o644)
PY
}

reload_wallpaper_agent() {
  local uid="$1"
  launchctl kickstart -k "gui/$uid/com.apple.wallpaper.agent" >/dev/null 2>&1 || true
  pkill -TERM -u "$uid" -x WallpaperAgent >/dev/null 2>&1 || true
  pkill -TERM -u "$uid" -x WallpaperVideoExtension >/dev/null 2>&1 || true
}

cmd_status() {
  if [[ "$EUID" -ne 0 ]]; then
    local idx="${HOME:-}/Library/Application Support/com.apple.wallpaper/Store/Index.plist"
    local state="missing (macOS default dynamic)"
    if [[ -f "$idx" ]]; then
      is_dynamic_plist "$idx" && state="DYNAMIC/AERIAL (software-decoded!)" || state="static image"
    fi
    printf 'user=%s store=%s (run with sudo to inspect /private/var/db/Wallpapers)\n' "${USER:-unknown}" "$state"
    return 0
  fi
  local uid gid guid home idx state
  while IFS=$'\t' read -r uid gid guid home; do
    idx="$home/Library/Application Support/com.apple.wallpaper/Store/Index.plist"
    if [[ ! -f "$idx" ]]; then
      state="missing (macOS default dynamic)"
    elif is_dynamic_plist "$idx"; then
      state="DYNAMIC/AERIAL (software-decoded!)"
    else
      state="static image"
    fi
    printf 'uid=%s store=%s login_meta=%s\n' "$uid" "$state" \
      "$([[ -f "$WP_DB/$guid/Metadata.plist" ]] && (is_dynamic_plist "$WP_DB/$guid/Metadata.plist" && echo dynamic || echo static) || echo missing)"
  done < <(iter_local_users)
  if [[ -d "$BACKUP_DIR" ]]; then
    printf 'backup=%s (present)\n' "$BACKUP_DIR"
  else
    printf 'backup=none\n'
  fi
}

cmd_apply() {
  local dry="$1"
  require_root
  if [[ "$dry" -eq 0 ]]; then
    install -d -o root -g wheel -m 700 "$STATE_DIR" "$BACKUP_DIR"
    build_assets
    install -d -o root -g wheel -m 755 "$WP_DB"
  fi

  local sys_guid
  for sys_guid in FFFFEEEE-DDDD-CCCC-BBBB-AAAA00000000 FFFFEEEE-DDDD-CCCC-BBBB-AAAA0000005C; do
    if [[ "$dry" -eq 1 ]]; then
      say "[dry-run] would write static login wallpaper for $sys_guid"
    else
      if [[ -d "$WP_DB/$sys_guid" && ! -d "$BACKUP_DIR/db-$sys_guid" ]]; then
        cp -a "$WP_DB/$sys_guid" "$BACKUP_DIR/db-$sys_guid"
      fi
      install -d -o root -g wheel -m 755 "$WP_DB/$sys_guid"
      install -o root -g wheel -m 644 "$ASSET_DIR/still.png" "$WP_DB/$sys_guid/Wallpaper.png"
      install -o root -g wheel -m 644 "$ASSET_DIR/Metadata.plist" "$WP_DB/$sys_guid/Metadata.plist"
    fi
  done

  local uid gid guid home store_dir idx
  while IFS=$'\t' read -r uid gid guid home; do
    store_dir="$home/Library/Application Support/com.apple.wallpaper/Store"
    idx="$store_dir/Index.plist"
    if [[ "$dry" -eq 1 ]]; then
      say "[dry-run] uid $uid: would back up and write static wallpaper to $idx and $WP_DB/$guid"
      continue
    fi
    if [[ -f "$idx" && ! -f "$BACKUP_DIR/store-$uid.Index.plist" ]]; then
      cp -p "$idx" "$BACKUP_DIR/store-$uid.Index.plist"
      printf '%s\n' "$idx" > "$BACKUP_DIR/store-$uid.path"
      printf '%s:%s\n' "$uid" "$gid" > "$BACKUP_DIR/store-$uid.owner"
    fi
    if [[ -d "$WP_DB/$guid" && ! -d "$BACKUP_DIR/db-$guid" ]]; then
      cp -a "$WP_DB/$guid" "$BACKUP_DIR/db-$guid"
    fi
    install -d -o root -g wheel -m 755 "$WP_DB/$guid"
    install -o root -g wheel -m 644 "$ASSET_DIR/still.png" "$WP_DB/$guid/Wallpaper.png"
    install -o root -g wheel -m 644 "$ASSET_DIR/Metadata.plist" "$WP_DB/$guid/Metadata.plist"

    install -d -o "$uid" -g "$gid" -m 755 "$home/Library/Application Support/com.apple.wallpaper" "$store_dir"
    install -o "$uid" -g "$gid" -m 644 "$ASSET_DIR/Index.plist" "$idx"
    reload_wallpaper_agent "$uid"
    say "uid $uid: static wallpaper applied and WallpaperAgent reloaded"
  done < <(iter_local_users)
}

cmd_restore() {
  require_root
  if [[ ! -d "$BACKUP_DIR" ]]; then
    say "no backup directory at $BACKUP_DIR; nothing to restore"
    exit 0
  fi
  local p uid dst owner
  for p in "$BACKUP_DIR"/store-*.Index.plist; do
    [[ -f "$p" ]] || continue
    uid="${p##*/store-}"; uid="${uid%.Index.plist}"
    dst=$(cat "$BACKUP_DIR/store-$uid.path" 2>/dev/null || true)
    owner=$(cat "$BACKUP_DIR/store-$uid.owner" 2>/dev/null || echo "$uid:20")
    if [[ -n "$dst" ]]; then
      cp -p "$p" "$dst"
      chown "$owner" "$dst"
      chmod 644 "$dst"
      reload_wallpaper_agent "$uid"
      say "uid $uid: restored original wallpaper store ($dst)"
    fi
  done
  local d guid
  for d in "$BACKUP_DIR"/db-*; do
    [[ -d "$d" ]] || continue
    guid="${d##*/db-}"
    rm -rf "$WP_DB/$guid"
    cp -a "$d" "$WP_DB/$guid"
    say "restored login wallpaper db for $guid"
  done
  rm -rf "$BACKUP_DIR"
  say "restore complete"
}

case "$MODE" in
  --status)  cmd_status ;;
  --dry-run) cmd_apply 1 ;;
  --apply)   cmd_apply 0 ;;
  --restore) cmd_restore ;;
  *)
    echo "Usage: still-wallpaper.sh --status | --dry-run | --apply | --restore" >&2
    exit 2
    ;;
esac
