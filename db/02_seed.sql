merge into ocd_roles t using (
  select 'PROJECT_ADMIN' role_code, 'Project administrator' role_name, 'Manages users, environments and project settings' description from dual union all
  select 'DEVELOPER', 'Developer', 'Refreshes metadata, creates versions and reviews, deploys to DEV' from dual union all
  select 'REVIEWER', 'Reviewer', 'Approves or rejects changes made by other people' from dual union all
  select 'RELEASE_MANAGER', 'Release manager', 'Deploys to TEST and PROD and promotes lookup values' from dual union all
  select 'VIEWER', 'Viewer', 'Reads and downloads artifacts' from dual
) s on (t.role_code = s.role_code)
when not matched then insert values (s.role_code, s.role_name, s.description);
commit;
