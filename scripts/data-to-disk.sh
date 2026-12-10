#!/usr/bin/env bash
# Verileri SD karttan diske taşır: SD'de yalnız sistem, veriler diskte (C: sistem, D: veri gibi).
# Moves data from the SD card to the disk: the SD keeps only the system, data lives on the disk (like C: system, D: data).
# Her klasör /library/data/<ad> altına taşınır ve eski yoluna "bind" ile bağlanır; programlar yolu aynı görür.
# Each folder moves to /library/data/<name> and is bind-mounted back at its old path, so programs see no change.
# Güvenli ve tekrar çalıştırılabilir (zaten taşınmışsa atlar). / Safe to re-run (skips what is already moved).
# Kullanım / usage:  sudo ./scripts/data-to-disk.sh
set -uo pipefail
[ "$EUID" -eq 0 ] || { echo "sudo ile çalıştır / run with sudo" >&2; exit 1; }
mountpoint -q /library || { echo "HATA: /library bağlı değil / not mounted" >&2; exit 1; }
DATA=/library/data; mkdir -p "$DATA"

# ad | eski yol | durdurulacak servisler / name | old path | services to stop
ITEMS=(
  "ai-models|/opt/kayanet-ai/models|kayanet-ask kayanet-llm"
  "argos-translate|/home/kaya/.local/share/argos-translate|kayanet-translate"
  "mysql|/var/lib/mysql|php8.4-fpm mariadb"
)

for it in "${ITEMS[@]}"; do
  IFS='|' read -r name old svcs <<<"$it"
  new="$DATA/$name"
  if findmnt -rn "$old" >/dev/null 2>&1; then echo "== $name zaten taşınmış / already moved"; continue; fi
  [ -d "$old" ] || { echo "-- $old yok, atlandı / missing, skipped"; continue; }
  echo ">> $name taşınıyor / moving ($(du -sh "$old" 2>/dev/null | cut -f1))"
  active=""; for s in $svcs; do systemctl is-active --quiet "$s" && { active="$s $active"; systemctl stop "$s"; }; done
  mkdir -p "$new"
  if ! rsync -aHAX "$old"/ "$new"/; then echo "HATA: kopyalama başarısız / copy failed: $name" >&2; for s in $active; do systemctl start "$s"; done; continue; fi
  # SD'deki eski içeriği boşalt (bind sonrası görünmez olur) / empty the old SD copy (hidden after the bind)
  find "$old" -mindepth 1 -delete 2>/dev/null
  line="$new  $old  none  bind,nofail,x-systemd.requires-mounts-for=/library  0  0"
  grep -qF " $old " /etc/fstab || echo "$line" >> /etc/fstab
  systemctl daemon-reload
  mount "$old" || { echo "HATA: bağlanamadı / bind failed: $old" >&2; rsync -aHAX "$new"/ "$old"/; }
  for s in $active; do systemctl start "$s"; done
  echo "   tamam / done: $old -> $new"
done
df -h / /library | tail -2
