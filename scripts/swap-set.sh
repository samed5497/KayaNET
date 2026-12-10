#!/usr/bin/env bash
# Sanal bellek (takas) boyutlarını ayarlar: SD kart takası (hızlı, öncelikli) ve disk takası (yavaş, taşma payı).
# Sets virtual-memory (swap) sizes: SD-card swap (faster, used first) and disk swap (slower, overflow).
# Kullanım / usage (sudo):  swap-set.sh <sd_mb> <disk_mb>     0 = kapat / disabled      swap-set.sh status
#   sd_mb   0 ya da 256-8192   (/var/swap, kalıcı: /etc/rpi/swap.conf.d/95-kayanet-swap.conf)
#   disk_mb 0 ya da 512-65536  (/library/swapfile, kalıcı: /etc/fstab)
set -uo pipefail
[ "$EUID" -eq 0 ] || { echo "sudo ile çalıştır / run with sudo" >&2; exit 1; }
SD=/var/swap; DISK=/library/swapfile; CONFD=/etc/rpi/swap.conf.d; CONF=$CONFD/95-kayanet-swap.conf
die(){ echo "HATA / ERROR: $*" >&2; exit 1; }

status(){
  mem=$(awk '/^MemTotal/{print int($2/1024)}' /proc/meminfo)
  sd=$(grep -E "^FixedSizeMiB" "$CONF" 2>/dev/null | cut -d= -f2); [ -n "$sd" ] || sd=$(grep -hE "^FixedSizeMiB" $CONFD/*.conf 2>/dev/null | tail -1 | cut -d= -f2)
  dk=0; [ -f "$DISK" ] && dk=$(( $(stat -c %s "$DISK") / 1048576 ))
  free_sd=$(df -BM --output=avail / | tail -1 | tr -dc 0-9)
  free_dk=0; mountpoint -q /library && free_dk=$(df -BM --output=avail /library | tail -1 | tr -dc 0-9)
  echo "{\"ram\":$mem,\"sd_mb\":${sd:-0},\"disk_mb\":$dk,\"sd_free_mb\":$free_sd,\"disk_free_mb\":$free_dk,\"disk_mounted\":$(mountpoint -q /library && echo true || echo false)}"
}
[ "${1:-}" = status ] && { status; exit 0; }

sd_mb=${1:-}; dk_mb=${2:-}
[[ "$sd_mb" =~ ^[0-9]+$ && "$dk_mb" =~ ^[0-9]+$ ]] || die "iki sayı ver / give two numbers: <sd_mb> <disk_mb>"
{ [ "$sd_mb" -eq 0 ] || { [ "$sd_mb" -ge 256 ] && [ "$sd_mb" -le 8192 ]; }; } || die "SD takası 0 ya da 256-8192 MB olmalı / SD swap 0 or 256-8192 MB"
{ [ "$dk_mb" -eq 0 ] || { [ "$dk_mb" -ge 512 ] && [ "$dk_mb" -le 65536 ]; }; } || die "disk takası 0 ya da 512-65536 MB olmalı / disk swap 0 or 512-65536 MB"

# Yer kontrolü: SD'de en az 4 GB boş kalsın / keep at least 4 GB free on the SD
cur_sd=0; [ -f "$SD" ] && cur_sd=$(( $(stat -c %s "$SD") / 1048576 ))
avail=$(df -BM --output=avail / | tail -1 | tr -dc 0-9)
[ $(( avail + cur_sd - sd_mb )) -ge 4096 ] || die "SD kartta yer yetmiyor (en az 4 GB boş kalmalı) / not enough free space on the SD (keep 4 GB)"

# Boşaltma güvenli mi? Kullanılan takas, diğer takas+boş RAM'e sığmalı / swapoff must fit into other swap + free RAM
safe_off(){  # $1 = dosya
  used=$(awk -v f="$1" '$1==f{print int($4/1024)}' /proc/swaps); [ -n "$used" ] || return 0
  other=$(awk -v f="$1" '$1!=f && NR>1{s+=($3-$4)} END{print int(s/1024)}' /proc/swaps)
  rf=$(awk '/^MemAvailable/{print int($2/1024)}' /proc/meminfo)
  [ "$used" -lt $(( other + rf - 200 )) ] || die "$1 şu an $used MB dolu, boşaltılırsa RAM yetmez / in use ($used MB), not enough room to release"
  swapoff "$1"
}

# --- SD takası ---
mkdir -p "$CONFD"
if [ "$sd_mb" -eq 0 ]; then
  printf '[Main]\nMechanism=swapfile\n\n[File]\nFixedSizeMiB=0\n' > "$CONF"
  safe_off "$SD"; rm -f "$SD"
else
  printf '[Main]\nMechanism=swapfile\n\n[File]\nFixedSizeMiB=%s\nMaxSizeMiB=%s\n' "$sd_mb" "$sd_mb" > "$CONF"
  if [ "$sd_mb" -ne "$cur_sd" ]; then
    safe_off "$SD"
    rm -f "$SD"; fallocate -l "${sd_mb}M" "$SD" && chmod 600 "$SD" && mkswap "$SD" >/dev/null && swapon -p 100 "$SD" || die "SD takası kurulamadı / SD swap failed"
  fi
fi

# --- Disk takası ---
if mountpoint -q /library; then
  cur_dk=0; [ -f "$DISK" ] && cur_dk=$(( $(stat -c %s "$DISK") / 1048576 ))
  if [ "$dk_mb" -eq 0 ]; then
    safe_off "$DISK"; rm -f "$DISK"; sed -i '\#/library/swapfile#d' /etc/fstab
  elif [ "$dk_mb" -ne "$cur_dk" ]; then
    [ "$(df -BM --output=avail /library | tail -1 | tr -dc 0-9)" -gt $(( dk_mb - cur_dk + 20480 )) ] || die "diskte yer yetmiyor / not enough free space on the disk"
    safe_off "$DISK"
    rm -f "$DISK"; fallocate -l "${dk_mb}M" "$DISK" && chmod 600 "$DISK" && mkswap "$DISK" >/dev/null && swapon -p 10 "$DISK" || die "disk takası kurulamadı / disk swap failed"
    grep -q '/library/swapfile' /etc/fstab || echo "/library/swapfile none swap sw,pri=10,nofail 0 0" >> /etc/fstab
    systemctl daemon-reload
  fi
else
  [ "$dk_mb" -eq 0 ] && sed -i '\#/library/swapfile#d' /etc/fstab
  echo "Not: disk kapalı, disk takası şimdi değiştirilemedi / disk parked, disk swap unchanged" >&2
fi
status
