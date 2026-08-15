-- =============================================================================
-- 0002 — perbaikan atas temuan review terhadap 0001
--
-- Migrasi ini USULAN, terpisah dari 0001 supaya bisa ditinjau (atau dibuang)
-- sendiri tanpa menyentuh desain asli. Setiap blok menyebut ID temuan di
-- docs/REVIEW.md, lengkap dengan alasan dan cara reproduksinya.
--
-- Target: PostgreSQL 15+
-- =============================================================================

-- -----------------------------------------------------------------------------
-- F1 — tabel yang sama sekali belum punya RLS.
-- Tanpa ini, tenant mana pun yang punya GRANT bisa MEMBACA dan MENULIS baris
-- tenant lain: mencabut consent milik bengkel lain, mengubah plan tenant lain,
-- membaca nomor pengirim & waba_id bengkel lain.
-- -----------------------------------------------------------------------------

alter table sender_identities enable row level security;
alter table sender_identities force  row level security;
-- tenant_id null = nomor milik platform, boleh dibaca semua tenant tapi
-- tidak boleh ditulis oleh tenant mana pun.
create policy sender_identities_read on sender_identities for select using (
  tenant_id is null or tenant_id = app.current_tenant_id()
);
create policy sender_identities_write on sender_identities for all using (
  tenant_id = app.current_tenant_id()
) with check (tenant_id = app.current_tenant_id());

alter table message_templates enable row level security;
alter table message_templates force  row level security;
create policy message_templates_read on message_templates for select using (
  tenant_id is null or tenant_id = app.current_tenant_id()
);
create policy message_templates_write on message_templates for all using (
  tenant_id = app.current_tenant_id()
) with check (tenant_id = app.current_tenant_id());

alter table messaging_consents enable row level security;
alter table messaging_consents force  row level security;
-- Baris consent global (tenant_id null) wajib terbaca semua tenant — itulah
-- yang membuat satu "revoked" global memblokir seluruh platform.
create policy messaging_consents_read on messaging_consents for select using (
  app.current_tenant_id() is not null or owner_id = app.current_owner_id()
);
create policy messaging_consents_write on messaging_consents for all using (
  tenant_id = app.current_tenant_id()
) with check (tenant_id = app.current_tenant_id());

alter table tenants enable row level security;
alter table tenants force  row level security;
-- Cabang kedua tidak bisa dihilangkan: view owner_service_history mengambil
-- nama bengkel lewat JOIN ke tenants. Kalau tenants hanya terbaca oleh dirinya
-- sendiri, sesi pemilik (yang tidak punya tenant_id) mendapat nol baris dan
-- riwayat servisnya hilang sama sekali.
create policy tenants_self on tenants for select using (
  id = app.current_tenant_id()
  or exists (
    select 1
    from service_records sr
    join vehicle_ownerships vo on vo.vehicle_id = sr.vehicle_id
    where sr.tenant_id  = tenants.id
      and vo.owner_id   = app.current_owner_id()
      and vo.valid_to is null
  )
);

-- Lapisan global: boleh dibaca siapa saja, ditulis lewat role service.
alter table vehicle_plates         enable row level security;
alter table vehicle_models         enable row level security;
alter table service_item_templates enable row level security;
create policy read_plates on vehicle_plates         for select using (true);
create policy read_models on vehicle_models         for select using (true);
create policy read_items  on service_item_templates for select using (true);

-- -----------------------------------------------------------------------------
-- F3 — 0001 memakai ENABLE tanpa FORCE pada tabel global, padahal komentarnya
-- sendiri menyebut FORCE wajib. Kalau role aplikasi kebetulan pemilik tabel
-- (kasus paling umum di deploy satu-role), RLS-nya dilewati total.
-- -----------------------------------------------------------------------------

alter table vehicles           force row level security;
alter table owners             force row level security;
alter table vehicle_ownerships force row level security;
alter table odometer_readings  force row level security;
alter table vehicle_documents  force row level security;

-- -----------------------------------------------------------------------------
-- F4 — avg_km_per_day mengambil min/max reading_km LEPAS dari tanggalnya, jadi
-- satu typo (53000 diketik 530000) meracuni laju selamanya: terukur 8.135
-- km/hari untuk kendaraan yang sebenarnya ~50 km/hari, dan oli jadi "jatuh
-- tempo" di hari servis itu juga.
--
-- Perbaikan: pembacaan TERAKHIR jadi jangkar (paling dipercaya), semua
-- pembacaan yang lebih tinggi dari jangkar dibuang sebagai typo. Kalau setelah
-- disaring rentangnya kurang dari 30 hari, kembalikan null dan biarkan
-- pemanggil memakai fallback — lebih baik tak tahu daripada salah.
--
-- Kolom is_correction (lihat F12) menandai koreksi/ganti panel meter. Angka
-- sebelum koreksi terakhir berada di skala yang berbeda, jadi tidak boleh ikut
-- dihitung.
-- -----------------------------------------------------------------------------

