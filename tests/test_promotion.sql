-- Member management, deployment and lookup promotion tests.
-- Needs the whole application installed and mock/oic_mock.py listening on port 8765 of the database host.
-- Only touches organizations starting with T3 and users starting with t3_.
set define off
set serveroutput on size unlimited
whenever sqlerror exit failure rollback
declare
  c_mock     constant varchar2(100) := 'http://host.docker.internal:8765';
  c_password constant varchar2(30) := 'T3-Password-123';

  l_org number; l_org2 number; l_prj number; l_prj_other number; l_prj_org2 number;
  l_padmin number; l_dev number; l_rel number; l_rev number; l_view number; l_tmp number;
  l_dev_env number; l_prod_env number; l_org2_env number; l_test_env number;
  l_envs sys.odcinumberlist; l_snap_x number; l_snap_y number;
  l_s100 number; l_s101 number; l_bad number; l_lk_snap number; l_dep number; l_mig number; l_review number;
  l_art number; l_n number; l_row number; l_hash raw(64); l_backup number;
  l_json clob; l_zip blob; l_dummy clob;

  procedure t(p_ok boolean, p_label varchar2) is
  begin
    if not nvl(p_ok, false) then raise_application_error(-20999, 'FAIL ' || p_label); end if;
    dbms_output.put_line('ok ' || p_label);
  end;

  procedure sign_in(p_user varchar2) is
  begin
    dbms_session.set_identifier(p_user);
  end;

  -- The block must raise the given application error.
  procedure raises(p_block varchar2, p_code pls_integer, p_label varchar2) is
  begin
    begin
      execute immediate 'begin ' || p_block || ' end;';
    exception
      when others then
        if sqlcode != p_code then
          raise_application_error(-20999, 'FAIL ' || p_label || ': ' || sqlerrm);
        end if;
        dbms_output.put_line('ok ' || p_label);
        return;
    end;
    raise_application_error(-20999, 'FAIL ' || p_label || ': no error raised');
  end;

  procedure authorize(p_env number) is
    l_url varchar2(4000);
  begin
    commit;  -- start_authorization is autonomous and only sees committed memberships
    l_url := ocd_oauth.start_authorization(p_env);
    ocd_oauth.complete_authorization(regexp_substr(l_url, '[?&]state=([^&]+)', 1, 1, null, 1), 'anycode');
  end;

  function dep(p_id number) return ocd_deployments%rowtype is
    l_d ocd_deployments%rowtype;
  begin
    select * into l_d from ocd_deployments where deployment_id = p_id;
    return l_d;
  end;

  procedure check_dep(p_id number, p_status varchar2, p_action varchar2, p_label varchar2) is
    l_d ocd_deployments%rowtype := dep(p_id);
  begin
    if l_d.status != p_status or l_d.action != p_action or l_d.finished_at is null then
      raise_application_error(-20999, 'FAIL ' || p_label || ': ' || l_d.action || ' ' || l_d.status || ' '
                              || dbms_lob.substr(l_d.response, 1000, 1));
    end if;
    dbms_output.put_line('ok ' || p_label);
  end;

  -- Release manager submits the selection, reviewer approves it.
  procedure approve(p_mig number) is
  begin
    sign_in('t3_rel');
    ocd_lookup.submit(p_mig);
    sign_in('t3_rev');
    ocd_lookup.decide(p_mig, 'APPROVED');
    sign_in('t3_rel');
  end;

  -- Value of the second column for a key in a lookup of an environment; '<absent>' when the key is missing.
  function lookup_value(p_env number, p_lookup varchar2, p_key varchar2) return varchar2 is
    l_rows json_array_t;
    l_row  json_array_t;
  begin
    l_rows := json_object_t.parse(ocd_oic.get_json(p_env, '/lookups/' || p_lookup)).get_array('rows');
    for i in 0 .. l_rows.get_size - 1 loop
      l_row := treat(l_rows.get(i) as json_object_t).get_array('rowData');
      if l_row.get_string(0) = p_key then return l_row.get_string(1); end if;
    end loop;
    return '<absent>';
  end;

  procedure put_lookup(p_env number, p_lookup varchar2, p_rows varchar2) is
  begin
    l_dummy := ocd_oic.send_json(p_env, 'PUT', '/lookups/' || p_lookup,
      to_clob('{"name":"' || p_lookup || '","columns":["code","name"],"rows":' || p_rows || '}'));
  end;

  function approval_of(p_mig number) return varchar2 is
    l_s ocd_lookup_migrations.approval_status%type;
  begin
    select approval_status into l_s from ocd_lookup_migrations where migration_id = p_mig;
    return l_s;
  end;

  function row_no(p_mig number, p_key varchar2) return number is
    l_no number;
  begin
    select row_no into l_no from ocd_lookup_migration_rows where migration_id = p_mig and key_value = p_key;
    return l_no;
  end;

  function diff_of(p_mig number, p_key varchar2) return varchar2 is
    l_s varchar2(20);
  begin
    select diff_status into l_s from ocd_lookup_migration_rows where migration_id = p_mig and key_value = p_key;
    return l_s;
  end;

  function artifact(p_env number, p_type varchar2, p_identifier varchar2, p_version varchar2 default '-')
    return number is
    l_id number;
  begin
    select artifact_id into l_id from ocd_artifacts
     where env_id = p_env and artifact_type = p_type and identifier = p_identifier and oic_version = p_version
       and oic_project_code is null;
    return l_id;
  end;

  procedure cleanup is
  begin
    for p in (select p.project_id from ocd_projects p join ocd_organizations o on o.org_id = p.org_id
               where o.code like 'T3%') loop
      delete from ocd_lookup_migrations where project_id = p.project_id;
      delete from ocd_deployments where project_id = p.project_id;
      delete from ocd_reviews where project_id = p.project_id;
      delete from ocd_snapshots where project_id = p.project_id;
      delete from ocd_projects where project_id = p.project_id;
    end loop;
    delete from ocd_environments where org_id in (select org_id from ocd_organizations where code like 'T3%');
    delete from ocd_organizations where code like 'T3%';
    delete from ocd_users where username like 't3\_%' escape '\';
    commit;
  end;
