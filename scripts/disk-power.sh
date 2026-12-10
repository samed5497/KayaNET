#!/usr/bin/env bash
# /library diskini güvenle kapatır (park) ya da yeniden açar. Düşük voltajda diskin bozulmaması için.
# Safely parks (powers down) or re-enables the /library disk, so a weak power supply cannot corrupt it.
#
# Kullanım / usage (sudo):  disk-power.sh off | on | status | boot
#   off     servisleri durdur, indirmeleri bitir, /library'yi ayır, diski durdur (dönmeyi keser)
#           stop services and downloads, unmount /library, stop the disk (spins it down)
#   on      diski yeniden tanıt, /library'yi bağla, servisleri başlat; 10 dk otomatik korumayı bekletir
#           re-attach the disk, mount /library, start services; pauses auto-protection for 10 minutes
#   boot    açılışta: "kapalı" bayrağı varsa diski yine kapat / at boot: park again if the flag is set
set -uo pipefail

LIB=/library
STATE_DIR=/etc/kayanet
FLAG=$STATE_DIR/disk-parked          # kalıcı: yeniden başlatmada da kapalı kal / persistent
BUSID_FILE=$STATE_DIR/disk-usb-busid
RUN=/run/kayanet; mkdir -p "$RUN" "$STATE_DIR"
PAUSE=$RUN/guard-pause-until
REPO="$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)"
FALLBACK_SRC="${FALLBACK_SRC:-$REPO/www/home/disk-kapali.html}"
# Durdurma sırası / stop order (başlatma tersine / start in reverse)
SERVICES="kayanet-ask kayanet-llm kayanet-translate php8.4-fpm mariadb kiwix-serve calibre-web transmission-daemon mongodb"
log(){ echo "[$(date +%T)] $*"; logger -t kayanet-disk-power "$*" 2>/dev/null || true; }
die(){ log "HATA / ERROR: $*"; exit 1; }
[ "$EUID" -eq 0 ] || die "sudo ile çalıştır / run with sudo"
ismounted(){ mountpoint -q "$LIB"; }

write_fallback(){
  # Disk ayrıkken nginx'in göstereceği sayfa: bağlama noktasının altına (SD) yazılır, disk bağlanınca gizlenir.
  # The page nginx serves while the disk is parked: written under the mount point (on the SD), hidden once mounted.
  ismounted && return 0
  [ -r "$FALLBACK_SRC" ] || return 0
  mkdir -p "$LIB/www/html/home"
  cp "$FALLBACK_SRC" "$LIB/www/html/index.html"
  cp "$FALLBACK_SRC" "$LIB/www/html/home/index.html"
}

cmd_off(){
  ismounted || { log "disk zaten kapalı / already parked"; touch "$FLAG"; write_fallback; return 0; }
  src=$(findmnt -no SOURCE "$LIB"); base=$(lsblk -no PKNAME "$src" | head -1)
  [ -n "$base" ] || die "disk bulunamadı / disk not found"
  # USB yolunu kaydet (yeniden açmak için) / remember the USB bus id (to re-attach)
  p=$(readlink -f "/sys/block/$base/device"); while [ "$p" != / ] && [ ! -e "$p/idVendor" ]; do p=$(dirname "$p"); done
  [ -e "$p/idVendor" ] && basename "$p" > "$BUSID_FILE"
  log "kapatılıyor / parking $src"
  pkill -TERM -f download-content.sh 2>/dev/null; pkill -TERM wget 2>/dev/null
  active=""
  for s in $SERVICES; do systemctl is-active --quiet "$s" && { active="$s $active"; systemctl stop "$s"; }; done
  sleep 2; sync
  # Diskteki takas dosyası /library'yi meşgul eder; önce bırak (içeriği SD'deki takasa/RAM'e döner)
  # The swap file on the disk keeps /library busy; release it first (its pages move to the SD swap/RAM)
  # /library altındaki "bind" bağlarını önce ayır / release the bind mounts of /library/data first
  BINDS=$(awk '$4 ~ /bind/ && $1 ~ /^\/library\// {print $2}' /etc/fstab | tac)
  for b in $BINDS; do mountpoint -q "$b" && umount "$b"; done
  swapoff "$LIB/swapfile" 2>/dev/null || { for b in $(echo "$BINDS" | tac); do mount "$b"; done; for s in $active; do systemctl start "$s"; done; die "takas boşaltılamadı (RAM yetersiz?) / swapoff failed"; }
  if ! umount "$LIB" 2>/dev/null; then
    sleep 3; umount "$LIB" 2>/dev/null || {
      log "bağlantı kesilemedi, kullanan: $(fuser -vm "$LIB" 2>&1 | tail -n +2 | head -3 | tr '\n' ';')"
      [ -f "$LIB/swapfile" ] && swapon -p 10 "$LIB/swapfile" 2>/dev/null
      for b in $(echo "$BINDS" | tac); do mount "$b"; done
      for s in $active; do systemctl start "$s"; done; die "/library meşgul / busy"; }
  fi
  touch "$FLAG"
  echo 1 > "/sys/block/$base/device/delete" 2>/dev/null     # çekirdek diske STOP gönderir, motor durur / kernel sends STOP, motor spins down
  sleep 1
  write_fallback
  log "disk kapalı / parked. Açmak için / to re-enable: disk-power.sh on"
}