alter table odometer_readings
  add column is_correction boolean not null default false;

comment on column odometer_readings.is_correction is
  'true = koreksi manual atau panel meter diganti. Boleh mundur, dan menjadi '
  'titik awal baru perhitungan laju km.';

create or replace function app.avg_km_per_day(p_vehicle_id uuid)
returns numeric
language sql stable as $fn$
  with last_correction as (
    select max(read_at) as at
    from odometer_readings
    where vehicle_id = p_vehicle_id and is_correction
  ),
  scoped as (
    select o.read_at, o.reading_km
    from odometer_readings o, last_correction lc
    where o.vehicle_id = p_vehicle_id
      and (lc.at is null or o.read_at >= lc.at)
  ),
  last_read as (
    select read_at, reading_km
    from scoped
    order by read_at desc, reading_km desc
    limit 1
  ),
  sane as (
    select s.read_at, s.reading_km
    from scoped s, last_read l
    where s.read_at    <= l.read_at
      and s.reading_km <= l.reading_km
  ),
  bounds as (
    select min(read_at) as first_at, max(read_at) as last_at,
           min(reading_km) as first_km, max(reading_km) as last_km
    from sane
  )
  select case
    when last_at is null or last_at - first_at < 30 then null
    when last_km <= first_km then null
    else (last_km - first_km)::numeric / (last_at - first_at)
  end
  from bounds
$fn$;

-- -----------------------------------------------------------------------------
-- F5 — item yang hanya punya pemicu km (mis. kampas rem) menghasilkan
-- due_at NULL pada kendaraan tanpa histori odometer >= 30 hari. Reminder yang
-- dijadwalkan dari due_at jadi tidak pernah terkirim, diam-diam.
-- Perbaikan: laju fallback yang bisa diatur, supaya due_at selalu terisi.
--
-- Menambah parameter ber-default TIDAK mengganti fungsi lama — itu bikin
-- OVERLOAD baru dan semua pemanggilan 4-argumen langsung ambigu
-- ("function app.compute_due(...) is not unique"). Jadi drop dulu.
-- -----------------------------------------------------------------------------

drop function if exists app.compute_due(uuid, text, date, integer);

create or replace function app.compute_due(
  p_vehicle_id uuid, p_item_code text, p_last_at date, p_last_km integer,
  p_fallback_km_per_day numeric default 30
) returns table (due_at date, due_km integer)
language plpgsql stable as $fn$
declare
  v_tpl     service_item_templates%rowtype;
  v_rate    numeric;
  v_by_km   date;
  v_by_time date;
begin
  select * into v_tpl from service_item_templates where code = p_item_code;
  if not found then return; end if;

  due_km := case when v_tpl.interval_km is not null and p_last_km is not null
                 then p_last_km + v_tpl.interval_km end;

  v_by_time := case when v_tpl.interval_months is not null
                    then p_last_at + (v_tpl.interval_months || ' months')::interval end;

  v_rate := coalesce(app.avg_km_per_day(p_vehicle_id), p_fallback_km_per_day);
  v_by_km := case when due_km is not null and v_rate > 0
                  then p_last_at + ((due_km - p_last_km) / v_rate)::integer end;

  -- least() sudah mengabaikan NULL, jadi coalesce bertingkat tidak diperlukan.
  due_at := least(v_by_time, v_by_km);
  return next;
end
$fn$;

-- -----------------------------------------------------------------------------
-- F7 — read_own_owner di 0001 berbunyi "atau current_tenant_id() is not null",
-- artinya tenant mana pun bisa membaca SELURUH tabel owners — termasuk nomor
-- HP pemilik yang bukan pelanggannya. Itu daftar nomor se-platform.
-- Perbaikan: tenant hanya melihat owner yang benar-benar jadi customer-nya.
-- -----------------------------------------------------------------------------

drop policy read_own_owner on owners;
create policy read_own_owner on owners for select using (
  id = app.current_owner_id()
  or exists (
    select 1 from customers c
    where c.owner_id  = owners.id
      and c.tenant_id = app.current_tenant_id()
  )
);

-- Idem untuk kepemilikan: 0001 membuka semua baris ke semua tenant.
drop policy read_ownerships on vehicle_ownerships;
create policy read_ownerships on vehicle_ownerships for select using (
  owner_id = app.current_owner_id()
  or exists (
    select 1 from customer_vehicles cv
    where cv.vehicle_id = vehicle_ownerships.vehicle_id
      and cv.tenant_id  = app.current_tenant_id()
  )
);