begin
  apex_util.set_workspace('OCD');
  cleanup;
  merge into ocd_settings s using (select 'OAUTH_REDIRECT_URI' name from dual) n on (s.name = n.name)
  when not matched then insert (name, value) values (n.name, 'http://localhost:8080/ords/ocd/callback');
  execute immediate 'begin utl_http.set_transfer_timeout(30); end;';
  l_dummy := apex_web_service.make_rest_request(p_url => c_mock || '/dev/__reset', p_http_method => 'POST');
  l_dummy := apex_web_service.make_rest_request(p_url => c_mock || '/prod/__reset', p_http_method => 'POST');

  ---------------------------------------------------------------------------- organizations and members
  sign_in('admin');
  l_org := ocd_admin.create_organization('t3org', 'Test org');
  l_org2 := ocd_admin.create_organization('T3OTHER', 'Other org');
  l_prj := ocd_admin.create_project(l_org, 'ORDERS', 'Orders');
  l_prj_other := ocd_admin.create_project(l_org, 'OTHER', 'Other project');
  l_prj_org2 := ocd_admin.create_project(l_org2, 'FOREIGN', 'Foreign project');
  l_org2_env := ocd_admin.save_environment(null, l_org2, 'DEV', 'Foreign DEV', 'DEV', c_mock || '/test', 'inst',
                                           c_mock || '/test', 'cid', 'secret', 'scope');
  l_padmin := ocd_admin.add_member(l_prj, 't3_padmin', 't3_padmin@example.com', 'Project Admin', c_password,
                                   'PROJECT_ADMIN');
  t(l_padmin is not null, 'platform admin creates a project administrator');
  raises('ocd_admin.set_user_active(' || ocd_sec.current_user_id || ', ''N'');', -20002,
         'platform admin cannot deactivate own account');

  sign_in('t3_padmin');
  l_dev := ocd_admin.add_member(l_prj, 'T3_Dev', 't3_dev@example.com', 'Dev', c_password, 'DEVELOPER');
  l_rel := ocd_admin.add_member(l_prj, 't3_rel', 't3_rel@example.com', 'Rel', c_password, 'RELEASE_MANAGER');
  l_rev := ocd_admin.add_member(l_prj, 't3_rev', 't3_rev@example.com', 'Rev', c_password, 'REVIEWER');
  l_view := ocd_admin.add_member(l_prj, 't3_view', 't3_view@example.com', 'View', c_password, 'VIEWER');
  select count(*) into l_n from ocd_users
   where user_id in (l_dev, l_rel, l_rev, l_view) and is_platform_admin = 'N' and must_change_password = 'Y';
  t(l_n = 4, 'new members are not platform admins and must change the password');

  select password_hash into l_hash from ocd_users where user_id = l_dev;
  l_tmp := ocd_admin.add_member(l_prj, 't3_dev', 'evil@example.com', 'Changed', 'Another-Pass-1', 'VIEWER');
  select count(*) into l_n from ocd_users
   where user_id = l_dev and password_hash = l_hash and email = 't3_dev@example.com' and full_name = 'Dev';
  t(l_tmp = l_dev and l_n = 1, 'adding an existing user never changes password or data');
  ocd_admin.set_member_roles(l_prj, l_dev, 'DEVELOPER');

  raises('declare n number; begin n := ocd_admin.add_member(' || l_prj || ', ''t3_bad'', ''b@example.com'', ''B'', '''
         || c_password || ''', ''DEVELOPER:SUPERUSER''); end;', -20002, 'unknown role rejected');
  select count(*) into l_n from ocd_users where username = 't3_bad';
  t(l_n = 0, 'no user left behind after a rejected role');
  raises('ocd_admin.set_member_roles(' || l_prj || ', ' || l_dev || ', ''NOPE'');', -20002,
         'unknown role rejected on role change');
  t(ocd_sec.has_role(l_prj, 'DEVELOPER') = false, 'project admin is not implicitly developer');
  select count(*) into l_n from ocd_project_members where project_id = l_prj and user_id = l_dev;
  t(l_n = 1, 'failed role change keeps the previous roles');
  raises('declare n number; begin n := ocd_admin.create_organization(''T3X'', ''x''); end;', -20001,
         'project admin cannot create organizations');
  raises('declare n number; begin n := ocd_admin.create_project(' || l_org || ', ''X'', ''x''); end;', -20001,
         'project admin cannot create projects');
  raises('declare n number; begin n := ocd_admin.add_member(' || l_prj_other || ', ''t3_dev'', ''a@b.c'', ''x'', '''
         || c_password || ''', ''PROJECT_ADMIN''); end;', -20001, 'project admin cannot act on another project');
  raises('ocd_admin.update_project(' || l_prj_org2 || ', ''x'', null, null, ''N'');', -20001,
         'project admin cannot update a foreign project');
  raises('ocd_admin.reset_password(' || l_dev || ', ''Whatever-123'');', -20001,
         'project admin cannot reset passwords');
  raises('ocd_admin.set_user_active(' || l_dev || ', ''N'');', -20001, 'project admin cannot deactivate users');
  raises('ocd_admin.set_member_roles(' || l_prj || ', ' || l_org || ' * 0 - 1, ''VIEWER'');', -20002,
         'roles only change for members');

  l_dev_env := ocd_admin.save_environment(null, l_org, 'DEV', 'DEV', 'DEV', c_mock || '/dev/', 'inst-dev',
                                          c_mock || '/dev', 'cid', 'secret', 'scope');
  l_prod_env := ocd_admin.save_environment(null, l_org, 'PROD', 'PROD', 'PROD', c_mock || '/prod', 'inst-prod',
                                           c_mock || '/prod', 'cid', 'secret', 'scope');
  ocd_admin.link_environment(l_prj, l_dev_env);
  ocd_admin.link_environment(l_prj, l_prod_env);
  raises('ocd_admin.link_environment(' || l_prj || ', ' || l_org2_env || ');', -20001,
         'cannot link an environment of another organization');
  raises('declare n number; begin n := ocd_admin.save_environment(' || l_org2_env || ', ' || l_org
         || ', ''DEV'', ''x'', ''DEV'', ''' || c_mock || '/test'', ''i'', ''' || c_mock
         || '/test'', ''c'', ''s'', ''s''); end;', -20001, 'cannot edit an environment of another organization');
  raises('declare n number; begin n := ocd_admin.save_environment(null, ' || l_org2
         || ', ''E'', ''x'', ''DEV'', ''' || c_mock || '/test'', ''i'', ''' || c_mock
         || '/test'', ''c'', ''s'', ''s''); end;', -20001, 'cannot create environments in another organization');

  sign_in('admin');
  ocd_admin.link_environment(l_prj_other, l_prod_env);
  sign_in('t3_padmin');
  raises('declare n number; begin n := ocd_admin.save_environment(' || l_prod_env || ', ' || l_org
         || ', ''PROD'', ''PROD'', ''DEV'', ''' || c_mock || '/prod'', ''inst'', ''' || c_mock
         || '/prod'', ''cid'', null, ''scope''); end;', -20001,
         'cannot change the stage of an environment used by a project one does not administer');
  sign_in('t3_padmin');
  raises('declare n number; begin n := ocd_admin.save_environment(null, ' || l_org
         || ', ''PRODCOPY'', ''copy'', ''DEV'', ''' || c_mock || '/prod'', ''INST-PROD'', ''' || c_mock
         || '/prod'', ''cid'', ''s'', ''scope''); end;', -20001,
         'project admin cannot register the PROD instance again as DEV');
  raises('declare n number; begin n := ocd_admin.save_environment(' || l_prod_env || ', ' || l_org
         || ', ''PROD'', ''PROD'', ''PROD'', ''' || c_mock || '/test'', ''other'', ''' || c_mock
         || '/prod'', ''cid'', null, ''scope''); end;', -20001,
         'project admin cannot repoint PROD while approvals are required');

  sign_in('t3_dev');
  raises('ocd_admin.remove_member(' || l_prj || ', ' || l_view || ');', -20001, 'developer cannot manage members');

  ---------------------------------------------------------------------------- capture versions
  sign_in('t3_dev');
  authorize(l_dev_env);
  authorize(l_prod_env);
  l_n := ocd_sync.refresh(l_prj, l_dev_env);
  l_s100 := ocd_snapshot.capture(l_prj, artifact(l_dev_env, 'INTEGRATION', 'ORDER_SYNC', '01.00.0000'), 'v1.0');
  l_s101 := ocd_snapshot.capture(l_prj, artifact(l_dev_env, 'INTEGRATION', 'ORDER_SYNC', '01.01.0000'), 'v1.1');
  l_lk_snap := ocd_snapshot.capture(l_prj, artifact(l_dev_env, 'LOOKUP', 'Country'), 'dev lookup');
  commit;

  ---------------------------------------------------------------------------- deploy
  l_dep := ocd_deploy.deploy(l_prj, l_s100, l_dev_env);
  check_dep(l_dep, 'FAILED', 'IMPORT_REPLACE', 'replacing an active integration without activation is refused');
  l_dep := ocd_deploy.deploy(l_prj, l_s100, l_dev_env, 'Y');
  check_dep(l_dep, 'SUCCESS', 'IMPORT_REPLACE', 'developer replaces in DEV and reactivates');
  l_backup := dep(l_dep).backup_snapshot_id;
  select count(*) into l_n from ocd_snapshots where snapshot_id = l_backup and source_env_id = l_dev_env;
  t(l_n = 1, 'replace stored a backup of the target');

  raises('declare n number; begin n := ocd_deploy.deploy(' || l_prj || ', ' || l_s101 || ', ' || l_prod_env
         || '); end;', -20001, 'developer cannot deploy to PROD');
  sign_in('t3_view');
  raises('declare n number; begin n := ocd_deploy.deploy(' || l_prj || ', ' || l_s101 || ', ' || l_dev_env
         || '); end;', -20001, 'viewer cannot deploy');
  sign_in('t3_rel');
  raises('declare n number; begin n := ocd_deploy.deploy(' || l_prj || ', ' || l_s101 || ', ' || l_dev_env
         || '); end;', -20004, 'deploy asks for OIC authorization first');
  authorize(l_dev_env);
  authorize(l_prod_env);
  raises('declare n number; begin n := ocd_deploy.deploy(' || l_prj || ', ' || l_s101 || ', ' || l_prod_env
         || '); end;', -20001, 'PROD blocked without approved review');
  raises('declare n number; begin n := ocd_deploy.deploy(' || l_prj || ', -1, ' || l_prod_env || '); end;', -20001,
         'version of another project cannot be deployed');

  sign_in('t3_dev');
  l_review := ocd_review.open_review(l_prj, l_s101, 'Order sync 1.1');
  sign_in('t3_rev');
  ocd_review.decide(l_review, 'APPROVED', 'ok');
  commit;
  sign_in('t3_rel');
  l_dep := ocd_deploy.deploy(l_prj, l_s101, l_prod_env);
  check_dep(l_dep, 'SUCCESS', 'IMPORT_ADD', 'release manager adds to PROD after approval');
  t(dep(l_dep).backup_snapshot_id is null, 'no backup when the target is new');
  l_dep := ocd_deploy.set_activation(l_prj, l_prod_env, 'ORDER_SYNC', '01.01.0000', 'Y');
  check_dep(l_dep, 'SUCCESS', 'ACTIVATE', 'activate in PROD');
  t(json_value(ocd_oic.get_json(l_prod_env, '/integrations/' || ocd_oic.url_encode('ORDER_SYNC|01.01.0000')),
               '$.status') = 'ACTIVATED', 'integration is active in PROD');
  l_dep := ocd_deploy.set_activation(l_prj, l_prod_env, 'ORDER_SYNC', '01.01.0000', 'N');
  check_dep(l_dep, 'SUCCESS', 'DEACTIVATE', 'deactivate in PROD');
  l_dep := ocd_deploy.set_activation(l_prj, l_prod_env, 'MISSING', '01.00.0000', 'Y');
  check_dep(l_dep, 'FAILED', 'ACTIVATE', 'activation failure is recorded');
  t(dep(l_dep).http_status = 404, 'HTTP status recorded');

  -- An archive OIC rejects: the deployment is kept as FAILED.
  apex_zip.add_file(l_zip, 'readme.txt', to_blob(utl_raw.cast_to_raw('not an integration')));
  apex_zip.finish(l_zip);
  sign_in('t3_dev');
  l_bad := ocd_snapshot.upload(l_prj, 'INTEGRATION', 'T3_BAD', '01.00.0000', 'bad.iar', l_zip, 'bad');
  commit;
  l_dep := ocd_deploy.deploy(l_prj, l_bad, l_dev_env);
  check_dep(l_dep, 'FAILED', 'IMPORT_ADD', 'OIC rejection is recorded as FAILED');
  t(dep(l_dep).http_status = 400, 'HTTP 400 recorded');

  ---------------------------------------------------------------------------- lookup promotion
  sign_in('t3_view');
  authorize(l_dev_env);
  authorize(l_prod_env);
  l_mig := ocd_lookup.compare(l_prj, 'Country', l_dev_env, l_prod_env);
  commit;
  t(diff_of(l_mig, 'BR') = 'DIFFERENT' and diff_of(l_mig, 'US') = 'SAME' and diff_of(l_mig, 'AR') = 'ONLY_SOURCE'
    and diff_of(l_mig, 'CL') = 'ONLY_TARGET', 'viewer compares lookups');
  raises('ocd_lookup.select_all_new(' || l_mig || ');', -20001, 'viewer cannot select rows');
  sign_in('t3_dev');
  raises('ocd_lookup.set_action(' || l_mig || ', ' || row_no(l_mig, 'AR') || ', ''ADD'');', -20001,
         'developer cannot select rows for PROD');
  raises('declare n number; begin n := ocd_lookup.apply(' || l_mig || '); end;', -20001,
         'developer cannot apply to PROD');

  sign_in('t3_rel');
  raises('declare n number; begin n := ocd_lookup.apply(' || l_mig || '); end;', -20002, 'nothing selected');
  raises('ocd_lookup.set_action(' || l_mig || ', ' || row_no(l_mig, 'CL') || ', ''ADD'');', -20002,
         'ADD only for source-only rows');
  raises('ocd_lookup.set_action(' || l_mig || ', ' || row_no(l_mig, 'AR') || ', ''ADD'', ''["US","x"]'');', -20002,
         'edited value cannot change the key');
  ocd_lookup.select_all_new(l_mig);
  raises('declare n number; begin n := ocd_lookup.apply(' || l_mig || '); end;', -20001,
         'PROD promotion blocked without approval');
  ocd_lookup.submit(l_mig);
  raises('ocd_lookup.decide(' || l_mig || ', ''APPROVED'');', -20001, 'submitter without reviewer role cannot approve');
  sign_in('admin');
  ocd_admin.set_member_roles(l_prj, l_rel, 'RELEASE_MANAGER:REVIEWER');
  sign_in('t3_rel');
  raises('ocd_lookup.decide(' || l_mig || ', ''APPROVED'');', -20001, 'nobody approves their own selection');
  sign_in('t3_rev');
  raises('ocd_lookup.decide(' || l_mig || ', ''CHANGES_REQUESTED'');', -20002, 'changes requested needs a note');
  ocd_lookup.decide(l_mig, 'APPROVED');
  sign_in('t3_rel');
  ocd_lookup.set_action(l_mig, row_no(l_mig, 'AR'), 'ADD');
  t(approval_of(l_mig) = 'APPROVED', 'saving the same selection keeps the approval');
  ocd_lookup.set_action(l_mig, row_no(l_mig, 'BR'), 'UPDATE');
  t(approval_of(l_mig) = 'NONE', 'changing the selection withdraws the approval');
  raises('declare n number; begin n := ocd_lookup.apply(' || l_mig || '); end;', -20001,
         'changed selection cannot be applied');
  ocd_lookup.set_action(l_mig, row_no(l_mig, 'BR'), 'KEEP');
  approve(l_mig);
  l_dep := ocd_lookup.apply(l_mig);
  check_dep(l_dep, 'SUCCESS', 'LOOKUP_MERGE', 'lookup promotion applied');
  t(dep(l_dep).backup_snapshot_id is not null, 'lookup backed up before writing');
  l_backup := dep(l_dep).backup_snapshot_id;
  t(lookup_value(l_prod_env, 'Country', 'AR') = 'Argentina', 'selected row added');
  t(lookup_value(l_prod_env, 'Country', 'BR') = 'Brasil-PRD', 'unselected PROD value preserved');
  t(lookup_value(l_prod_env, 'Country', 'CL') = 'Chile', 'target-only row preserved');
  raises('declare n number; begin n := ocd_lookup.apply(' || l_mig || '); end;', -20002, 'cannot apply twice');

  -- Commas, quotes and empty values survive an edited update.
  l_mig := ocd_lookup.compare(l_prj, 'Country', l_dev_env, l_prod_env);
  ocd_lookup.set_action(l_mig, row_no(l_mig, 'BR'), 'UPDATE', '["BR","Brasil, \"novo\""]');
  approve(l_mig);
  l_dep := ocd_lookup.apply(l_mig);
  check_dep(l_dep, 'SUCCESS', 'LOOKUP_MERGE', 'edited update applied');
  t(lookup_value(l_prod_env, 'Country', 'BR') = 'Brasil, "novo"', 'commas and quotes survive');
  l_mig := ocd_lookup.compare(l_prj, 'Country', l_dev_env, l_prod_env);
  ocd_lookup.set_action(l_mig, row_no(l_mig, 'BR'), 'UPDATE', '["BR",""]');
  approve(l_mig);
  l_dep := ocd_lookup.apply(l_mig);
  select count(*) into l_n from ocd_lookup_migration_rows
   where migration_id = l_mig and key_value = 'BR' and dbms_lob.compare(override_json, to_clob('["BR",""]')) = 0;
  t(l_n = 1 and dep(l_dep).status = 'SUCCESS' and lookup_value(l_prod_env, 'Country', 'BR') is null,
    'empty value written');

  -- Drift: the target changes between compare and apply.
  l_mig := ocd_lookup.compare(l_prj, 'Country', l_dev_env, l_prod_env);
  ocd_lookup.set_action(l_mig, row_no(l_mig, 'BR'), 'UPDATE');
  approve(l_mig);
  commit;
  put_lookup(l_prod_env, 'Country', '[{"rowData":["BR","changed elsewhere"]}]');
  raises('declare n number; begin n := ocd_lookup.apply(' || l_mig || '); end;', -20002, 'drift detected');
  t(lookup_value(l_prod_env, 'Country', 'BR') = 'changed elsewhere', 'nothing written after drift');

  -- Restoring the backup is allowed; pushing another environment's whole lookup over it is not.
  sign_in('t3_dev');
  l_lk_snap := ocd_snapshot.capture(l_prj, artifact(l_dev_env, 'LOOKUP', 'Country'), 'dev lookup');
  commit;
  sign_in('t3_rel');
  update ocd_projects set require_review = 'N' where project_id = l_prj;
  commit;
  l_dep := ocd_deploy.deploy(l_prj, l_lk_snap, l_prod_env);
  check_dep(l_dep, 'FAILED', 'IMPORT_REPLACE', 'whole lookup cannot overwrite another environment');
  t(lookup_value(l_prod_env, 'Country', 'BR') = 'changed elsewhere', 'target values untouched');
  l_dep := ocd_deploy.deploy(l_prj, l_backup, l_prod_env);
  check_dep(l_dep, 'SUCCESS', 'IMPORT_REPLACE', 'backup of the same environment can be restored');

  -- Lookup that does not exist yet in the target: only selected rows are created.
  l_mig := ocd_lookup.compare(l_prj, 'Currency', l_dev_env, l_prod_env);
  ocd_lookup.select_all_new(l_mig);
  approve(l_mig);
  l_dep := ocd_lookup.apply(l_mig);
  check_dep(l_dep, 'SUCCESS', 'LOOKUP_MERGE', 'new lookup created');
  t(lookup_value(l_prod_env, 'Currency', 'BRL') = 'Real' and dep(l_dep).backup_snapshot_id is null,
    'new lookup content, no backup');

  -- Duplicate and blank keys are rejected.
  put_lookup(l_dev_env, 'Country', '[{"rowData":["BR","a"]},{"rowData":["BR","b"]}]');
  raises('declare n number; begin n := ocd_lookup.compare(' || l_prj || ', ''Country'', ' || l_dev_env || ', '
         || l_prod_env || '); end;', -20002, 'duplicate key rejected');
  put_lookup(l_dev_env, 'Country', '[{"rowData":["","a"]}]');
  raises('declare n number; begin n := ocd_lookup.compare(' || l_prj || ', ''Country'', ' || l_dev_env || ', '
         || l_prod_env || '); end;', -20002, 'blank key rejected');

  ---------------------------------------------------------------------------- repointing and removal
  sign_in('admin');
  l_tmp := ocd_admin.save_environment(l_dev_env, l_org, 'DEV', 'DEV', 'DEV', c_mock || '/dev', 'inst2',
                                      c_mock || '/dev', 'cid', null, 'scope');
  select count(*) into l_n from ocd_user_tokens where env_id = l_dev_env;
  t(l_n = 0, 'repointing an environment drops its OIC grants');
  sign_in('t3_padmin');
  ocd_admin.remove_member(l_prj, l_view);
  sign_in('t3_view');
  t(not ocd_sec.has_role(l_prj, 'VIEWER'), 'removed member loses access');

  ---------------------------------------------------------------------------- turning approval off
  sign_in('admin');
  update ocd_projects set require_review = 'Y' where project_id = l_prj;
  sign_in('t3_padmin');
  raises('ocd_admin.update_project(' || l_prj || ', ''Orders'', null, null, ''N'', ''urgent release tonight'');',
         -20001, 'project admin cannot turn approval off');
  sign_in('admin');
  raises('ocd_admin.update_project(' || l_prj || ', ''Orders'', null, null, ''N'');', -20002,
         'turning approval off needs a justification');
  raises('ocd_admin.update_project(' || l_prj || ', ''Orders'', null, null, ''N'', ''   x   '');', -20002,
         'a token justification is refused');
  ocd_admin.update_project(l_prj, 'Orders', null, null, 'N', 'Sandbox project without reviewers');
  select count(*) into l_n from ocd_audit_log
   where project_id = l_prj and action = 'APPROVAL_DISABLED' and username = 'admin'
     and detail like '%Sandbox project without reviewers%';
  t(l_n = 1, 'justification recorded in the audit log');
  sign_in('t3_padmin');
  ocd_admin.update_project(l_prj, 'Orders', null, null, 'Y');
  select count(*) into l_n from ocd_audit_log where project_id = l_prj and action = 'APPROVAL_ENABLED';
  t(l_n = 1, 'project admin can turn approval on again');

  ---------------------------------------------------------------------------- any direction, with history
  sign_in('admin');
  l_test_env := ocd_admin.save_environment(null, l_org, 'TEST', 'TEST', 'TEST', c_mock || '/test', 'inst-test',
                                           c_mock || '/test', 'cid', 'secret', 'scope');
  ocd_admin.link_environment(l_prj, l_test_env);
  l_dummy := apex_web_service.make_rest_request(p_url => c_mock || '/dev/__reset', p_http_method => 'POST');
  l_dummy := apex_web_service.make_rest_request(p_url => c_mock || '/test/__reset', p_http_method => 'POST');
  l_dummy := apex_web_service.make_rest_request(p_url => c_mock || '/prod/__reset', p_http_method => 'POST');
  l_envs := sys.odcinumberlist(l_dev_env, l_test_env, l_prod_env);
  for i in 1 .. 3 loop authorize(l_envs(i)); end loop;
  for i in 1 .. 3 loop l_n := ocd_sync.refresh(l_prj, l_envs(i)); end loop;
  commit;

  for i in 1 .. 3 loop
    l_snap_x := ocd_snapshot.capture(l_prj, artifact(l_envs(i), 'INTEGRATION', 'ORDER_SYNC', '01.00.0000'),
                                     'direction test ' || i);
    l_review := ocd_review.open_review(l_prj, l_snap_x, 'direction test ' || i);
    sign_in('t3_rev');
    ocd_review.decide(l_review, 'APPROVED');
    sign_in('admin');
    commit;
    for j in 1 .. 3 loop
      if i != j then
        l_dep := ocd_deploy.deploy(l_prj, l_snap_x, l_envs(j), 'Y');
        select count(*) into l_n from ocd_v_artifact_history
         where deployment_id = l_dep and status = 'SUCCESS' and source_env_id = l_envs(i)
           and target_env_id = l_envs(j) and source_code is not null and target_code is not null;
        t(l_n = 1, 'deploy and history, direction ' || i || ' to ' || j || ' (1=DEV 2=TEST 3=PROD)');
      end if;
    end loop;
  end loop;

  select count(*) into l_n from ocd_v_artifact_history
   where project_id = l_prj and artifact_type = 'LOOKUP' and action = 'LOOKUP_MERGE'
     and source_env_id is not null and source_env_id != target_env_id;
  t(l_n > 0, 'lookup promotions record origin and destination');

  -- Identical content captured in another environment is a different movement origin.
  l_snap_x := ocd_snapshot.store(l_prj, 'LIBRARY', 'T3LIB', '01.00.0000', l_dev_env, 'a.jar',
                                 to_blob(utl_raw.cast_to_raw('same bytes')), 'dev');
  l_snap_y := ocd_snapshot.store(l_prj, 'LIBRARY', 'T3LIB', '01.00.0000', l_test_env, 'a.jar',
                                 to_blob(utl_raw.cast_to_raw('same bytes')), 'test');
  t(l_snap_x != l_snap_y, 'same content from another environment keeps its own origin');
  t(ocd_snapshot.store(l_prj, 'LIBRARY', 'T3LIB', '01.00.0000', l_test_env, 'a.jar',
                       to_blob(utl_raw.cast_to_raw('same bytes')), 'again') = l_snap_y,
    'same content from the same environment is not duplicated');

  select count(*) into l_n from ocd_v_env_activity
   where env_id in (l_dev_env, l_test_env, l_prod_env)
     and last_refresh_at is not null and last_refresh_by is not null and last_deploy_at is not null;
  t(l_n = 3, 'each environment shows its last refresh and deployment');

  ---------------------------------------------------------------------------- failures keep the target, edits are audited
  l_dummy := apex_web_service.make_rest_request(p_url => c_mock || '/dev/__reset', p_http_method => 'POST');
  l_dummy := apex_web_service.make_rest_request(p_url => c_mock || '/test/__reset', p_http_method => 'POST');
  for i in 1 .. 2 loop authorize(l_envs(i)); l_n := ocd_sync.refresh(l_prj, l_envs(i)); end loop;
  commit;
  l_snap_x := ocd_snapshot.capture(l_prj, artifact(l_dev_env, 'INTEGRATION', 'ORDER_SYNC', '01.00.0000'), 'failure test');
  commit;
  l_dummy := apex_web_service.make_rest_request(p_url => c_mock || '/test/__fail?op=activate', p_http_method => 'POST');
  l_dep := ocd_deploy.deploy(l_prj, l_snap_x, l_test_env, 'Y');
  select count(*) into l_n from ocd_deployments where deployment_id = l_dep and status = 'FAILED'
     and instr(response, 'The target was kept as it was.') > 0;
  t(l_n = 1, 'failed activation reports that the target was kept');
  l_n := ocd_sync.refresh(l_prj, l_test_env);
  select count(*) into l_n from ocd_artifacts where env_id = l_test_env and artifact_type = 'INTEGRATION'
     and identifier = 'ORDER_SYNC' and status = 'ACTIVATED';
  t(l_n = 1, 'failed activation leaves the previous integration active');
  l_dummy := apex_web_service.make_rest_request(p_url => c_mock || '/test/__log', p_http_method => 'GET');
  t(regexp_count(l_dummy, '"method": *"PUT", *"path": *"[^"]*/integrations/archive"') = 2,
    'the backup was written back over the new version');

  l_mig := ocd_lookup.compare(l_prj, 'Country', l_dev_env, l_test_env);
  ocd_lookup.select_all_new(l_mig);
  for r in (select row_no from ocd_lookup_migration_rows where migration_id = l_mig and diff_status = 'DIFFERENT') loop
    ocd_lookup.set_action(l_mig, r.row_no, 'UPDATE', '["BR","Brasil editado"]');
  end loop;
  commit;
  l_dummy := apex_web_service.make_rest_request(p_url => c_mock || '/test/__fail?op=lookup', p_http_method => 'POST');
  l_dep := ocd_lookup.apply(l_mig);
  select count(*) into l_n from ocd_deployments where deployment_id = l_dep and status = 'FAILED'
     and instr(response, 'The target was kept as it was.') > 0;
  t(l_n = 1, 'failed lookup promotion reports that the target was kept');
  select count(*) into l_n from ocd_lookup_changes where deployment_id = l_dep;
  t(l_n = 0, 'a failed promotion records no value change');

  l_mig := ocd_lookup.compare(l_prj, 'Country', l_dev_env, l_test_env);
  ocd_lookup.select_all_new(l_mig);
  for r in (select row_no from ocd_lookup_migration_rows where migration_id = l_mig and diff_status = 'DIFFERENT') loop
    ocd_lookup.set_action(l_mig, r.row_no, 'UPDATE', '["BR","Brasil editado"]');
  end loop;
  commit;
  l_dep := ocd_lookup.apply(l_mig);
  select count(*) into l_n from ocd_lookup_changes
   where deployment_id = l_dep and operation = 'UPDATE' and key_value = 'BR' and after_value = 'Brasil editado'
     and before_value is not null and before_value != after_value and source_value != after_value
     and edited_yn = 'Y' and applied_by is not null;
  t(l_n = 1, 'the audit keeps before, source and after of an edited value');
  select count(*) into l_n from ocd_lookup_changes
   where deployment_id = l_dep and operation = 'ADD' and before_value is null and edited_yn = 'N';
  t(l_n > 0, 'added rows are recorded with no previous value');

  sign_in('admin');
  cleanup;
  dbms_output.put_line('ALL PASSED');
end;
/
