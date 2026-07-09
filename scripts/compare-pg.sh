#!/usr/bin/env bash
#
# compare_pg.sh — Benchmark & bandingkan dua instance PostgreSQL (mis. PG12 vs PG18)
# Membutuhkan: psql, pgbench (dari paket postgresql-client di host)
#
set -euo pipefail

# ==== KONFIGURASI — sesuaikan kalau perlu ====
HOST="localhost"
USER="postgres"
DB="testdb"
SCALE=50            # scale factor pgbench (1 scale ≈ 100,000 baris di pgbench_accounts)
CLIENTS=10           # jumlah koneksi client bersamaan
THREADS=4            # jumlah worker thread
DURATION=60          # durasi tes per instance (detik)

NAMES=("PG12" "PG18")
PORTS=("5432" "5433")

export PGPASSWORD="test"   # samakan dengan POSTGRES_PASSWORD di docker-compose

RESULTS_FILE=$(mktemp)
trap 'rm -f "$RESULTS_FILE"' EXIT

echo "=================================================="
echo " PostgreSQL Version Benchmark Comparison"
echo "=================================================="
echo

for i in "${!NAMES[@]}"; do
  name="${NAMES[$i]}"
  port="${PORTS[$i]}"

  echo "--------------------------------------------------"
  echo ">> [$name] Mengecek koneksi di port $port ..."
  if ! psql -h "$HOST" -p "$port" -U "$USER" -d postgres -c '\q' 2>/dev/null; then
    echo "   GAGAL connect ke port $port. Lewati $name."
    echo "$name|SKIP|-|-|-" >> "$RESULTS_FILE"
    continue
  fi

  version=$(psql -h "$HOST" -p "$port" -U "$USER" -d postgres -tAc "SHOW server_version;")
  echo "   Versi terdeteksi: $version"

  echo ">> [$name] Menyiapkan database '$DB' (jika belum ada) ..."
  createdb -h "$HOST" -p "$port" -U "$USER" "$DB" 2>/dev/null || true

  echo ">> [$name] Inisialisasi data pgbench (scale=$SCALE) ..."
  pgbench -i -s "$SCALE" -h "$HOST" -p "$port" -U "$USER" "$DB" --quiet

  echo ">> [$name] Menjalankan benchmark (clients=$CLIENTS, threads=$THREADS, durasi=${DURATION}s) ..."
  output=$(pgbench -c "$CLIENTS" -j "$THREADS" -T "$DURATION" -h "$HOST" -p "$port" -U "$USER" "$DB")

  tps=$(echo "$output" | grep '^tps' | awk '{print $3}')
  latency=$(echo "$output" | grep 'latency average' | awk '{print $4}')

  echo "   TPS            : $tps"
  echo "   Latency (ms)   : $latency"
  echo

  echo "$name|$version|$tps|$latency|$port" >> "$RESULTS_FILE"
done

echo "=================================================="
echo " RINGKASAN PERBANDINGAN"
echo "=================================================="
printf "%-6s | %-20s | %-10s | %-12s | %s\n" "Nama" "Versi" "TPS" "Latency(ms)" "Port"
printf -- "-------|----------------------|------------|--------------|------\n"

while IFS='|' read -r name version tps latency port; do
  printf "%-6s | %-20s | %-10s | %-12s | %s\n" "$name" "$version" "$tps" "$latency" "$port"
done < "$RESULTS_FILE"

echo
echo "Selesai. Hasil di atas hanya indikatif — untuk perbandingan lebih akurat,"
echo "ulangi beberapa kali dan pastikan tidak ada proses lain yang membebani CPU/disk."