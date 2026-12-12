#!/usr/bin/env bash
# Deploy PocketBase Pickertime di OCI.
#
# Dipanggil dari CI lewat stdin: tar.gz berisi pb_hooks/ + pb_migrations/ dialirkan
# ke `bash -s -- <sha>`. Bisa juga dijalankan tangan dengan tar yang sama, supaya
# jalur yang diuji manual dan yang dipakai CI tidak pernah berbeda.
#
# Kenapa bukan agen Pub/Sub seperti era VM: VM-nya sudah dihapus dan project GCP-nya
# akan dihapus. Di sini tidak ada GCP sama sekali; satu-satunya kredensial adalah
# kunci SSH yang sudah dipakai pipeline portfolio.
#
# Rollback: berkas pb_hooks/pb_migrations dikembalikan ke salinan sebelum deploy dan
# container dibuat ulang. Migrasi PocketBase bersifat maju saja, jadi rollback tidak
# membatalkan perubahan skema yang sudah terlanjur diterapkan.
set -euo pipefail
umask 077

APP=/home/arkan/pickertime
STAGE="$APP/.incoming"
PREV="$APP/.app.prev"
COMMIT=${1:-tidak-diketahui}
BASE=http://127.0.0.1:8090

die() { echo "GAGAL: $*" >&2; exit 1; }

echo "commit diminta : $COMMIT"

rm -rf "$STAGE"
mkdir -p "$STAGE"
tar xzf - -C "$STAGE" --no-same-owner || die "arsip deploy tidak bisa dibaca"

[ -f "$STAGE/pb_hooks/ai_proxy.pb.js" ] || die "pb_hooks tidak lengkap (ai_proxy.pb.js tidak ada)"
compgen -G "$STAGE/pb_migrations/*.js" >/dev/null || die "pb_migrations kosong"

hooks=$(find "$STAGE/pb_hooks" -type f | wc -l)
migs=$(find "$STAGE/pb_migrations" -type f | wc -l)
echo "isi arsip      : $hooks hook, $migs migrasi"

rm -rf "$PREV"
cp -a "$APP/app" "$PREV"
rsync -a --delete "$STAGE/pb_hooks/" "$APP/app/pb_hooks/"
rsync -a --delete "$STAGE/pb_migrations/" "$APP/app/pb_migrations/"
rm -rf "$STAGE"

cd "$APP"
docker compose up -d --force-recreate pickertime-pb >/dev/null 2>&1 || die "container gagal dibuat"

kembalikan() {
  echo "mengembalikan berkas ke keadaan sebelum deploy"
  rsync -a --delete "$PREV/pb_hooks/" "$APP/app/pb_hooks/"
  rsync -a --delete "$PREV/pb_migrations/" "$APP/app/pb_migrations/"
  docker compose up -d --force-recreate pickertime-pb >/dev/null 2>&1 || true
}

sehat=0
for _ in $(seq 1 30); do
  if curl -fsS -m 3 "$BASE/api/health" >/dev/null 2>&1; then sehat=1; break; fi
  sleep 2
done
if [ "$sehat" -ne 1 ]; then
  kembalikan
  die "PocketBase tidak menjawab /api/health setelah 60 detik"
fi

set -a
# shellcheck disable=SC1091
. ./.env
set +a

TOKEN=$(curl -fsS -m 15 -X POST "$BASE/api/collections/_superusers/auth-with-password" \
  -H 'Content-Type: application/json' \
  -d "{\"identity\":\"$PB_ADMIN_EMAIL\",\"password\":\"$PB_ADMIN_PASSWORD\"}" \
  | python3 -c 'import json,sys; print(json.load(sys.stdin).get("token",""))')
if [ -z "$TOKEN" ]; then
  kembalikan
  die "login superuser gagal setelah deploy"
fi

jumlah=$(curl -fsS -m 15 -H "Authorization: $TOKEN" "$BASE/api/collections?perPage=200" \
  | python3 -c 'import json,sys; print(len(json.load(sys.stdin).get("items",[])))')

for wajib in users Profiles Tasks Focus_Sessions Workspace_Events; do
  ada=$(curl -fsS -m 15 -H "Authorization: $TOKEN" "$BASE/api/collections?perPage=200" \
    | python3 -c "import json,sys; print(int(any(x.get('name')=='$wajib' for x in json.load(sys.stdin).get('items',[]))))")
  if [ "$ada" != "1" ]; then
    kembalikan
    die "koleksi wajib hilang setelah deploy: $wajib"
  fi
done

echo "health         : $(curl -fsS -m 5 "$BASE/api/health")"
echo "koleksi        : $jumlah"
echo "hook terpasang : $(stat -c '%s byte, %y' "$APP/app/pb_hooks/ai_proxy.pb.js")"
echo "migrasi        : $migs berkas"
echo "selesai        : $COMMIT"
echo "titik rollback : isi $PREV"
