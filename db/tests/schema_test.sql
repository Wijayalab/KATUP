-- =============================================================================
-- Uji skema KATUP: isolasi tenant, jalur app pemilik, dedupe, dan prediksi.
--
-- Dijalankan sebagai SUPERUSER, tapi setiap uji RLS memakai SET LOCAL ROLE
-- katup_app. Ini penting: superuser MELEWATI RLS tanpa syarat, jadi uji RLS
-- yang dijalankan sebagai postgres tidak membuktikan apa pun.
--
-- Keluar dengan status != 0 kalau ada yang FAIL (lihat blok terakhir).
-- =============================================================================
\pset pager off
\set ON_ERROR_STOP on

create temp table test_result (
  seq    serial,
  name   text,
  passed boolean,
  detail text
);

-- Tabel ini ditulis dari dalam blok yang sudah SET LOCAL ROLE katup_app,
-- jadi role tersebut harus boleh menulisnya.
grant insert, select on test_result to public;
grant usage on sequence test_result_seq_seq to public;

create or replace function pg_temp.check(p_name text, p_cond boolean, p_detail text default null)
returns void language plpgsql as $$
begin
  insert into test_result (name, passed, detail) values (p_name, p_cond, p_detail);
end $$;

-- =============================================================================
-- Isolasi tenant
-- =============================================================================
do $$
declare n int; blocked boolean := false;
begin
  set local role katup_app;
  set local app.tenant_id = '11111111-1111-1111-1111-111111111111';

  select count(*) into n from service_records;
  perform pg_temp.check('tenant hanya melihat service_record miliknya', n = 1, 'count='||n);

  select count(*) into n from customers;
  perform pg_temp.check('tenant hanya melihat customer miliknya', n = 1, 'count='||n);

  begin
    insert into service_records (tenant_id, vehicle_id, customer_id, serviced_at)
    values ('22222222-2222-2222-2222-222222222222','cccccccc-cccc-cccc-cccc-cccccccccccc',
            'eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee','2026-05-01');
  exception when insufficient_privilege then blocked := true;
  end;
  perform pg_temp.check('WITH CHECK menolak insert lintas tenant', blocked);
end $$;

-- F8: customer_id milik tenant lain tidak boleh dipakai
do $$
declare blocked boolean := false;
begin
  set local role katup_app;
  set local app.tenant_id = '11111111-1111-1111-1111-111111111111';
  begin
    insert into service_records (tenant_id, vehicle_id, customer_id, serviced_at)
    values ('11111111-1111-1111-1111-111111111111','cccccccc-cccc-cccc-cccc-cccccccccccc',
            'eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee','2026-05-01');
  exception when foreign_key_violation then blocked := true;
  end;
  perform pg_temp.check('FK komposit menolak customer_id lintas tenant', blocked);
end $$;

-- F1: tabel yang dulu tanpa RLS
do $$
declare blocked_t boolean := false; blocked_c boolean := false; n int;
begin
  set local role katup_app;
  set local app.tenant_id = '11111111-1111-1111-1111-111111111111';

  begin
    update tenants set plan = 'diretas' where slug = 'sinar-motor';
    if not found then blocked_t := true; end if;
  exception when insufficient_privilege then blocked_t := true;
  end;
  perform pg_temp.check('tenant tidak bisa mengubah baris tenant lain', blocked_t);

  begin
    insert into messaging_consents (owner_id, tenant_id, channel, status)
    values ('bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb','22222222-2222-2222-2222-222222222222',
            'whatsapp','revoked');
  exception when insufficient_privilege then blocked_c := true;
  end;
  perform pg_temp.check('tenant tidak bisa mencabut consent tenant lain', blocked_c);

  select count(*) into n from tenants;
  perform pg_temp.check('tenant hanya melihat dirinya di tabel tenants', n = 1, 'count='||n);

  -- Pengetatan read_ownerships tidak boleh membutakan bengkel terhadap
  -- kepemilikan kendaraan yang memang ditanganinya.
  select count(*) into n from vehicle_ownerships;
  perform pg_temp.check('tenant tetap melihat kepemilikan kendaraan garapannya',
                        n = 1, 'count='||n);
end $$;

-- =============================================================================
-- Kerahasiaan kolom & PII
-- =============================================================================
do $$
declare denied boolean := false; visible text; n int;
begin
  set local role katup_app;
  set local app.tenant_id = '11111111-1111-1111-1111-111111111111';

  begin
    perform source_tenant_id from odometer_readings limit 1;
  exception when insufficient_privilege then denied := true;
  end;
  perform pg_temp.check('source_tenant_id tidak bisa dibaca tenant', denied);

  select count(*) into n from vehicle_odometer;
  perform pg_temp.check('view vehicle_odometer tetap bisa dipakai', n = 2, 'rows='||n);

  select string_agg(full_name, ', ' order by full_name) into visible from owners;
  perform pg_temp.check('tenant hanya melihat owner yang jadi pelanggannya',
                        visible = 'Budi Santoso', 'terlihat: '||coalesce(visible,'(kosong)'));
end $$;

