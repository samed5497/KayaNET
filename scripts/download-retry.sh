#!/usr/bin/env bash
# download-content.sh'i hata/kesinti halinde kaldığı yerden tekrar tekrar çalıştırır; küçükten büyüğe sırayla.
# Re-runs download-content.sh until it succeeds (it resumes with wget -c); smallest items first.
# Kullanım / usage: sudo nohup ./scripts/download-retry.sh [deneme-sayısı] > ~/content-download.log 2>&1 &
set -u
[ "$EUID" -eq 0 ] || { echo "sudo ile çalıştır / run with sudo" >&2; exit 1; }
HERE="$(cd "$(dirname "$0")" && pwd)"
MAX="${1:-200}"
CONF=$(mktemp); trap 'rm -f "$CONF"' EXIT
# Küçükten büyüğe / small to large
grep -E '^wikivoyage ' "$HERE/../config/content.conf" > "$CONF"
grep -E '^wikipedia +wikipedia_en_all_maxi' "$HERE/../config/content.conf" >> "$CONF"
grep -E '^zimit +survivorlibrary' "$HERE/../config/content.conf" >> "$CONF"
for i in $(seq 1 "$MAX"); do
  if ! mountpoint -q /library; then
    echo "[$(date +%T)] disk bağlı değil, açılıyor / disk not mounted, turning on"
    "$HERE/disk-power.sh" on || true; sleep 30; continue
  fi
  echo "[$(date +%T)] deneme / attempt $i"
  "$HERE/download-content.sh" "$CONF" && { echo "[$(date +%T)] TAMAM / ALL DONE"; exit 0; }
  sleep 60
done
echo "çok fazla deneme / too many attempts"; exit 1
