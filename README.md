# KATUP

Platform reminder servis bengkel. Multi-tenant (B2B) untuk bengkel, sekaligus
akses pemilik kendaraan (B2C) di atas data yang sama.

Ide intinya: **nomor rangka adalah identitas kendaraan, bukan plat nomor, dan
bukan pelanggan bengkel tertentu.** Riwayat odometer disimpan global, jadi
prediksi jatuh tempo tetap akurat walau kendaraan sempat diservis di bengkel
lain — dan pemilik bisa melihat riwayat lengkapnya lintas bengkel.

## Isi repo

```
db/
  migrations/
    0001_init.sql          skema dasar
    0002_hardening.sql     perbaikan atas temuan review (lihat docs/REVIEW.md)
  roles_and_grants.sql     role katup_app & katup_worker, hak akses per-kolom
  seed/dev_seed.sql        data contoh untuk pengembangan
  tests/schema_test.sql    31 uji: isolasi, jalur pemilik, dedupe, prediksi
docs/
  REVIEW.md                temuan review skema, lengkap dengan reproduksinya
scripts/
  db-test.sh               jalankan semuanya di cluster sekali pakai
```

## Menjalankan uji

```bash
./scripts/db-test.sh          # cluster sementara, dibuang setelah selesai
./scripts/db-test.sh --keep   # biarkan hidup untuk diperiksa manual
```

Butuh PostgreSQL 15+ terpasang (`initdb`, `pg_ctl`, `psql`). Tidak menyentuh
database yang sudah ada.

## Memasang ke database yang sudah ada

```bash
psql -d katup -f db/migrations/0001_init.sql
psql -d katup -f db/migrations/0002_hardening.sql
psql -d katup -f db/roles_and_grants.sql
```

**PostgreSQL 15+ wajib** — kedua view memakai `security_invoker`, yang baru ada
sejak PG 15. Di PG 14 migrasinya gagal saat `CREATE VIEW`.

## Konteks request

Setiap request wajib menyetel konteksnya di dalam transaksi yang sama dengan
query-nya:

```sql
BEGIN;
  SET LOCAL app.tenant_id = '<uuid>';   -- app bengkel
  -- atau
  SET LOCAL app.owner_id  = '<uuid>';   -- app pemilik kendaraan
  ...
COMMIT;
```

`SET LOCAL`, bukan `SET`. Di belakang PgBouncer mode transaction, `SET` biasa
bocor ke request berikutnya di koneksi yang sama — pelanggan A bisa melihat
data pelanggan B.

## Role

| Role | Untuk | RLS |
|------|-------|-----|
| `katup_app` | semua request yang berasal dari user | berlaku |
| `katup_worker` | cron pengirim reminder | dilewati (`bypassrls`) |

Jangan pernah memakai `katup_worker` untuk request user.

`katup_app` sengaja tidak diberi akses ke kolom `odometer_readings.source_tenant_id`
— kolom itu untuk audit internal dan tidak boleh bocor antar bengkel. RLS tidak
bisa menyembunyikan kolom, jadi yang dipakai hak akses per-kolom.

## Status

Skema `0001` sudah dijalankan dan diuji di PostgreSQL 16. Review menemukan 14
masalah; 12 sudah diperbaiki di `0002`, 1 dikoreksi di dokumentasi, dan 1
(`quiet_start`/`quiet_end`) masih menunggu keputusan produk.

`0002` sengaja dipisah supaya bisa ditinjau atau dibuang sendiri tanpa
menyentuh desain asli di `0001`. Rinciannya di [docs/REVIEW.md](docs/REVIEW.md).