-- =============================================================================
-- Jalur app pemilik kendaraan
-- =============================================================================
do $$
declare n int; workshops text;
begin
  set local role katup_app;
  set local app.owner_id = 'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa';

  select count(*) into n from service_records;
  perform pg_temp.check('pemilik melihat riwayat dari kedua bengkel', n = 2, 'count='||n);

  select string_agg(workshop_name, ', ' order by serviced_at) into workshops
  from owner_service_history;
  perform pg_temp.check('owner_service_history menampilkan nama bengkel',
                        workshops = 'Bengkel Maju Jaya, Bengkel Sinar Motor',
                        coalesce(workshops,'(kosong)'));

  select count(*) into n from reminders;
  perform pg_temp.check('pemilik melihat reminder miliknya', n = 1, 'count='||n);
end $$;

do $$
declare n int;
begin
  set local role katup_app;
  set local app.owner_id = 'bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb';
  select count(*) into n from service_records;
  perform pg_temp.check('pemilik lain tidak melihat apa pun', n = 0, 'count='||n);
end $$;

do $$
declare n int;
begin
  set local role katup_app;   -- tanpa tenant_id, tanpa owner_id
  select count(*) into n from service_records;
  perform pg_temp.check('tanpa konteks: tidak ada baris yang terlihat', n = 0, 'count='||n);
end $$;

-- =============================================================================
-- Dedupe reminder
-- =============================================================================
do $$
declare dup boolean := false;
begin
  begin
    insert into reminders (tenant_id, owner_id, vehicle_id, kind, item_code, dedupe_key, scheduled_at)
    values ('11111111-1111-1111-1111-111111111111','aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa',
            'cccccccc-cccc-cccc-cccc-cccccccccccc','service','oli_mesin',
            'svc:cccccccc-cccc-cccc-cccc-cccccccccccc:oli_mesin:1','2026-07-11 09:00+07');
  exception when unique_violation then dup := true;
  end;
  perform pg_temp.check('dedupe_key mencegah reminder ganda', dup);
end $$;

-- Siklus berikutnya (cycle_seq naik) harus boleh masuk.
do $$
declare ok boolean := false;
begin
  insert into reminders (tenant_id, owner_id, vehicle_id, kind, item_code, dedupe_key, scheduled_at)
  values ('11111111-1111-1111-1111-111111111111','aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa',
          'cccccccc-cccc-cccc-cccc-cccccccccccc','service','oli_mesin',
          'svc:cccccccc-cccc-cccc-cccc-cccccccccccc:oli_mesin:2','2026-11-10 09:00+07');
  ok := true;
  perform pg_temp.check('siklus servis berikutnya tetap bisa dijadwalkan', ok);
end $$;

-- =============================================================================
-- Prediksi jatuh tempo
-- =============================================================================
do $$
declare r numeric; d record;
begin
  select app.avg_km_per_day('cccccccc-cccc-cccc-cccc-cccccccccccc') into r;
  perform pg_temp.check('laju km/hari terhitung dari odometer global',
                        round(r,2) = 44.44, 'km/day='||round(r,2));

  -- 4000 km @ ~44 km/hari = ~90 hari (Juli), lebih cepat dari 6 bulan (Oktober).
  select * into d from app.compute_due('cccccccc-cccc-cccc-cccc-cccccccccccc','oli_mesin','2026-04-10',14000);
  perform pg_temp.check('pemicu km menang atas pemicu waktu',
                        d.due_at = '2026-07-09'::date and d.due_km = 18000,
                        'due_at='||d.due_at||' due_km='||d.due_km);

  -- Item berbasis waktu saja.
  select * into d from app.compute_due('cccccccc-cccc-cccc-cccc-cccccccccccc','aki','2026-04-10',14000);
  perform pg_temp.check('item waktu-saja: due_km null, due_at terisi',
                        d.due_km is null and d.due_at = '2028-04-10'::date,
                        'due_at='||d.due_at);

  select * into d from app.compute_due('cccccccc-cccc-cccc-cccc-cccccccccccc','tidak_ada','2026-04-10',14000);
  perform pg_temp.check('item_code tak dikenal tidak menghasilkan baris', d is null);
end $$;

-- F5: item km-saja pada kendaraan tanpa histori odometer tetap dapat due_at
do $$
declare d record;
begin
  insert into vehicles (id, vin, category) values
    ('99990000-0000-0000-0000-000000000001','TESTVIN9991','motor');
  select * into d from app.compute_due('99990000-0000-0000-0000-000000000001','kampas_rem','2026-04-10',14000);
  perform pg_temp.check('item km-saja tanpa odometer tetap punya due_at',
                        d.due_at is not null,
                        'due_at='||coalesce(d.due_at::text,'NULL'));
end $$;

