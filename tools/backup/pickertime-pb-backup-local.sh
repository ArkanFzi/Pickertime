#!/usr/bin/env bash
# Backup harian PocketBase Pickertime di OCI.
# Snapshot dibuat lewat API /api/backups (SQLite online backup), bukan salin file
# data.db yang bisa tertangkap setengah ditulis. Hasilnya disalin ke
# /home/arkan/backups/pickertime, diverifikasi, baru entri di server dihapus.
#
# Tidak ada GCP di jalur ini: tidak ada Pub/Sub, tidak ada bucket, tidak ada gcloud.
set -euo pipefail
umask 077

APP_DIR=/home/arkan/pickertime
BASE_URL=http://127.0.0.1:8090
DEST=/home/arkan/backups/pickertime
KEEP=8
# Nama backup hanya boleh huruf kecil, angka, garis bawah, dan titik (validasi PocketBase).
NAME="pb_backup_acme_$(date -u +%Y%m%d%H%M%S).zip"

cd "$APP_DIR"
set -a
# shellcheck disable=SC1091
. ./.env
set +a

fail() { echo "GAGAL: $*" >&2; exit 1; }

api() { # api METHOD PATH [BODY]
  local m=$1 p=$2 b=${3:-}
  if [ -n "$b" ]; then
    curl -fsS -m 120 -X "$m" "$BASE_URL$p" -H "Authorization: $TOKEN" \
      -H 'Content-Type: application/json' -d "$b"
  else
    curl -fsS -m 120 -X "$m" "$BASE_URL$p" -H "Authorization: $TOKEN"
  fi
}

TOKEN=$(curl -fsS -m 20 -X POST "$BASE_URL/api/collections/_superusers/auth-with-password" \
  -H 'Content-Type: application/json' \
  -d "{\"identity\":\"$PB_ADMIN_EMAIL\",\"password\":\"$PB_ADMIN_PASSWORD\"}" \
  | python3 -c 'import json,sys; print(json.load(sys.stdin).get("token",""))')
[ -n "$TOKEN" ] || fail "login superuser tidak menghasilkan token"

api POST /api/backups "{\"name\":\"$NAME\"}" >/dev/null || fail "permintaan backup ditolak API"

# Tunggu berkas benar-benar selesai ditulis (ukuran berhenti berubah dua kali).
SRC="$APP_DIR/pb_data/backups/$NAME"
prev=-1
for _ in $(seq 1 30); do
  [ -f "$SRC" ] || { sleep 1; continue; }
  cur=$(stat -c %s "$SRC")
  [ "$cur" -gt 0 ] && [ "$cur" = "$prev" ] && break
  prev=$cur
  sleep 1
done
[ -f "$SRC" ] || fail "berkas backup tidak muncul di $SRC"
[ "$(stat -c %s "$SRC")" -gt 0 ] || fail "berkas backup berukuran 0"

python3 - "$SRC" <<'PY' || fail "arsip backup tidak lolos uji zip"
import sys, zipfile
with zipfile.ZipFile(sys.argv[1]) as z:
    bad = z.testzip()
    if bad: raise SystemExit("anggota rusak: " + bad)
PY

TARGET="$DEST/$(date -u +%Y/%m)"
mkdir -p "$TARGET"
cp --preserve=mode,timestamps "$SRC" "$TARGET/$NAME.part"
mv "$TARGET/$NAME.part" "$TARGET/$NAME"
chmod 600 "$TARGET/$NAME"
api DELETE "/api/backups/$NAME" >/dev/null || fail "gagal menghapus entri backup di server"
echo "$(date -u +%FT%TZ) ok $(stat -c %s "$TARGET/$NAME") byte $TARGET/$NAME"

# Retensi: sisakan KEEP arsip terbaru, sisanya dihapus.
mapfile -t lama < <(find "$DEST" -type f -name 'pb_backup_acme_*.zip' -printf '%T@ %p\n' \
  | sort -rn | awk -v k="$KEEP" 'NR>k {print $2}')
if [ "${#lama[@]}" -gt 0 ]; then
  for f in "${lama[@]}"; do
    rm -f -- "$f" && echo "hapus lama: $f"
  done
fi
