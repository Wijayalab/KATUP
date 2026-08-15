# Review skema KATUP

Catatan hasil menjalankan skema `0001_init.sql` di PostgreSQL 16 dan mengujinya
dengan role non-superuser. Semua temuan di bawah **direproduksi betulan**, bukan
hasil membaca sekilas — angka dan pesan error yang dikutip diambil dari
eksekusi nyata.

> Kenapa role non-superuser: superuser **melewati RLS tanpa syarat**, bahkan
> dengan `FORCE`. Uji RLS yang dijalankan sebagai `postgres` selalu "lulus" dan
> tidak membuktikan apa-apa. Semua uji di sini memakai role `katup_app`.

Ringkasan: **12 dari 14 temuan sudah diperbaiki** di `0002_hardening.sql`, 2
sisanya butuh keputusan produk. Skema aslinya sendiri **jalan tanpa error** —
masalahnya bukan sintaks, melainkan lubang isolasi dan prediksi yang salah
diam-diam.

| ID  | Temuan | Dampak | Status |
|-----|--------|--------|--------|
| F1  | 7 tabel tanpa RLS sama sekali | Kritis | Diperbaiki |
| F2  | `security_invoker` butuh PG 15, header menulis 14+ | Tinggi | Header dikoreksi |
| F3  | Tabel global `ENABLE` tanpa `FORCE` | Tinggi | Diperbaiki |
| F4  | Laju km salah hitung, satu typo meracuni selamanya | Tinggi | Diperbaiki |
| F5  | Item berbasis km bisa menghasilkan `due_at` NULL | Tinggi | Diperbaiki |
| F7  | Semua nomor HP se-platform terbaca tiap tenant | Tinggi | Diperbaiki |
| F6  | `source_tenant_id` terbaca langsung dari tabel | Sedang | Diperbaiki |
| F8  | `customer_id` bisa menyeberang tenant | Sedang | Diperbaiki |
| F9  | Jalur app pemilik tanpa index | Sedang | Diperbaiki |
| F10 | Cache `vehicles.plate_number` tidak pernah disinkronkan | Sedang | Diperbaiki |
| F11 | Satu plat bisa aktif di dua kendaraan | Sedang | Diperbaiki |
| F12 | Odometer mundur diterima | Sedang | Diperbaiki |
| F14 | `reminders.item_code` tanpa FK | Rendah | Diperbaiki |
| F13 | `quiet_start`/`quiet_end` ambigu | Rendah | **Belum — butuh keputusan** |

---

## F1 — Tujuh tabel tidak punya RLS sama sekali (kritis)

`tenants`, `sender_identities`, `message_templates`, `messaging_consents`,
`vehicle_plates`, `vehicle_models`, dan `service_item_templates` tidak pernah
disebut dalam blok `do $rls$` maupun di daftar `alter table ... enable` sesudahnya.

Bedanya tajam sekali:

* RLS **aktif tanpa policy** → tak ada baris yang terlihat (tertutup rapat).
* RLS **tidak aktif** → semua baris terlihat **dan bisa ditulis** siapa pun yang
  punya GRANT.

Yang kena adalah kelompok kedua. Sebagai tenant A:

```sql
update tenants set plan = 'diretas' where slug = 'bengkel-b';
-- ACCEPTED, plan tenant B berubah

insert into messaging_consents (owner_id, tenant_id, channel, status)
values ('...owner milik orang lain...', '...tenant B...', 'whatsapp', 'revoked');
-- ACCEPTED, bengkel A mencabut izin kirim milik bengkel B
```

`sender_identities` juga terbuka — nomor pengirim dan `waba_id` tiap bengkel
bisa dibaca kompetitornya.

Ini lubang paling serius: seluruh cerita isolasi tenant di skema ini bertumpu
pada daftar tabel di blok `do $rls$`, dan daftar itu tidak lengkap. Perbaikannya
di `0002` menambah policy untuk ketujuhnya, dengan pola `tenant_id is null`
tetap bisa dibaca semua orang (template & nomor milik platform) tapi tidak bisa
ditulis tenant mana pun.