cmd_on(){
  ismounted && { log "disk zaten açık / already on"; rm -f "$FLAG"; return 0; }
  uuid=$(awk '$2=="/library"{print $1}' /etc/fstab | sed 's/^UUID=//')
  [ -n "$uuid" ] || die "fstab'da /library yok / no /library in fstab"
  if [ ! -e "/dev/disk/by-uuid/$uuid" ]; then
    busid=$(cat "$BUSID_FILE" 2>/dev/null)
    [ -n "$busid" ] || die "USB kimliği kayıtlı değil; diski çıkarıp tak / no saved USB id: replug the disk"
    log "disk yeniden tanıtılıyor / re-attaching $busid"
    echo "$busid" > /sys/bus/usb/drivers/usb/unbind 2>/dev/null; sleep 2; echo "$busid" > /sys/bus/usb/drivers/usb/bind 2>/dev/null
    for _ in $(seq 1 45); do [ -e "/dev/disk/by-uuid/$uuid" ] && break; sleep 1; done
    [ -e "/dev/disk/by-uuid/$uuid" ] || die "disk 45 sn içinde görünmedi / disk did not appear in 45 s"
  fi
  mount "$LIB" || die "mount başarısız / mount failed"
  for b in $(awk '$4 ~ /bind/ && $1 ~ /^\/library\// {print $2}' /etc/fstab); do mountpoint -q "$b" || mount "$b"; done
  rm -f "$FLAG"
  [ -f "$LIB/swapfile" ] && swapon -p 10 "$LIB/swapfile" 2>/dev/null
  echo $(( $(date +%s) + 600 )) > "$PAUSE"
  for s in $(echo $SERVICES | tr ' ' '\n' | tac); do systemctl start "$s" 2>/dev/null || true; done
  systemctl restart has-stats 2>/dev/null || true
  log "disk açık / on. Otomatik koruma 10 dk beklemede / auto-protection paused 10 min"
}

cmd_status(){
  if ismounted; then s=on; else s=parked; fi
  uv=$(( $(vcgencmd get_throttled 2>/dev/null | cut -d= -f2 || echo 0) & 1 ))
  echo "{\"disk\":\"$s\",\"flag\":$([ -e "$FLAG" ] && echo true || echo false),\"undervoltage\":$uv}"
}

case "${1:-}" in
  off) cmd_off ;;
  on) cmd_on ;;
  status) cmd_status ;;
  boot) if [ -e "$FLAG" ]; then log "bayrak var, disk kapatılıyor / flag set, parking at boot"; sleep 15; cmd_off; fi ;;
  *) sed -n 2,11p "$0"; exit 1 ;;
esac
