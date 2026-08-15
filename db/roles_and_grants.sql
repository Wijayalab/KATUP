-- =============================================================================
-- Role & privilege — dijalankan SETELAH semua migrasi.
--
-- Dipisah dari migrasi karena role bersifat cluster-wide (bukan per-database),
-- dan karena batasan per-kolom di bawah harus datang sesudah GRANT borongan.
-- Aman dijalankan berulang.
-- =============================================================================

-- katup_app  : role untuk request user. RLS BERLAKU untuk role ini.
-- katup_worker: role cron pengirim reminder. Melewati RLS — jangan sekali-kali
--               dipakai untuk request yang berasal dari user.
do $$
begin
  begin create role katup_app    nologin; exception when duplicate_object then null; end;
  begin create role katup_worker nologin bypassrls; exception when duplicate_object then null; end;
end $$;

grant usage on schema public, app to katup_app, katup_worker;

grant select, insert, update, delete on all tables    in schema public to katup_app;
grant usage,  select                 on all sequences in schema public to katup_app;
grant execute on all functions in schema app to katup_app;

grant select, insert, update, delete on all tables    in schema public to katup_worker;
grant usage,  select                 on all sequences in schema public to katup_worker;
grant execute on all functions in schema app to katup_worker;

-- -----------------------------------------------------------------------------
-- F6 — RLS tidak bisa menyembunyikan KOLOM. View vehicle_odometer tidak
-- melindungi apa pun selama tabel dasarnya masih bisa di-SELECT penuh:
-- siapa pun tinggal `select source_tenant_id from odometer_readings`.
-- Yang benar-benar menutup kolom itu hak akses per-kolom di bawah.
--
-- katup_worker sengaja tetap penuh: audit internal memang butuh kolom itu.
-- -----------------------------------------------------------------------------
revoke select on odometer_readings from katup_app;
grant  select (vehicle_id, reading_km, read_at) on odometer_readings to katup_app;

-- Tabel yang ditulis hanya oleh platform, bukan oleh tenant.
revoke insert, update, delete on vehicle_models, service_item_templates from katup_app;

-- Objek yang dibuat kemudian ikut terhibahkan otomatis.
alter default privileges in schema public
  grant select, insert, update, delete on tables to katup_app, katup_worker;
alter default privileges in schema app
  grant execute on functions to katup_app, katup_worker;