## F2 — `security_invoker` menuntut PostgreSQL 15, bukan 14

Header menulis `Target: PostgreSQL 14+`, tapi dua view di bawah memakai
`with (security_invoker = true)`, opsi yang baru ada di PostgreSQL 15. Di
PG 14 migrasinya gagal di `CREATE VIEW`, bukan sekadar berjalan beda.

Yang dikoreksi hanya headernya (jadi `15+`), karena mengganti mekanismenya
berarti mengubah desain. Kalau PG 14 memang harus didukung, kedua view itu
perlu dijadikan `security_barrier` + fungsi `security definer` dengan filter
eksplisit — bukan penggantian satu baris.

## F3 — Tabel global `ENABLE` tanpa `FORCE`

Komentar di skema sudah benar: *"FORCE wajib: tanpa itu, pemilik tabel melewati
RLS sepenuhnya."* Tapi aturan itu hanya diterapkan pada delapan tabel tenant di
blok `do $rls$`. Tabel global cuma dapat `enable`:

```
 relname            | rls_enabled | rls_forced
 service_records    | t           | t
 vehicles           | t           | f     <-- tidak dipaksa
 owners             | t           | f     <-- tidak dipaksa
 vehicle_ownerships | t           | f
 odometer_readings  | t           | f
 vehicle_documents  | t           | f
```

Pada deploy satu-role (role aplikasi sekaligus pemilik tabel — kasus paling
umum), RLS di enam tabel itu tidak berlaku sama sekali.

## F4 — Laju km/hari dihitung salah, dan satu typo merusaknya selamanya

`avg_km_per_day` mengambil `min(reading_km)` dan `max(reading_km)` **lepas dari
tanggalnya**, lalu membaginya dengan rentang `min(read_at) .. max(read_at)`.
Nilai terkecil/terbesar belum tentu pembacaan pertama/terakhir.

Kasus nyata — mekanik salah ketik 53.000 jadi 530.000, lalu dikoreksi bulan
berikutnya:

| tanggal | odometer |
|---------|----------|
| 1 Jan   | 50.000   |
| 1 Feb   | 530.000  (typo) |
| 1 Mar   | 53.000   (benar) |

```
laju terhitung : 8.135,59 km/hari
laju sebenarnya:    ~50    km/hari
```

Akibatnya di `compute_due`, dengan interval oli 4.000 km:

```
due_at = 2026-03-01   <-- hari servis itu juga
```

Pelanggan langsung dikirimi pengingat ganti oli di hari dia baru saja ganti
oli. Untuk produk yang seluruh nilainya ada di ketepatan pengingat, ini bukan
ketidakakuratan kecil — ini yang bikin orang mematikan notifikasi.

Kasus kedua, panel meter diganti (50.000 → 56.000 → 1.200) menghasilkan
608,89 km/hari padahal aslinya ~100.

Perbaikannya menjadikan pembacaan **terakhir** sebagai jangkar, membuang
pembacaan yang lebih tinggi dari jangkar (itu pasti typo), dan mengembalikan
`null` kalau data tersisa tidak cukup — lebih baik mengaku tidak tahu daripada
menebak salah.

## F5 — Item berbasis km bisa menghasilkan `due_at` NULL

Untuk item yang hanya punya pemicu km (`kampas_rem`, `interval_months` null),
`compute_due` pada kendaraan tanpa histori odometer ≥ 30 hari mengembalikan:

```
due_at = NULL,  due_km = 34000
```

Kolom `due_at` itulah yang dipakai `vehicle_service_state_due_idx` dan yang
dibaca worker untuk menjadwalkan. `due_at` NULL berarti pengingatnya **tidak
pernah terkirim**, tanpa error, tanpa log. Persis kelas bug yang baru ketahuan
berbulan-bulan kemudian.

Perbaikan: parameter `p_fallback_km_per_day` (default 30 km/hari) supaya
`due_at` selalu terisi.

