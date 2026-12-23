-- OIC CD Tool - database installation. Run as the application schema, from inside the db/ folder:
--   @install.sql
-- Needs: grant execute on sys.dbms_crypto to <schema>;
set define off
whenever sqlerror exit failure rollback
@@01_tables.sql
@@02_seed.sql
@@packages/ocd_sec.pks
@@packages/ocd_admin.pks
@@packages/ocd_oauth.pks
@@packages/ocd_oic.pks
@@packages/ocd_sync.pks
@@packages/ocd_snapshot.pks
@@packages/ocd_diff.pks
@@packages/ocd_review.pks
@@packages/ocd_deploy.pks
@@packages/ocd_lookup.pks
@@packages/ocd_sec.pkb
@@packages/ocd_admin.pkb
@@packages/ocd_oauth.pkb
@@packages/ocd_oic.pkb
@@packages/ocd_sync.pkb
@@packages/ocd_snapshot.pkb
@@packages/ocd_diff.pkb
@@packages/ocd_review.pkb
@@packages/ocd_deploy.pkb
@@packages/ocd_lookup.pkb
@@03_views.sql
@@04_ords.sql

prompt Checking for invalid objects...
declare
  l_bad number;
begin
  select count(*) into l_bad from user_objects where object_name like 'OCD%' and status <> 'VALID';
  if l_bad > 0 then
    raise_application_error(-20000, 'Installation failed: ' || l_bad || ' invalid object(s). See user_errors.');
  end if;
end;
/
prompt OIC CD Tool database installed.
