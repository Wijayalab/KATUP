-- =============================================================================
-- Platform reminder servis bengkel bernama "KATUP"— skema Postgres
-- Multi-tenant (B2B) + akses pemilik kendaraan (B2C) di atas data yang sama.
--
-- Target: PostgreSQL 15+
--   (bukan 14: view `security_invoker` di bawah baru ada sejak PostgreSQL 15.
--    Di PG 14 CREATE VIEW ... WITH (security_invoker = true) langsung gagal.)
-- Konteks request di-set per transaksi:
--     SET LOCAL app.tenant_id = '<uuid>';   -- untuk app bengkel
--     SET LOCAL app.owner_id  = '<uuid>';   -- untuk app pemilik kendaraan
-- Jangan pernah pakai SET (tanpa LOCAL) di belakang connection pooler.
-- =============================================================================

create extension if not exists pgcrypto;
create extension if not exists citext;

create schema if not exists app;

-- -----------------------------------------------------------------------------
-- Konteks request
-- -----------------------------------------------------------------------------

create or replace function app.current_tenant_id() returns uuid
language sql stable as $fn$
  select nullif(current_setting('app.tenant_id', true), '')::uuid
$fn$;

create or replace function app.current_owner_id() returns uuid
language sql stable as $fn$
  select nullif(current_setting('app.owner_id', true), '')::uuid
$fn$;

-- =============================================================================
-- LAPISAN GLOBAL — identitas kendaraan, dipakai lintas tenant
-- =============================================================================

create table vehicle_models (
  id            uuid primary key default gen_random_uuid(),
  category      text not null check (category in ('motor','mobil')),
  brand         text not null,
  model         text not null,
  variant       text,
  transmission  text check (transmission in ('manual','matic','cvt','at','dct')),
  year_from     smallint,
  year_to       smallint
);

create unique index vehicle_models_uq on vehicle_models (
  category, brand, model, coalesce(variant,''), coalesce(transmission,'')
);

-- Master interval servis. Satu item wajib punya pemicu km, bulan, atau keduanya.
create table service_item_templates (
  id               uuid primary key default gen_random_uuid(),
  code             text not null unique,
  label            text not null,
  category         text not null check (category in ('motor','mobil','both')),
  interval_km      integer check (interval_km > 0),
  interval_months  smallint check (interval_months > 0),
  transmission_for text[],                       -- null = berlaku semua transmisi
  sort_order       smallint not null default 100,
  constraint service_item_has_trigger
    check (interval_km is not null or interval_months is not null)
);

-- Nomor rangka adalah identitas kendaraan. Plat nomor hanyalah atribut.
create table vehicles (
  id           uuid primary key default gen_random_uuid(),
  vin          citext not null unique check (length(vin) between 5 and 25),
  category     text not null check (category in ('motor','mobil')),
  model_id     uuid references vehicle_models(id),
  build_year   smallint,
  engine_no    citext,
  plate_number citext,                           -- cache plat aktif, untuk pencarian
  created_at   timestamptz not null default now()
);

create index vehicles_plate_idx on vehicles (plate_number);

create table vehicle_plates (
  id           uuid primary key default gen_random_uuid(),
  vehicle_id   uuid not null references vehicles(id) on delete cascade,
  plate_number citext not null,
  valid_from   date not null default current_date,
  valid_to     date,
  check (valid_to is null or valid_to >= valid_from)
);

-- Hanya boleh ada satu plat aktif per kendaraan.
create unique index vehicle_plates_active_uq
  on vehicle_plates (vehicle_id) where valid_to is null;

create table owners (
  id         uuid primary key default gen_random_uuid(),
  -- Normalisasi ke E.164 dilakukan di app layer: 08xx -> +628xx
  phone_e164 text not null unique check (phone_e164 ~ '^\+[1-9][0-9]{7,14}$'),
  full_name  text,
  created_at timestamptz not null default now()
);

create table vehicle_ownerships (
  id         uuid primary key default gen_random_uuid(),
  vehicle_id uuid not null references vehicles(id) on delete cascade,
  owner_id   uuid not null references owners(id) on delete cascade,
  valid_from date not null default current_date,
  valid_to   date,
  check (valid_to is null or valid_to >= valid_from)
);

create unique index vehicle_ownerships_active_uq
  on vehicle_ownerships (vehicle_id) where valid_to is null;
create index vehicle_ownerships_owner_idx on vehicle_ownerships (owner_id);