-- -----------------------------------------------------------------------------
-- F8 — service_records.customer_id hanya menunjuk customers(id), tanpa tenant.
-- WITH CHECK cuma memvalidasi kolom tenant_id baris itu sendiri, jadi tenant A
-- bisa menyimpan service_record miliknya yang menunjuk customer tenant B.
-- Terbukti diterima sebelum perbaikan ini.
-- -----------------------------------------------------------------------------

alter table customers
  add constraint customers_id_tenant_uq unique (id, tenant_id);

alter table service_records
  drop constraint service_records_customer_id_fkey;
alter table service_records
  add constraint service_records_customer_fk
  foreign key (customer_id, tenant_id) references customers (id, tenant_id);

-- -----------------------------------------------------------------------------
-- F9 — jalur app pemilik (owner_id = ...) tidak punya index sama sekali;
-- kebijakan RLS owner_reads_reminders memakai kolom yang sama.
-- -----------------------------------------------------------------------------

create index reminders_owner_idx on reminders (owner_id, scheduled_at desc);

-- F14 — item_code di reminders tidak terikat master, tidak seperti
-- vehicle_service_state. Typo pada item_code lolos diam-diam.
alter table reminders
  add constraint reminders_item_code_fk
  foreign key (item_code) references service_item_templates(code);

-- -----------------------------------------------------------------------------
-- F10 — vehicles.plate_number adalah cache dari plat aktif, tapi tidak ada
-- yang menjaganya sinkron. Setelah ganti plat, pencarian pakai plat baru
-- tidak menemukan kendaraannya.
-- -----------------------------------------------------------------------------

create or replace function app.sync_plate_cache() returns trigger
language plpgsql as $fn$
begin
  update vehicles v
     set plate_number = (
       select p.plate_number from vehicle_plates p
        where p.vehicle_id = v.id and p.valid_to is null
        order by p.valid_from desc limit 1
     )
   where v.id = coalesce(new.vehicle_id, old.vehicle_id);
  return null;
end
$fn$;

create trigger vehicle_plates_sync
after insert or update or delete on vehicle_plates
for each row execute function app.sync_plate_cache();

-- F11 — satu plat bisa aktif di dua kendaraan sekaligus. Di dunia nyata plat
-- itu unik pada satu titik waktu; duplikat berarti salah satunya salah input.
create unique index vehicle_plates_one_active_owner_uq
  on vehicle_plates (plate_number) where valid_to is null;

-- -----------------------------------------------------------------------------
-- F12 — odometer hanya dicek >= 0, jadi 14.000 km lalu 9 km diterima.
--
-- Hati-hati: aturan "tolak semua pembacaan yang lebih kecil" JUSTRU berbahaya.
-- Typo selalu berupa angka yang lebih BESAR (53000 -> 530000), jadi typo-nya
-- lolos, lalu pembacaan benar berikutnya (53000) ditolak selamanya karena
-- terlihat mundur. Typo-nya terkunci permanen dan kendaraan itu tidak bisa
-- dicatat lagi. Ganti panel meter juga sah-sah saja bikin angka mundur.
--
-- Jadi:
--   a. lonjakan NAIK yang mustahil ditolak di pintu masuk (itu typo),
--   b. angka mundur hanya boleh lewat koreksi eksplisit (is_correction),
--   c. avg_km_per_day tetap dibuat tahan banting untuk data lama.
-- -----------------------------------------------------------------------------

create or replace function app.check_odometer_sane() returns trigger
language plpgsql as $fn$
declare
  v_prev    integer;
  v_prev_at date;
  v_days    integer;
begin
  select reading_km, read_at into v_prev, v_prev_at
    from odometer_readings
   where vehicle_id = new.vehicle_id and read_at <= new.read_at
   order by read_at desc, reading_km desc
   limit 1;

  if v_prev is null then
    return new;
  end if;

  -- (b) mundur hanya lewat koreksi eksplisit
  if new.reading_km < v_prev and not new.is_correction then
    raise exception 'odometer mundur: % km pada %, sebelumnya % km (vehicle %)',
      new.reading_km, new.read_at, v_prev, new.vehicle_id
      using errcode = 'check_violation',
            hint = 'Kalau panel meter diganti atau ini koreksi, set is_correction = true.';
  end if;

  -- (a) lonjakan naik yang mustahil = salah ketik
  v_days := greatest(new.read_at - v_prev_at, 1);
  if not new.is_correction and (new.reading_km - v_prev)::numeric / v_days > 2000 then
    raise exception 'lonjakan odometer tidak masuk akal: % -> % km dalam % hari (vehicle %)',
      v_prev, new.reading_km, v_days, new.vehicle_id
      using errcode = 'check_violation',
            hint = 'Periksa jumlah digit. Kalau memang benar, set is_correction = true.';
  end if;

  return new;
end
$fn$;

create trigger odometer_readings_sane
before insert on odometer_readings
for each row execute function app.check_odometer_sane();
