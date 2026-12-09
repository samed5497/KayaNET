#!/usr/bin/env bash
# KayaNET disk yönetimi: yedekle, başka diske taşı, geri yükle.
# KayaNET disk tool: back up, migrate to another disk, restore.
#
# Kullanım / usage (sudo ile / with sudo):
#   kayanet-disk list                       # diskleri ve /library doluluğunu göster / show disks
#   kayanet-disk backup  /dev/sdb [--format] # /library'yi yedek diske kopyala (artımlı) / copy to a backup disk (incremental)
#   kayanet-disk migrate /dev/sdb [--format] # kopyala, sonra yeni diski /library yap / copy, then make the new disk /library
#   kayanet-disk restore /dev/sdb           # yedek diskten /library'ye geri yükle / restore from a backup disk
#   kayanet-disk verify  /dev/sdb           # yedek ile /library farkını göster / diff backup vs /library
# DISK: tüm disk (/dev/sdb) ya da bölüm (/dev/sdb1) ya da bağlı bir klasör yolu olabilir.
#       whole disk, a partition, or an already-mounted directory path.
# --format: disk ext4 değilse ya da boşsa TÜM DİSKİ siler ve ext4 yapar (yalnız bu bayrakla).
#           wipes the WHOLE disk and creates ext4 when it is not ext4 (only with this flag).
set -euo pipefail

LIB=/library
LABEL=kayanetdisk
SERVICES="kiwix-serve calibre-web transmission-daemon kayanet-store kayanet-ask mongodb"
MNT=/mnt/kayanet-target

die(){ echo "HATA / ERROR: $*" >&2; exit 1; }
[ "$EUID" -eq 0 ] || die "sudo ile çalıştır / run with sudo"

cmd="${1:-}"; target="${2:-}"; flag="${3:-}"

stop_services(){ for s in $SERVICES; do systemctl is-active --quiet "$s" && echo "$s" >> /run/kayanet-disk.stopped && systemctl stop "$s"; done; }
start_services(){ [ -f /run/kayanet-disk.stopped ] || return 0; tac /run/kayanet-disk.stopped | while read -r s; do systemctl start "$s" || true; done; rm -f /run/kayanet-disk.stopped; }

list(){ lsblk -o NAME,SIZE,FSTYPE,LABEL,MODEL,TRAN,MOUNTPOINTS; echo; df -h "$LIB"; }

# Hedefi hazırla; $MNT altında bağlı bir ext4 yoluna çevir / prepare target, mounted at $MNT
prepare_target(){
  [ -n "$target" ] || die "hedef disk belirt / give a target"
  if [ -d "$target" ]; then
    DEST="$target"; return
  fi
  [ -b "$target" ] || die "$target bulunamadı / not found"
  local rootsrc; rootsrc=$(findmnt -no SOURCE /)
  local disk; disk=$(lsblk -no PKNAME "$target" 2>/dev/null | head -1)
  [ -n "$disk" ] || disk=$(basename "$target")
  case "$rootsrc" in /dev/"$disk"*) die "$target sistem diski / is the system disk";; esac
  [ "$(findmnt -no SOURCE "$LIB")" = "$target" ] && die "$target zaten /library / is already $LIB"

  # Bağlıysa ayır / unmount any mounts
  for m in $(lsblk -nro MOUNTPOINTS "$target" | grep -v '^$' || true); do umount "$m"; done

  local part="$target" fs; fs=$(lsblk -dno FSTYPE "$target")
  if [ "$(lsblk -dno TYPE "$target")" = "disk" ]; then
    # Tüm disk: tek ext4 bölüm bul ya da (--format ile) oluştur
    part=$(lsblk -nlo NAME,FSTYPE "/dev/$disk" | awk '$2=="ext4"{print "/dev/"$1; exit}')
    if [ -z "$part" ]; then
      [ "$flag" = "--format" ] || die "ext4 bölüm yok; tüm diski silip ext4 yapmak için --format ekle / no ext4 partition; add --format to wipe and create"
      wipefs -a "$target" >/dev/null
      parted -s "$target" mklabel gpt mkpart library ext4 1MiB 100%
      sleep 2; partprobe "$target"; sleep 1
      part=$(lsblk -nlo NAME "$target" | sed -n 2p); part="/dev/$part"
      mkfs.ext4 -F -L "$LABEL" -m 0 "$part" >/dev/null
    fi
  elif [ "$fs" != "ext4" ]; then
    [ "$flag" = "--format" ] || die "$target ext4 değil ($fs); --format ile biçimlendir / not ext4; use --format"
    mkfs.ext4 -F -L "$LABEL" -m 0 "$target" >/dev/null
  fi
  mkdir -p "$MNT"
  mountpoint -q "$MNT" && umount "$MNT"
  mount "$part" "$MNT"
  DEST="$MNT"; PART="$part"
}

cleanup(){ start_services; mountpoint -q "$MNT" 2>/dev/null && umount "$MNT" || true; }
trap cleanup EXIT

do_copy(){  # $1 kaynak, $2 hedef
  mkdir -p "$2"
  # MongoDB tutarlılığı için servisler durdurulur; zim dosyaları devam eden .part dosyalarıyla birlikte kopyalanır.
  rsync -aHAX --info=progress2 --delete "$1"/ "$2"/
}

case "$cmd" in
  list) list ;;
  backup|migrate)
    prepare_target
    used=$(df -B1 --output=used "$LIB" | tail -1); avail=$(df -B1 --output=avail "$DEST" | tail -1)
    [ "$used" -lt "$avail" ] || die "hedefte yer yetmiyor / not enough space on target"
    : > /run/kayanet-disk.stopped
    echo ">> Birinci geçiş (servisler açık) / first pass (services running)"
    rsync -aHAX --info=progress2 --exclude='/dbdata/' --delete "$LIB"/ "$DEST"/ || [ $? -eq 24 ]
    echo ">> Son geçiş (servisler durduruldu) / final pass (services stopped)"
    stop_services
    do_copy "$LIB" "$DEST"
    sync
    if [ "$cmd" = migrate ]; then
      [ -n "${PART:-}" ] || die "migrate için disk/bölüm gerekir, klasör olmaz / migrate needs a block device"
      UUID=$(blkid -s UUID -o value "$PART")
      umount "$MNT"; umount "$LIB"
      cp /etc/fstab "/etc/fstab.bak.$(date +%Y%m%d%H%M%S)"
      sed -i '\#[[:space:]]/library[[:space:]]#d' /etc/fstab
      echo "UUID=$UUID  $LIB  ext4  defaults,noatime,nofail  0  2" >> /etc/fstab
      systemctl daemon-reload; mount "$LIB"
      echo "Tamam / done: $PART artık / is now $LIB (eski disk dokunulmadı / old disk untouched)"
    else
      echo "Yedek tamam / backup done -> $target"
    fi
    ;;
  restore)
    prepare_target
    [ "$(df -B1 --output=used "$DEST" | tail -1)" -lt "$(df -B1 --output=avail "$LIB" | tail -1)" ] || die "/library'de yer yok / not enough space"
    : > /run/kayanet-disk.stopped; stop_services
    do_copy "$DEST" "$LIB"; sync
    echo "Geri yükleme tamam / restore done"
    ;;
  verify)
    prepare_target
    rsync -aHAXn --delete --itemize-changes --exclude='/dbdata/' "$LIB"/ "$DEST"/ | head -50
    echo "(boşsa yedek güncel / empty = backup is current)"
    ;;
  *) sed -n 2,14p "$0"; exit 1 ;;
esac