> Catatan implementasi: menambah parameter ber-default **tidak** mengganti
> fungsi lama, melainkan membuat overload baru — dan semua pemanggilan
> 4-argumen langsung gagal dengan `function app.compute_due(...) is not unique`.
> `0002` men-`drop` signature lama lebih dulu.

## F6 — `source_tenant_id` tetap terbaca meski sudah ada view

Komentar di skema menyebut kolom itu "TIDAK pernah diekspos ke tenant lain" dan
menyediakan view `vehicle_odometer`. Tapi policy-nya `using (true)` untuk
seluruh tabel, dan **RLS tidak bisa menyembunyikan kolom**. Selama tabel
dasarnya masih boleh di-`select` penuh, view itu hanya saran, bukan batas:

```sql
select distinct source_tenant_id from odometer_readings;
-- 11111111-...  (Bengkel A)
-- 22222222-...  (Bengkel B)
```

Artinya tiap bengkel bisa memetakan pelanggannya pernah servis di bengkel mana
saja. Yang benar-benar menutup kolom adalah hak akses per-kolom, ada di
`db/roles_and_grants.sql`:

```sql
revoke select on odometer_readings from katup_app;
grant  select (vehicle_id, reading_km, read_at) on odometer_readings to katup_app;
```

## F7 — Setiap tenant bisa membaca seluruh nomor HP di platform

```sql
create policy read_own_owner on owners for select using (
  id = app.current_owner_id() or app.current_tenant_id() is not null
);
```

Cabang kedua bernilai true untuk **sesi tenant mana pun**, jadi syaratnya
sebenarnya cuma "punya konteks tenant". Terbukti, sebagai Bengkel A:

```
Budi +628111111111, Siti +628222222222
```

Siti bukan pelanggan Bengkel A. Tabel `owners` adalah daftar nomor WhatsApp
se-platform, dan ini membukanya ke semua tenant — bahan mentah yang sempurna
untuk saling merebut pelanggan. `vehicle_ownerships` punya pola yang sama
persis. Keduanya diperketat jadi "hanya owner yang benar-benar pelanggan saya".

## F8 — `customer_id` bisa menyeberang tenant

`WITH CHECK` hanya memvalidasi kolom `tenant_id` pada baris yang ditulis, bukan
tenant dari baris yang ditunjuk. Jadi sebagai tenant A ini diterima:

```sql
insert into service_records (tenant_id, vehicle_id, customer_id, serviced_at)
values ('...tenant A...', '...', '...customer milik tenant B...', '2026-05-01');
-- INSERT SUCCEEDED
```

Barisnya lolos RLS (tenant_id-nya benar) tapi menunjuk pelanggan tenant lain.
Diperbaiki dengan unique `(id, tenant_id)` di `customers` dan FK komposit.

## F9 — Jalur app pemilik tidak punya index

Catatan operasional no. 3 mengklaim semua index sudah tenant-first. Tapi app
pemilik tidak bertanya dengan `tenant_id` — ia bertanya `owner_id = ...`, kolom
yang juga dipakai policy `owner_reads_reminders`. Tidak ada index yang
menopangnya:

```
Seq Scan on reminders
  Filter: (owner_id = '...'::uuid)
```

Ditambahkan `reminders_owner_idx (owner_id, scheduled_at desc)`.

## F10 & F11 — Plat nomor

`vehicles.plate_number` disebut "cache plat aktif" tapi tidak ada yang
menyinkronkannya. Setelah plat diganti di `vehicle_plates`:

```
vehicles.plate_number = B1234XYZ   (basi)
plat aktif            = B9999ZZZ
```

Karena `vehicles_plate_idx` dipakai untuk pencarian, kendaraan itu tidak akan
ketemu lewat plat barunya. Ditambahkan trigger sinkronisasi.

Terpisah, plat yang sama bisa aktif di dua kendaraan sekaligus —
`vehicle_plates_active_uq` hanya unik per `vehicle_id`, bukan per plat.
Ditambahkan unique index parsial pada `plate_number where valid_to is null`.

