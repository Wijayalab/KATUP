# CLAUDE.md — Platform Reminder Bengkel

Konteks proyek yang berlaku di setiap sesi. Baca seluruhnya sebelum menulis kode.

---

## 1. Apa yang dibangun

Platform reminder servis kendaraan dengan **dua sisi pengguna di atas satu basis data**:

- **B2B (multi-tenant)** — bengkel mencatat pelanggan, kendaraan, dan work order. Setiap bengkel adalah satu tenant dan tidak boleh melihat data tenant lain, dalam kondisi apa pun.
- **B2C** — pemilik kendaraan masuk dengan nomor telepon dan melihat **seluruh riwayat servis kendaraannya lintas bengkel**.

Nilai intinya: bengkel mendapat pencatatan digital gratis, platform memakai data itu untuk mengirim pengingat servis yang membawa pelanggan kembali.

---

## 2. Aturan yang tidak bisa dilanggar

Kelima aturan ini adalah keputusan arsitektur yang sudah final. Jangan menawarkan alternatif; jangan menyiasatinya demi kemudahan implementasi. Jika sebuah permintaan tampak bertabrakan dengan salah satunya, hentikan pekerjaan dan tanyakan.

### R1 — Isolasi tenant ditegakkan PostgreSQL, bukan aplikasi

Setiap tabel di zona tenant wajib punya kolom `tenant_id` dan kebijakan Row-Level Security dengan **`USING` dan `WITH CHECK`**. Tanpa `WITH CHECK`, tenant masih bisa menyisipkan baris atas nama tenant lain.

- Peran database aplikasi **tidak boleh** superuser dan **tidak boleh** punya `BYPASSRLS`. Migrasi memakai peran terpisah.
- Konteks tenant diset per transaksi dengan `SET LOCAL app.tenant_id = '<uuid>'`. **Wajib `SET LOCAL`**, bukan `SET` — connection pool memakai ulang koneksi, dan `SET` biasa akan membocorkan konteks tenant ke request berikutnya. Ini bug paling berbahaya di proyek ini.
- Jangan pernah menambahkan filter `tenant_id` manual di query sebagai pengganti RLS. RLS adalah satu-satunya sumber kebenaran isolasi.

### R2 — Dua zona data yang terpisah

| Zona | Isi | Aturan |
|---|---|---|
| **Tenant** (`tenant_*`, `work_order*`, `reminder_rule`) | Work order, harga, catatan internal, data pelanggan versi bengkel | RLS aktif, difilter `tenant_id` |
| **Global** (`vehicle`, `person`, `vehicle_ownership`, `consent_record`, `scheduled_reminder`, `message_event`) | Identitas kendaraan dan orang, persetujuan, jejak pesan | Lintas tenant, **tanpa** RLS tenant |

Zona global **hanya** boleh ditulis lewat modul `registry` dan `messaging`. Modul lain mengaksesnya melalui fungsi service, tidak pernah query langsung.

### R3 — Dua realm identitas yang tidak boleh digabung

Jangan membuat satu tabel `users` untuk keduanya.

| | `staff_user` | `person` (pemilik kendaraan) |
|---|---|---|
| Cakupan | Terikat satu tenant | Global |
| Auth | Email + password (argon2id) | Nomor telepon + OTP |
| Otorisasi | Peran: `owner`, `admin`, `advisor`, `mechanic` | Kepemilikan terverifikasi atas kendaraan |

### R4 — Asimetri visibilitas disengaja

- **Bengkel** hanya melihat datanya sendiri. Bengkel **tidak boleh** tahu bahwa sebuah kendaraan pernah diservis di tempat lain — bukan tanggal, bukan nama bengkel, bahkan bukan fakta keberadaannya. Ini syarat komersial: bengkel tidak akan memakai platform yang membocorkan pelanggannya ke pesaing.
- **Pemilik kendaraan** melihat seluruh riwayat lintas bengkel, tetapi **tanpa** harga yang tidak ditagihkan kepadanya, margin, dan catatan internal bengkel.

Pengecualian tunggal: saat penerimaan kendaraan, bengkel boleh menerima **auto-fill merek, model, dan tahun** dari registry global. Itu saja — tidak ada riwayat servis, tidak ada nama bengkel lain.

### R5 — Odometer wajib

Kolom odometer pada `work_order` **NOT NULL**. Seluruh reminder prediktif bergantung padanya. Jangan pernah menjadikannya opsional.

---

## 3. Stack

| Lapisan | Pilihan |
|---|---|
| Framework | Next.js (App Router) + TypeScript strict |
| Database | PostgreSQL 16 |
| ORM | Drizzle ORM + drizzle-kit untuk migrasi |
| Validasi | Zod di setiap batas input |
| Auth | Session berbasis cookie, dibuat sendiri (jangan tambah NextAuth) |
| Password | argon2id |
| Test | Vitest + Testcontainers (PostgreSQL asli, bukan mock) |
| Job | Route handler yang dipicu cron, bukan worker terpisah |
| UI | React Server Components + Tailwind. Fungsional dan rapat; ini alat kerja, bukan halaman pemasaran |

