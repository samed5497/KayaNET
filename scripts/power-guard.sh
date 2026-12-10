#!/usr/bin/env bash
# Düşük voltaj koruması: Pi sürekli "düşük voltaj" bayrağı verirse diski güvenle kapatır (açık ise).
# Under-voltage guard: parks the disk safely when the Pi keeps reporting under-voltage (if enabled).
# Ayar / setting:  /etc/kayanet/power-guard.conf   AUTO=on | off
# Açılışta "kapalı" bayrağı varsa diski yine kapatır. / At boot, parks the disk again if the flag is set.
set -uo pipefail
CONF=/etc/kayanet/power-guard.conf
DP="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)/disk-power.sh"
PAUSE=/run/kayanet/guard-pause-until
mkdir -p /etc/kayanet /run/kayanet
[ -e "$CONF" ] || echo "AUTO=on" > "$CONF"

"$DP" boot || true

bad=0
while :; do
  AUTO=on; . "$CONF" 2>/dev/null || true
  t=$(vcgencmd get_throttled 2>/dev/null | cut -d= -f2)
  if [ -n "$t" ] && [ $(( t & 1 )) -eq 1 ]; then bad=$((bad+1)); else bad=0; fi
  now=$(date +%s); until=$(cat "$PAUSE" 2>/dev/null || echo 0)
  if [ "$AUTO" = on ] && [ "$bad" -ge 3 ] && [ "$now" -ge "$until" ] && mountpoint -q /library; then
    logger -t kayanet-power-guard "düşük voltaj sürüyor, disk kapatılıyor / under-voltage persists, parking disk"
    "$DP" off || true
    bad=0
  fi
  sleep 2
done
