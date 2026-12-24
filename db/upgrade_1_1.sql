-- Upgrades a database installed before the lookup approval rule. Run once, as the application schema,
-- from inside the db/ folder: @upgrade_1_1.sql   Then import the application again.
set define off
whenever sqlerror exit failure rollback
alter table ocd_lookup_migrations add (
  approval_status varchar2(20) default 'NONE' not null
                  check (approval_status in ('NONE','PENDING','APPROVED','CHANGES_REQUESTED')),
  submitted_by  number references ocd_users,
  submitted_at  timestamp with time zone,
  decided_by    number references ocd_users,
  decided_at    timestamp with time zone,
  decision_note varchar2(4000 char)
);
alter table ocd_lookup_migration_rows add (changed_by number references ocd_users);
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
prompt OIC CD Tool database upgraded.
