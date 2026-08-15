-- =============================================================================
-- Data contoh untuk pengembangan & pengujian.
-- Skenario intinya: SATU kendaraan diservis di DUA bengkel berbeda — itulah
-- yang membedakan KATUP dari aplikasi bengkel biasa.
-- =============================================================================

insert into service_item_templates (code, label, category, interval_km, interval_months, sort_order)
values ('oli_mesin',  'Ganti oli mesin',   'both',  4000,    6, 10),
       ('oli_gardan', 'Ganti oli gardan',  'motor', 12000,   12, 20),
       ('kampas_rem', 'Ganti kampas rem',  'both',  20000, null, 30),
       ('aki',        'Ganti aki',         'both',   null,   24, 40),
       ('tune_up',    'Tune up',           'mobil', 10000,   12, 50)
on conflict (code) do nothing;

insert into tenants (id, name, slug) values
  ('11111111-1111-1111-1111-111111111111','Bengkel Maju Jaya','maju-jaya'),
  ('22222222-2222-2222-2222-222222222222','Bengkel Sinar Motor','sinar-motor')
on conflict do nothing;

insert into owners (id, phone_e164, full_name) values
  ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa','+628111111111','Budi Santoso'),
  ('bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb','+628222222222','Siti Rahayu')
on conflict do nothing;

insert into vehicles (id, vin, category, build_year) values
  ('cccccccc-cccc-cccc-cccc-cccccccccccc','MH1JB9119EK000001','motor',2019)
on conflict do nothing;

insert into vehicle_plates (vehicle_id, plate_number, valid_from) values
  ('cccccccc-cccc-cccc-cccc-cccccccccccc','B1234XYZ','2019-05-01')
on conflict do nothing;

insert into vehicle_ownerships (vehicle_id, owner_id, valid_from) values
  ('cccccccc-cccc-cccc-cccc-cccccccccccc','aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa','2019-05-01')
on conflict do nothing;

-- Budi dikenal oleh kedua bengkel, dengan customer_id yang berbeda di masing-masing.
insert into customers (id, tenant_id, owner_id, display_name) values
  ('dddddddd-dddd-dddd-dddd-dddddddddddd','11111111-1111-1111-1111-111111111111',
   'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa','Pak Budi'),
  ('eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee','22222222-2222-2222-2222-222222222222',
   'aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa','Budi S.')
on conflict do nothing;

insert into customer_vehicles (tenant_id, customer_id, vehicle_id, first_seen_at) values
  ('11111111-1111-1111-1111-111111111111','dddddddd-dddd-dddd-dddd-dddddddddddd',
   'cccccccc-cccc-cccc-cccc-cccccccccccc','2026-01-10'),
  ('22222222-2222-2222-2222-222222222222','eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee',
   'cccccccc-cccc-cccc-cccc-cccccccccccc','2026-04-10')
on conflict do nothing;

-- Januari di Maju Jaya, April di Sinar Motor.
insert into service_records (tenant_id, vehicle_id, customer_id, serviced_at, odometer_km, total_amount) values
  ('11111111-1111-1111-1111-111111111111','cccccccc-cccc-cccc-cccc-cccccccccccc',
   'dddddddd-dddd-dddd-dddd-dddddddddddd','2026-01-10',10000,250000),
  ('22222222-2222-2222-2222-222222222222','cccccccc-cccc-cccc-cccc-cccccccccccc',
   'eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee','2026-04-10',14000,300000)
on conflict do nothing;

-- Odometer global: inilah yang bikin prediksi tetap benar walau servisnya pindah bengkel.
insert into odometer_readings (vehicle_id, reading_km, read_at, source_tenant_id) values
  ('cccccccc-cccc-cccc-cccc-cccccccccccc',10000,'2026-01-10','11111111-1111-1111-1111-111111111111'),
  ('cccccccc-cccc-cccc-cccc-cccccccccccc',14000,'2026-04-10','22222222-2222-2222-2222-222222222222')
on conflict do nothing;

insert into vehicle_documents (vehicle_id, doc_type, expires_at) values
  ('cccccccc-cccc-cccc-cccc-cccccccccccc','stnk_tahunan','2026-09-30')
on conflict do nothing;

insert into messaging_consents (owner_id, tenant_id, channel, status, source) values
  ('aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa','11111111-1111-1111-1111-111111111111',
   'whatsapp','granted','pendaftaran servis')
on conflict do nothing;

insert into reminders (tenant_id, owner_id, vehicle_id, kind, item_code, dedupe_key, scheduled_at) values
  ('11111111-1111-1111-1111-111111111111','aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa',
   'cccccccc-cccc-cccc-cccc-cccccccccccc','service','oli_mesin',
   'svc:cccccccc-cccc-cccc-cccc-cccccccccccc:oli_mesin:1','2026-07-10 09:00+07')
on conflict do nothing;