Yang **tidak** dipakai pada tahap ini: Redis, message broker eksternal, layanan mikro, GraphQL, state management library.

---

## 4. Struktur direktori

```
src/
  app/
    (staff)/                    UI bengkel, dilindungi sesi staf
    (owner)/                    portal pemilik kendaraan
    api/
      cron/plan-reminders/      job harian perencanaan
      cron/dispatch/            pengiriman dari outbox
  modules/
    tenancy/      konteks tenant, withTenant(), guard sesi
    identity/     auth staf + auth pemilik (OTP)
    registry/     resolusi identitas kendaraan — SATU-SATUNYA penulis tabel vehicle
    workorder/    siklus hidup work order
    reminder/     aturan, planner, proyeksi odometer
    messaging/    outbox, kebijakan dedup, provider kanal
    consent/      pencatatan dan penarikan persetujuan
  db/
    schema/       definisi tabel Drizzle
    policies/     SQL kebijakan RLS
    migrations/
tests/
  isolation/      WAJIB — bukti tenant A tak bisa menyentuh data tenant B
  integration/
```

Modul berkomunikasi lewat fungsi service yang diekspor dari `index.ts` masing-masing. Jangan mengimpor internal modul lain secara langsung — batas ini yang membuat pemisahan jadi layanan terpisah tetap mungkin nanti.

---

## 5. Konvensi database

- Primary key `uuid` dengan `gen_random_uuid()`.
- Semua timestamp `timestamptz`, disimpan UTC. Zona waktu bisnis: `Asia/Jakarta`.
- Uang: `bigint` dalam rupiah penuh. **Jangan pakai float.** Rupiah tidak punya pecahan yang relevan.
- `tenant_id` adalah **kolom pertama** pada setiap indeks komposit di tabel tenant.
- Nomor telepon disimpan E.164 (`+62...`). Normalisasi di satu tempat: `modules/identity/phone.ts`.
- Plat nomor: simpan versi asli **dan** versi ternormalisasi (huruf besar, tanpa spasi dan tanda baca). Cocokkan hanya pada versi ternormalisasi.
- Nama tabel `snake_case` tunggal (`work_order`, bukan `work_orders`).

---

## 6. Aturan pengujian

Test bukan pelengkap. Tiga kategori berikut wajib ada dan wajib hijau sebelum tugas apa pun dianggap selesai.

1. **Test isolasi** — untuk setiap tabel zona tenant: konteks tenant A tidak bisa `SELECT`, `INSERT`, `UPDATE`, maupun `DELETE` baris milik tenant B.
2. **Test guard skema** — satu test yang membaca katalog PostgreSQL dan **gagal** jika ada tabel di zona tenant tanpa RLS aktif atau tanpa kebijakan `WITH CHECK`. Test ini otomatis menangkap tabel baru yang lupa diberi kebijakan.
3. **Test kebocoran visibilitas** — bengkel B tidak bisa melihat work order kendaraan yang diservis di bengkel A melalui jalur mana pun, termasuk endpoint auto-fill registry.

Pakai PostgreSQL asli lewat Testcontainers. RLS tidak bisa diuji dengan mock atau SQLite.

---

## 7. Cara kerja yang diharapkan

- **Rencanakan dulu.** Untuk tugas yang menyentuh lebih dari tiga file, tulis rencana singkat dan tunggu persetujuan sebelum menulis kode.
- **Potongan kecil yang bisa dijalankan.** Selesaikan satu irisan sampai test hijau sebelum pindah. Jangan menumpuk lima modul setengah jadi.
- **Jangan menghasilkan data palsu diam-diam.** Kalau butuh nilai yang belum ditentukan, tanyakan atau tandai `TODO(decision):` dengan jelas.
- **Sebutkan trade-off.** Kalau ada jalan yang lebih sederhana tapi melanggar aturan di Bagian 2, katakan — jangan diam-diam memilih yang mudah.
- Komentar dan pesan commit boleh bahasa Indonesia. Semua identifier kode bahasa Inggris.

## 8. Perintah

```bash
pnpm dev              # server pengembangan
pnpm db:generate      # buat migrasi dari perubahan skema
pnpm db:migrate       # jalankan migrasi (peran migrator)
pnpm db:seed          # 2 tenant + staf + kendaraan contoh
pnpm test             # seluruh test
pnpm test:isolation   # hanya test isolasi tenant
pnpm typecheck
```

---

## 9. Yang di luar ruang lingkup sekarang

Manajemen stok, akuntansi penuh, marketplace lintas bengkel, integrasi perangkat OBD, aplikasi seluler native, dan integrasi WhatsApp sungguhan. Untuk kanal pesan, pakai provider mock di balik antarmuka `ChannelProvider` — integrasi Meta menyusul setelah irisan ini terbukti jalan.