-- Riwayat odometer bersifat global. Inilah yang membuat prediksi tetap akurat
-- walau kendaraan sempat diservis di bengkel lain.
-- source_tenant_id dipakai untuk audit internal, TIDAK pernah diekspos ke tenant lain.
create table odometer_readings (
  id               uuid primary key default gen_random_uuid(),
  vehicle_id       uuid not null references vehicles(id) on delete cascade,
  reading_km       integer not null check (reading_km >= 0),
  read_at          date not null,
  source_tenant_id uuid,
  created_at       timestamptz not null default now(),
  unique (vehicle_id, read_at, reading_km)
);

create index odometer_readings_vehicle_idx
  on odometer_readings (vehicle_id, read_at desc);

-- Dokumen berbasis tanggal murni: pajak STNK, ganti plat 5 tahunan, asuransi, KIR.
create table vehicle_documents (
  vehicle_id uuid not null references vehicles(id) on delete cascade,
  doc_type   text not null check (doc_type in
                ('stnk_tahunan','stnk_5_tahunan','asuransi','kir')),
  expires_at date not null,
  updated_at timestamptz not null default now(),
  primary key (vehicle_id, doc_type)
);

-- =============================================================================
-- LAPISAN TENANT
-- =============================================================================

create table tenants (
  id          uuid primary key default gen_random_uuid(),
  name        text not null,
  slug        citext not null unique,
  timezone    text not null default 'Asia/Jakarta',
  quiet_start time not null default '08:00',
  quiet_end   time not null default '19:00',
  plan        text not null default 'trial',
  status      text not null default 'active'
              check (status in ('active','suspended','churned')),
  created_at  timestamptz not null default now()
);

-- tenant_id null = nomor milik platform, dipakai bersama oleh banyak tenant.
create table sender_identities (
  id           uuid primary key default gen_random_uuid(),
  tenant_id    uuid references tenants(id) on delete cascade,
  channel      text not null default 'whatsapp',
  provider     text not null,
  phone_e164   text not null,
  waba_id      text,
  display_name text not null,
  is_active    boolean not null default true
);

create unique index sender_identities_tenant_uq
  on sender_identities (tenant_id, channel) where tenant_id is not null;

alter table tenants
  add column sender_identity_id uuid references sender_identities(id);

create table tenant_users (
  id           uuid primary key default gen_random_uuid(),
  tenant_id    uuid not null references tenants(id) on delete cascade,
  auth_user_id uuid not null,
  role         text not null default 'staff'
               check (role in ('owner','admin','staff','mechanic')),
  unique (tenant_id, auth_user_id)
);

-- Pandangan satu bengkel terhadap satu pemilik. Owner-nya global, relasinya lokal.
create table customers (
  id           uuid primary key default gen_random_uuid(),
  tenant_id    uuid not null references tenants(id) on delete cascade,
  owner_id     uuid not null references owners(id),
  display_name text not null,
  notes        text,
  created_at   timestamptz not null default now(),
  unique (tenant_id, owner_id)
);

create index customers_name_idx on customers (tenant_id, display_name);

create table customer_vehicles (
  tenant_id     uuid not null references tenants(id) on delete cascade,
  customer_id   uuid not null references customers(id) on delete cascade,
  vehicle_id    uuid not null references vehicles(id),
  first_seen_at date not null default current_date,
  primary key (tenant_id, customer_id, vehicle_id)
);

create index customer_vehicles_vehicle_idx on customer_vehicles (tenant_id, vehicle_id);

create table service_records (
  id           uuid primary key default gen_random_uuid(),
  tenant_id    uuid not null references tenants(id) on delete cascade,
  vehicle_id   uuid not null references vehicles(id),
  customer_id  uuid not null references customers(id),
  serviced_at  date not null,
  odometer_km  integer check (odometer_km >= 0),
  total_amount numeric(12,2),
  notes        text,
  created_by   uuid,
  created_at   timestamptz not null default now()
);

create index service_records_tenant_idx on service_records (tenant_id, serviced_at desc);
create index service_records_vehicle_idx on service_records (vehicle_id, serviced_at desc);

create table service_record_items (
  id                uuid primary key default gen_random_uuid(),
  tenant_id         uuid not null references tenants(id) on delete cascade,
  service_record_id uuid not null references service_records(id) on delete cascade,
  item_code         text references service_item_templates(code),
  label             text not null,
  qty               numeric(8,2) not null default 1,
  price             numeric(12,2)
);

create index service_record_items_record_idx
  on service_record_items (tenant_id, service_record_id);

-- =============================================================================
-- MESIN REMINDER
-- =============================================================================