## F12 — Odometer mundur, dan jebakan pada perbaikannya

Batasannya hanya `reading_km >= 0`, jadi 14.000 km lalu 9 km diterima.

Yang menarik: **perbaikan naifnya justru lebih berbahaya daripada bug-nya.**
Aturan "tolak semua pembacaan yang lebih kecil dari sebelumnya" gagal karena
typo selalu berupa angka yang lebih **besar** (53.000 → 530.000). Jadi typo-nya
lolos, lalu pembacaan benar berikutnya ditolak selamanya karena terlihat mundur
— typo-nya terkunci permanen dan kendaraan itu tidak bisa diperbarui lagi.
Ini betulan terjadi saat pengujian, bukan kekhawatiran teoretis.

Yang dipakai akhirnya:

1. lonjakan **naik** yang mustahil (> 2.000 km/hari) ditolak di pintu masuk —
   itu typo;
2. angka mundur hanya lewat `is_correction = true` — ganti panel meter itu
   kejadian nyata dan harus tetap bisa dicatat;
3. `avg_km_per_day` tetap dibuat tahan banting untuk baris yang sudah terlanjur
   masuk sebelum aturan ini ada.

## F14 — `reminders.item_code` tanpa FK

`vehicle_service_state.item_code` punya FK ke `service_item_templates(code)`,
`reminders.item_code` tidak. Typo pada item_code lolos diam-diam. Ditambahkan.

---

## F13 — `quiet_start` / `quiet_end` (belum diperbaiki, butuh keputusan)

```sql
quiet_start time not null default '08:00',
quiet_end   time not null default '19:00',
```

Namanya berarti "jam tenang" — jangan kirim di rentang ini. Nilai defaultnya
justru jam wajar untuk **mengirim**. Salah satunya keliru, dan tidak ada di
skema yang menentukan mana.

Ini bukan sekadar penamaan. Worker yang membaca nama kolom apa adanya akan
mengirim pesan **hanya antara jam 19.00 dan 08.00** — tengah malam, ke nomor
WhatsApp pelanggan. Tidak ada uji yang bisa menangkap ini karena tidak ada yang
tahu maksud sebenarnya.

Saran: ganti nama jadi `send_window_start` / `send_window_end` kalau maksudnya
jendela pengiriman (menurut nilai defaultnya, ini yang benar). Belum saya ubah
karena mengganti nama kolom itu keputusan yang menyentuh kode aplikasi.

## Catatan lain yang tidak diubah

* **Duplikat pengingat STNK lintas bengkel.** Sudah diakui di catatan
  operasional no. 4. Satu kendaraan di dua bengkel = dua pesan pajak STNK untuk
  hal yang sama, karena `dedupe_key` ber-scope tenant. Buat pengingat berbasis
  dokumen (`doc:`), scope tenant tidak cocok — pajaknya cuma satu, bukan satu
  per bengkel. Pertimbangkan unique parsial pada `(vehicle_id, dedupe_key)`
  khusus `kind` dokumen.
* **`reminders_due_idx` tidak tenant-first**, berbeda dari klaim catatan no. 3.
  Untuk index ini justru benar — yang memakainya worker, dan worker melewati
  RLS. Klaim di catatan itu yang perlu diperhalus, bukan index-nya.
* **`least(coalesce(a,b), coalesce(b,a))`** di `compute_due` berlebihan;
  `least()` memang sudah mengabaikan NULL. Disederhanakan waktu fungsinya
  ditulis ulang.
* **Tidak ada trigger `updated_at`.** Beberapa tabel punya kolomnya
  (`vehicle_service_state`, `vehicle_documents`, `messaging_consents`) tapi
  tidak ada yang memperbaruinya otomatis.

## Cara memverifikasi ulang

```bash
./scripts/db-test.sh
```

31 uji, lewat cluster PostgreSQL sekali pakai. Keluar dengan status bukan-nol
kalau ada yang gagal.