-- F12: typo ditolak di pintu masuk, dan koreksi tetap mungkin
do $$
declare r numeric; d record; blocked boolean := false;
begin
  insert into vehicles (id, vin, category) values
    ('99990000-0000-0000-0000-000000000002','TESTVIN9992','mobil');
  insert into odometer_readings (vehicle_id, reading_km, read_at) values
    ('99990000-0000-0000-0000-000000000002', 50000, '2026-01-01');

  -- 53000 keliru diketik 530000: lonjakan mustahil, harus ditolak sekarang juga.
  begin
    insert into odometer_readings (vehicle_id, reading_km, read_at) values
      ('99990000-0000-0000-0000-000000000002', 530000, '2026-02-01');
  exception when check_violation then blocked := true;
  end;
  perform pg_temp.check('typo (lonjakan mustahil) ditolak saat input', blocked);

  -- Angka yang benar masuk seperti biasa.
  insert into odometer_readings (vehicle_id, reading_km, read_at) values
    ('99990000-0000-0000-0000-000000000002', 53000, '2026-03-01');

  select app.avg_km_per_day('99990000-0000-0000-0000-000000000002') into r;
  perform pg_temp.check('laju tetap wajar', r between 40 and 60, 'km/day='||round(r,2));

  select * into d from app.compute_due('99990000-0000-0000-0000-000000000002','oli_mesin','2026-03-01',53000);
  perform pg_temp.check('jatuh tempo tidak jatuh di hari servis',
                        d.due_at > '2026-03-01'::date, 'due_at='||d.due_at);
end $$;

-- F12: mundur ditolak tanpa flag, diterima sebagai koreksi
do $$
declare blocked boolean := false; accepted boolean := false;
begin
  begin
    insert into odometer_readings (vehicle_id, reading_km, read_at)
    values ('cccccccc-cccc-cccc-cccc-cccccccccccc', 9, '2026-05-01');
  exception when check_violation then blocked := true;
  end;
  perform pg_temp.check('odometer mundur ditolak tanpa penanda koreksi', blocked);

  -- Panel meter diganti: harus tetap bisa dicatat, kalau tidak kendaraan ini
  -- tidak akan pernah bisa diperbarui lagi.
  insert into odometer_readings (vehicle_id, reading_km, read_at, is_correction)
  values ('cccccccc-cccc-cccc-cccc-cccccccccccc', 9, '2026-05-01', true);
  accepted := true;
  perform pg_temp.check('ganti panel meter bisa dicatat sebagai koreksi', accepted);
end $$;

-- avg_km_per_day tetap tahan banting untuk data lama yang sudah terlanjur kotor
-- (trigger dimatikan sesaat untuk meniru baris yang masuk sebelum 0002).
do $$
declare r numeric;
begin
  insert into vehicles (id, vin, category) values
    ('99990000-0000-0000-0000-000000000003','TESTVIN9993','mobil');
  alter table odometer_readings disable trigger odometer_readings_sane;
  insert into odometer_readings (vehicle_id, reading_km, read_at) values
    ('99990000-0000-0000-0000-000000000003',  50000, '2026-01-01'),
    ('99990000-0000-0000-0000-000000000003', 530000, '2026-02-01'),
    ('99990000-0000-0000-0000-000000000003',  53000, '2026-03-01');
  alter table odometer_readings enable trigger odometer_readings_sane;

  select app.avg_km_per_day('99990000-0000-0000-0000-000000000003') into r;
  perform pg_temp.check('data lama yang sudah kotor tetap menghasilkan laju wajar',
                        r between 40 and 60, 'km/day='||round(r,2));
end $$;

-- =============================================================================
-- Plat nomor
-- =============================================================================
do $$
declare cache citext; blocked boolean := false;
begin
  -- Urutannya wajib: tutup plat lama dulu, baru pasang yang baru.
  -- vehicle_plates_active_uq memang melarang dua plat aktif sekaligus.
  update vehicle_plates set valid_to = '2026-05-31'
   where vehicle_id = 'cccccccc-cccc-cccc-cccc-cccccccccccc' and plate_number = 'B1234XYZ';

  insert into vehicle_plates (vehicle_id, plate_number, valid_from)
  values ('cccccccc-cccc-cccc-cccc-cccccccccccc','B9999ZZZ','2026-06-01');

  select plate_number into cache from vehicles where id='cccccccc-cccc-cccc-cccc-cccccccccccc';
  perform pg_temp.check('cache vehicles.plate_number ikut ter-update',
                        cache = 'B9999ZZZ', 'cache='||coalesce(cache::text,'NULL'));

  begin
    insert into vehicle_plates (vehicle_id, plate_number)
    values ('99990000-0000-0000-0000-000000000001','B9999ZZZ');
  exception when unique_violation then blocked := true;
  end;
  perform pg_temp.check('plat yang sama tidak bisa aktif di dua kendaraan', blocked);
end $$;

-- =============================================================================
-- Ringkasan — keluar dengan error kalau ada yang gagal
-- =============================================================================
select case when passed then 'PASS' else 'FAIL' end as hasil,
       rpad(name, 52) as uji,
       coalesce(detail,'') as detail
from test_result order by seq;

do $$
declare n_fail int; n_all int;
begin
  select count(*) filter (where not passed), count(*) into n_fail, n_all from test_result;
  if n_fail > 0 then
    raise exception '% dari % uji GAGAL', n_fail, n_all;
  end if;
  raise notice 'Semua % uji lulus.', n_all;
end $$;