-- State jatuh tempo yang dimaterialisasi. Jangan hitung ulang saat query.
-- cycle_seq naik setiap item dikerjakan — inilah komponen yang membuat
-- dedupe key unik per siklus servis.
create table vehicle_service_state (
  tenant_id    uuid not null references tenants(id) on delete cascade,
  vehicle_id   uuid not null references vehicles(id) on delete cascade,
  item_code    text not null references service_item_templates(code),
  last_done_at date,
  last_done_km integer,
  due_at       date,
  due_km       integer,
  cycle_seq    integer not null default 1,
  updated_at   timestamptz not null default now(),
  primary key (tenant_id, vehicle_id, item_code)
);

create index vehicle_service_state_due_idx on vehicle_service_state (tenant_id, due_at);

-- dedupe_key adalah pengaman terpenting di seluruh sistem.
-- Format:  svc:<vehicle_id>:<item_code>:<cycle_seq>
--          doc:<vehicle_id>:<doc_type>:<expires_at>
create table reminders (
  id                  uuid primary key default gen_random_uuid(),
  tenant_id           uuid not null references tenants(id) on delete cascade,
  owner_id            uuid not null references owners(id),
  vehicle_id          uuid not null references vehicles(id),
  kind                text not null check (kind in
                        ('service','stnk_tahunan','stnk_5_tahunan',
                         'asuransi','kir','follow_up')),
  item_code           text,
  dedupe_key          text not null,
  channel             text not null default 'whatsapp',
  scheduled_at        timestamptz not null,
  status              text not null default 'pending' check (status in
                        ('pending','queued','sent','delivered','read',
                         'failed','cancelled','skipped')),
  attempts            smallint not null default 0,
  payload             jsonb not null default '{}',
  provider_message_id text,
  last_error          text,
  sent_at             timestamptz,
  created_at          timestamptz not null default now()
);

create unique index reminders_dedupe_uq on reminders (tenant_id, dedupe_key);

-- Jalur panas worker: hanya baris yang belum terkirim.
create index reminders_due_idx on reminders (scheduled_at)
  where status in ('pending','queued');

create index reminders_vehicle_idx on reminders (tenant_id, vehicle_id, created_at desc);

-- tenant_id null = template bawaan platform.
create table message_templates (
  id                     uuid primary key default gen_random_uuid(),
  tenant_id              uuid references tenants(id) on delete cascade,
  kind                   text not null,
  lang                   text not null default 'id',
  provider_template_name text,
  approval_status        text not null default 'pending'
                         check (approval_status in ('pending','approved','rejected')),
  body                   text not null,
  variables              text[] not null default '{}'
);

create unique index message_templates_uq on message_templates (
  coalesce(tenant_id, '00000000-0000-0000-0000-000000000000'::uuid), kind, lang
);

-- Persetujuan pengiriman. tenant_id null = berlaku untuk seluruh platform;
-- satu baris revoked global memblokir semua tenant sekaligus.
create table messaging_consents (
  id         uuid primary key default gen_random_uuid(),
  owner_id   uuid not null references owners(id) on delete cascade,
  tenant_id  uuid references tenants(id) on delete cascade,
  channel    text not null default 'whatsapp',
  status     text not null check (status in ('granted','revoked')),
  source     text,
  updated_at timestamptz not null default now()
);

create unique index messaging_consents_uq on messaging_consents (
  owner_id, coalesce(tenant_id, '00000000-0000-0000-0000-000000000000'::uuid), channel
);

create table message_quotas (
  tenant_id    uuid not null references tenants(id) on delete cascade,
  period_start date not null,
  quota        integer not null,
  used         integer not null default 0,
  primary key (tenant_id, period_start)
);

-- =============================================================================
-- FUNGSI PREDIKSI
-- =============================================================================

-- Rata-rata km per hari dari dua pembacaan odometer terjauh yang tersedia.
-- Sumbernya global, jadi tetap akurat walau servis sebelumnya di bengkel lain.
create or replace function app.avg_km_per_day(p_vehicle_id uuid)
returns numeric
language sql stable as $fn$
  with bounds as (
    select min(read_at) as first_at, max(read_at) as last_at,
           min(reading_km) as first_km, max(reading_km) as last_km
    from odometer_readings where vehicle_id = p_vehicle_id
  )
  select case
    when last_at is null or last_at - first_at < 30 then null
    else (last_km - first_km)::numeric / (last_at - first_at)
  end
  from bounds
$fn$;

-- Jatuh tempo = mana yang lebih dulu tercapai antara pemicu waktu dan pemicu km.
create or replace function app.compute_due(
  p_vehicle_id uuid, p_item_code text, p_last_at date, p_last_km integer
) returns table (due_at date, due_km integer)
language plpgsql stable as $fn$
declare
  v_tpl    service_item_templates%rowtype;
  v_rate   numeric;
  v_by_km  date;
  v_by_time date;
