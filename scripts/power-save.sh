#!/usr/bin/env bash
# Güç tasarruf modu / power-save mode:  power-save.sh on|off|status|boot
# on : işlemci en çok 600 MHz + powersave, HDMI/LED/Bluetooth kapalı, ağır yapay zekâ servisleri durur,
#      disk boşta 10 dk sonra uyur. Cihaz, ana sayfa ve içerikler çalışmaya devam eder.
# off: eski ayarlar geri gelir. Durum /etc/kayanet/powersave dosyasında (açılışta yeniden uygulanır).
# on : CPU capped at 600 MHz + powersave governor, HDMI/LEDs/Bluetooth off, heavy AI services stopped,
#      disk spins down after 10 min idle. The device, home page and content keep working.
set -u
STATE=/etc/kayanet/powersave
SAVED=/etc/kayanet/powersave.saved
CPU=/sys/devices/system/cpu/cpu0/cpufreq
SERVICES="kayanet-llm kayanet-translate"
cur() { grep -qx on "$STATE" 2>/dev/null && echo on || echo off; }
leds() { for l in /sys/class/leds/*; do [ -w "$l/brightness" ] && echo "$1" > "$l/brightness" 2>/dev/null; done; }
spindown() { # $1 = saniye / seconds, 0 = kapalı/off
  local d; d=$(findmnt -n -o SOURCE /library 2>/dev/null | sed 's/[0-9]*$//')
  [ -n "$d" ] && command -v hdparm >/dev/null && hdparm -S "$1" "$d" >/dev/null 2>&1 || true
}
apply_on() {
  mkdir -p /etc/kayanet
  [ -f "$SAVED" ] || { echo "GOV=$(cat $CPU/scaling_governor)"; echo "MAX=$(cat $CPU/scaling_max_freq)"; } > "$SAVED"
  echo powersave > $CPU/scaling_governor 2>/dev/null
  echo 600000 > $CPU/scaling_max_freq 2>/dev/null
  vcgencmd display_power 0 >/dev/null 2>&1
  leds 0
  command -v rfkill >/dev/null && rfkill block bluetooth 2>/dev/null
  for s in $SERVICES; do systemctl stop "$s" 2>/dev/null; done
  spindown 120
}
apply_off() {
  . "$SAVED" 2>/dev/null
  echo "${GOV:-ondemand}" > $CPU/scaling_governor 2>/dev/null
  echo "${MAX:-$(cat $CPU/cpuinfo_max_freq)}" > $CPU/scaling_max_freq 2>/dev/null
  vcgencmd display_power 1 >/dev/null 2>&1
  [ -w /sys/class/leds/ACT/brightness ] && echo 1 > /sys/class/leds/ACT/brightness
  [ -w /sys/class/leds/PWR/brightness ] && echo 1 > /sys/class/leds/PWR/brightness
  command -v rfkill >/dev/null && rfkill unblock bluetooth 2>/dev/null
  mountpoint -q /library && for s in $SERVICES; do systemctl start "$s" 2>/dev/null; done
  spindown 0
  rm -f "$SAVED"
}
case "${1:-status}" in
  on)  apply_on;  echo on > "$STATE"; echo "güç tasarrufu açık / power-save on" ;;
  off) apply_off; echo off > "$STATE"; echo "güç tasarrufu kapalı / power-save off" ;;
  boot) [ "$(cur)" = on ] && apply_on; true ;;
  status) echo "{\"on\":$([ "$(cur)" = on ] && echo true || echo false),\"mhz\":$(( $(cat $CPU/scaling_cur_freq) / 1000 )),\"governor\":\"$(cat $CPU/scaling_governor)\"}" ;;
  *) echo "kullanım / usage: $0 on|off|status|boot" >&2; exit 2 ;;
esac