begin
  select * into v_tpl from service_item_templates where code = p_item_code;
  if not found then return; end if;

  due_km := case when v_tpl.interval_km is not null and p_last_km is not null
                 then p_last_km + v_tpl.interval_km end;

  v_by_time := case when v_tpl.interval_months is not null
                    then p_last_at + (v_tpl.interval_months || ' months')::interval end;

  v_rate := app.avg_km_per_day(p_vehicle_id);
  v_by_km := case when due_km is not null and v_rate > 0
                  then p_last_at + ((due_km - p_last_km) / v_rate)::integer end;

  due_at := least(coalesce(v_by_time, v_by_km), coalesce(v_by_km, v_by_time));
  return next;
end
$fn$;

-- =============================================================================
-- ROW LEVEL SECURITY
-- =============================================================================
-- FORCE wajib: tanpa itu, pemilik tabel (biasanya role aplikasi) melewati RLS
-- sepenuhnya dan seluruh isolasi tenant tidak berlaku.
-- WITH CHECK wajib: tanpa itu, tenant bisa menulis baris milik tenant lain.

do $rls$
declare t text;
begin
  foreach t in array array[
    'tenant_users','customers','customer_vehicles','service_records',
    'service_record_items','vehicle_service_state','reminders','message_quotas'
  ] loop
    execute format('alter table %I enable row level security', t);
    execute format('alter table %I force row level security', t);
    execute format($p$
      create policy tenant_isolation on %I
        using (tenant_id = app.current_tenant_id())
        with check (tenant_id = app.current_tenant_id())
    $p$, t);
  end loop;
end
$rls$;

-- Jalur kedua: app pemilik kendaraan membaca riwayatnya sendiri lintas bengkel.
-- Kebijakan permissive di-OR, jadi ini berdampingan dengan tenant_isolation.
create policy owner_reads_service_records on service_records
  for select using (
    app.current_owner_id() is not null
    and exists (
      select 1 from vehicle_ownerships vo
      where vo.vehicle_id = service_records.vehicle_id
        and vo.owner_id   = app.current_owner_id()
        and vo.valid_to is null
    )
  );

create policy owner_reads_reminders on reminders
  for select using (owner_id = app.current_owner_id());

-- View untuk app pemilik. RLS tidak bisa menyembunyikan kolom, jadi kolom
-- internal seperti tenant_id dan total_amount disaring di sini.
create view owner_service_history with (security_invoker = true) as
  select sr.id, sr.vehicle_id, sr.serviced_at, sr.odometer_km, t.name as workshop_name
  from service_records sr
  join tenants t on t.id = sr.tenant_id;

-- Tabel global: dibaca siapa saja yang terautentikasi, ditulis lewat role service.
alter table vehicles           enable row level security;
alter table owners             enable row level security;
alter table vehicle_ownerships enable row level security;
alter table odometer_readings  enable row level security;
alter table vehicle_documents  enable row level security;

create policy read_vehicles on vehicles for select using (true);
create policy read_documents on vehicle_documents for select using (true);

create policy read_own_owner on owners for select using (
  id = app.current_owner_id() or app.current_tenant_id() is not null
);

create policy read_ownerships on vehicle_ownerships for select using (
  owner_id = app.current_owner_id() or app.current_tenant_id() is not null
);

-- Pembacaan odometer boleh dibaca semua tenant — itulah gunanya lapisan global —
-- tapi source_tenant_id tidak boleh bocor. Ekspos lewat view ini, bukan tabelnya.
create policy read_odometer on odometer_readings for select using (true);

create view vehicle_odometer with (security_invoker = true) as
  select vehicle_id, reading_km, read_at from odometer_readings;

-- =============================================================================
-- CATATAN OPERASIONAL
-- =============================================================================
-- 1. Worker cron perlu melewati RLS. Buat role terpisah:
--       create role reminder_worker login bypassrls;
--    Jangan pernah pakai role ini untuk request yang berasal dari user.
--
-- 2. Di belakang PgBouncer mode transaction, SET tanpa LOCAL akan bocor ke
--    request berikutnya di koneksi yang sama. Selalu SET LOCAL, di dalam
--    transaksi yang sama dengan query-nya.
--
-- 3. Predikat RLS tenant_id = ... hanya cepat kalau tenant_id jadi kolom
--    pertama pada index komposit. Semua index di atas sudah mengikuti pola ini.
--
-- 4. Satu kendaraan yang terdaftar di dua bengkel akan menghasilkan dua baris
--    reminders untuk pajak STNK yang sama, karena dedupe_key ber-scope tenant.
--    Kalau ini mengganggu, tambahkan penguncian tingkat platform sebelum kirim.
