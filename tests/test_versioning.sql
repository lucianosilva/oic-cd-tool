-- Versioning, diff and review tests (ocd_snapshot, ocd_diff, ocd_review).
-- Run as the application schema after db/install.sql. Uses organization T2ORG and users t2_*.
-- The last block needs mock/oic_mock.py listening on port 8765 of the database host.
set define off serveroutput on size unlimited
whenever sqlerror exit failure rollback

declare
  procedure cleanup is
  begin
    delete from ocd_projects where org_id in (select org_id from ocd_organizations where code like 'T2%');
    delete from ocd_artifacts where env_id in (select e.env_id from ocd_environments e
      join ocd_organizations o on o.org_id = e.org_id where o.code like 'T2%');
    delete from ocd_environments where org_id in (select org_id from ocd_organizations where code like 'T2%');
    delete from ocd_organizations where code like 'T2%';
    delete from ocd_users where username like 't2\_%' escape '\';
    commit;
  end;
begin
  cleanup;
end;
/

declare
  g_project number;
  g_other   number;
  g_org     number;
  g_dev     number;
  s1 number; s2 number; s3 number; sx number; l1 number; l2 number;
  r1 number; r2 number;
  n number;
  l_html clob;
  l_v  blob;

  procedure t(b boolean, m varchar2) is
  begin
    if not nvl(b, false) then raise_application_error(-20999, 'FAIL ' || m); end if;
    dbms_output.put_line('ok ' || m);
  end;

  procedure as_(p_user varchar2) is
  begin
    dbms_session.set_identifier(p_user);
  end;

  function bytes(p_text varchar2) return blob is
  begin
    return to_blob(utl_i18n.string_to_raw(p_text, 'AL32UTF8'));
  end;

  procedure add(p_zip in out nocopy blob, p_name varchar2, p_text varchar2) is
  begin
    apex_zip.add_file(p_zip, p_name, bytes(p_text));
  end;

  function new_user(p_name varchar2, p_role varchar2, p_project number) return number is
    l_id number;
  begin
    l_id := ocd_sec.create_user(p_name, p_name || '@example.com', p_name, 'Test-password-123');
    if p_role is not null then
      insert into ocd_project_members (project_id, user_id, role_code) values (p_project, l_id, p_role);
    end if;
    return l_id;
  end;

  -- A small nested .iar. p_noise changes only export noise; p_change changes the integration.
  function iar(p_version varchar2, p_noise varchar2, p_change boolean, p_proc pls_integer default 1) return blob is
    z      blob;
    inner  blob;
    base   varchar2(200) := 'icspackage/project/ORDER_SYNC_' || p_version;
    hex    varchar2(32) := lower(rawtohex(utl_raw.cast_to_raw(rpad(p_noise, 16, 'x'))));
    xml    varchar2(32767);
    xsl    varchar2(32767);
  begin
    xml := '<icsproject xmlns="urn:def" xmlns:f="urn:flow" timestamp="' || p_noise || '">'
        || '<projectCode>ORDER_SYNC</projectCode><projectVersion>' || p_version || '</projectVersion>'
        || '<f:application name="application_1"><f:role>source</f:role><f:adapter><f:code>REST_SRC</f:code>'
        || '<f:property name="resourceUrl" value="' || case when p_change then '/orders/v2' else '/orders' end || '"/>'
        || '</f:adapter></f:application>'
        || case when p_change then
             '<f:application name="application_9"><f:role>target</f:role><f:adapter><f:code>ERP_REST</f:code>'
             || '</f:adapter></f:application>' end
        || '<f:processor name="processor_' || p_proc || '"><f:type>transformer</f:type>'
        || '<f:processorName>MapOrder</f:processorName></f:processor>'
        || '<f:orchestration><f:receive id="rc1" refUri="application_1"/>'
        || '<f:transformer id="m1" refUri="processor_' || p_proc || '"/>'
        || case when p_change then '<f:invoke id="i1" name="NotifyERP" refUri="application_9"/>' end
        || '</f:orchestration></icsproject>';
    xsl := '<xsl:stylesheet version="2.0" xmlns:xsl="http://www.w3.org/1999/XSL/Transform" '
        || 'xmlns:dvm="urn:dvm">' || chr(10)
        || '  <xsl:template match="/">' || chr(10)
        || '    <Country><xsl:value-of select="dvm:lookupValue(''' || case when p_change then 'Region' else 'Country' end
        || ''',''code'',/c,''name'','''')"/></Country>' || chr(10)
        || case when p_change then '    <Note>&lt;script&gt;alert(1)&lt;/script&gt;</Note>' || chr(10) end
        || '  </xsl:template>' || chr(10) || '</xsl:stylesheet>';

    add(z, base || '/PROJECT-INF/project.xml', xml);
    add(z, base || '/resources/processor_' || p_proc || '/req_' || hex || '.xsl', xsl);
    add(z, base || '/ics_project_attributes.properties',
        '#' || p_noise || chr(10) || 'validity=' || length(p_noise) || p_noise || chr(10) || 'project_code=ORDER_SYNC');
    add(z, 'icspackage/appinstances/REST_SRC.xml',
        '<appinstance><instanceCode>REST_SRC</instanceCode><securedAuditInfo><lastUpdatedDate>' || p_noise
        || '</lastUpdatedDate></securedAuditInfo></appinstance>');
    add(inner, 'schemas/order.xsd', '<schema b="2" a="1"><element name="createdDate"/></schema>');
    add(inner, 'readme.txt', 'nested file');
    apex_zip.finish(inner);
    apex_zip.add_file(z, 'libraries/extra_' || p_version || '.zip', inner);
    apex_zip.finish(z);
    return z;
  end;

  function status_of(p_base number, p_head number, p_like varchar2) return varchar2 is
    l varchar2(100);
  begin
    select listagg(change_type, ',') within group (order by change_type) into l
      from table(ocd_diff.files(p_base, p_head)) where cmp_path like p_like;
    return l;
  end;

  function has_change(p_base number, p_head number, p_type varchar2, p_cat varchar2, p_name varchar2) return boolean is
    l number;
  begin
    select count(*) into l from table(ocd_diff.summary(p_base, p_head))
     where change_type = p_type and category = p_cat and name like p_name;
    return l > 0;
  end;

  procedure expect_error(p_what varchar2, p_code pls_integer, p_message varchar2) is
  begin
    case p_what
      when 'approve_own' then ocd_review.decide(r1, 'APPROVED');
      when 'approve_r2' then ocd_review.decide(r2, 'APPROVED');
      when 'outsider' then select count(*) into n from table(ocd_diff.files(s1, s2));
      when 'cross_project' then select count(*) into n from table(ocd_diff.files(sx, s2));
      when 'viewer_upload' then
        n := ocd_snapshot.upload(g_project, 'INTEGRATION', 'ORDER_SYNC', null, 'a.iar', iar('09.00.0000', 'z', true), 'x');
      when 'wrong_label' then
        n := ocd_snapshot.upload(g_project, 'INTEGRATION', 'OTHER', null, 'a.iar', iar('01.00.0000', 'z', true), 'x');
      when 'not_zip' then
        n := ocd_snapshot.upload(g_project, 'INTEGRATION', 'ORDER_SYNC', null, 'a.iar', bytes('plain'), 'x');
    end case;
    raise_application_error(-20999, 'FAIL no error: ' || p_message);
  exception
    when others then
      if sqlcode <> p_code then raise; end if;
      dbms_output.put_line('ok ' || p_message);
  end;
begin
  as_('admin');
  insert into ocd_organizations (code, name, created_by) values ('T2ORG', 'Test 2', ocd_sec.current_user_id)
  returning org_id into g_org;
  insert into ocd_projects (org_id, code, name, created_by) values (g_org, 'P1', 'Project 1', ocd_sec.current_user_id)
  returning project_id into g_project;
  insert into ocd_projects (org_id, code, name, created_by) values (g_org, 'P2', 'Project 2', ocd_sec.current_user_id)
  returning project_id into g_other;
  g_dev := new_user('t2_dev', 'DEVELOPER', g_project);
  n := new_user('t2_rev', 'REVIEWER', g_project);
  insert into ocd_project_members (project_id, user_id, role_code) values (g_project, g_dev, 'REVIEWER');
  n := new_user('t2_view', 'VIEWER', g_project);
  n := new_user('t2_out', 'DEVELOPER', g_other);

  -- normalize -------------------------------------------------------------------------------------
  t(dbms_lob.compare(ocd_snapshot.normalize('a.xml', '<r z="1" a="2"><b/></r>'),
                     ocd_snapshot.normalize('a.xml', '<r   a="2"' || chr(10) || ' z="1">  <b></b> </r>')) = 0,
    'XML attribute order and whitespace are noise');
  t(dbms_lob.compare(ocd_snapshot.normalize('a.json', '{"b":1,"a":[2,3],"lastUpdated":"x"}'),
                     ocd_snapshot.normalize('a.json', '{ "a": [2,3], "b": 1, "lastUpdated": "y" }')) = 0,
    'JSON key order and timestamps are noise');
  t(instr(ocd_snapshot.normalize('r/x.xsl', '<a timestamp="5" createdBy="me"/>'), 'createdBy="me"') > 0,
    'mapping content is never treated as audit noise');
  t(ocd_snapshot.normalize('L.csv', 'DVM,L' || chr(10) || 'code,name' || chr(10) || 'b,2' || chr(13) || chr(10) || 'a,1')
    = 'DVM,L' || chr(10) || 'code,name' || chr(10) || 'a,1' || chr(10) || 'b,2' || chr(10), 'lookup rows are sorted');

  -- upload ----------------------------------------------------------------------------------------
  as_('t2_dev');
  s1 := ocd_snapshot.upload(g_project, 'INTEGRATION', 'ORDER_SYNC', null, 'ORDER_SYNC_01.00.0000.iar',
                            iar('01.00.0000', 'aaa', false), 'first');
  l_v := iar('01.01.0000', 'bbb', true, 4);
  s2 := ocd_snapshot.upload(g_project, 'INTEGRATION', 'ORDER_SYNC', null, 'ORDER_SYNC_01.01.0000.iar', l_v, 'change');
  t(ocd_snapshot.upload(g_project, 'INTEGRATION', 'ORDER_SYNC', null, 'again.iar', l_v, 'same bytes') = s2,
    'identical content is not stored twice');
  s3 := ocd_snapshot.upload(g_project, 'INTEGRATION', 'ORDER_SYNC', null, 'noise.iar',
                            iar('01.01.0000', 'cccccc', true, 4), 'noise only');
  select count(*) into n from ocd_snapshots
   where snapshot_id = s2 and revision_no = 2 and oic_version = '01.01.0000' and created_by = g_dev;
  t(n = 1, 'revision number, version read from project.xml, author');
  select count(*) into n from ocd_snapshot_files where snapshot_id = s1;
  t(n = 6, 'nested archive expanded (' || n || ' files)');
  select count(*) into n from ocd_snapshot_files
   where snapshot_id = s1 and path like 'libraries/%!/readme.txt' and cmp_path = 'libraries/extra.zip!/readme.txt';
  t(n = 1, 'nested path and version-free compare path');
  expect_error('wrong_label', -20002, 'identifier must match the archive');
  expect_error('not_zip', -20002, 'integration must be an archive');

  -- files -----------------------------------------------------------------------------------------
  t(status_of(s1, s2, '%project.xml') = 'MODIFIED', 'project.xml modified');
  t(status_of(s1, s2, '%.xsl') = 'MODIFIED', 'mapping paired across renumbered folder and generated name');
  t(status_of(s1, s2, '%attributes.properties') = 'NOISE_ONLY', 'properties noise only');
  t(status_of(s1, s2, '%appinstances%') = 'NOISE_ONLY', 'connection audit noise only');
  t(status_of(s1, s2, '%order.xsd') = 'UNCHANGED', 'nested schema unchanged');
  select count(*) into n from table(ocd_diff.files(s2, s3)) where change_type not in ('UNCHANGED', 'NOISE_ONLY');
  t(n = 0, 'noise-only revision shows no real change');
  select count(*) into n from table(ocd_diff.files(null, s1)) where change_type = 'ADDED';
  t(n = 6, 'no base means everything added');

  -- lines -----------------------------------------------------------------------------------------
  for f in (select cmp_path from table(ocd_diff.files(s1, s2)) where cmp_path like '%.xsl') loop
    select count(*) into n from table(ocd_diff.lines(s1, s2, f.cmp_path)) where kind = 'ADD' and text like '%Region%';
    t(n = 1, 'added line');
    select count(*) into n from table(ocd_diff.lines(s1, s2, f.cmp_path)) where kind = 'DEL' and text like '%Country%';
    t(n = 1, 'removed line');
    select count(*) into n from table(ocd_diff.lines(s1, s2, f.cmp_path)) where kind = 'SAME';
    t(n >= 4, 'unchanged lines');
    l_html := ocd_diff.html(s1, s2, f.cmp_path);
    t(l_html like '<table class="ocd-diff">%</table>' and l_html like '%class="add"%' and l_html like '%class="del"%'
      and l_html like '%class="same"%', 'html table and classes');
    t(instr(l_html, '<script') = 0 and instr(l_html, 'alert(1)') > 0, 'html content is escaped');
  end loop;
  for f in (select cmp_path from table(ocd_diff.files(s2, s3)) where cmp_path like '%project.xml') loop
    l_html := ocd_diff.html(s2, s3, f.cmp_path);
    t(l_html like '%class="gap"%' and instr(l_html, 'class="add"') = 0, 'html of a noise-only file is a gap');
  end loop;

  -- summary ---------------------------------------------------------------------------------------
  t(has_change(s1, s2, 'ADDED', 'ACTIVITY', 'invoke NotifyERP'), 'summary: activity added');
  t(has_change(s1, s2, 'ADDED', 'CONNECTION', 'ERP_REST'), 'summary: connection added');
  t(has_change(s1, s2, 'MODIFIED', 'CONNECTION', 'REST_SRC'), 'summary: connection property changed');
  t(has_change(s1, s2, 'MODIFIED', 'PROPERTY', 'projectVersion'), 'summary: version property');
  t(has_change(s1, s2, 'ADDED', 'LOOKUP', 'Region'), 'summary: lookup reference added');
  t(has_change(s1, s2, 'REMOVED', 'LOOKUP', 'Country'), 'summary: lookup reference removed');
  t(has_change(s1, s2, 'MODIFIED', 'MAPPING', 'transformer MapOrder: req.xsl'), 'summary: mapping changed');
  select count(*) into n from table(ocd_diff.summary(s2, s3));
  t(n = 0, 'summary of noise-only revision is empty');

  -- lookups ---------------------------------------------------------------------------------------
  l1 := ocd_snapshot.upload(g_project, 'LOOKUP', 'Country', null, 'export1.csv',
          bytes('DVM,Country' || chr(10) || 'code,name' || chr(10) || 'BR,Brazil' || chr(10) || 'US,USA' || chr(10)), 'v1');
  l2 := ocd_snapshot.upload(g_project, 'LOOKUP', 'Country', null, 'export2.csv',
          bytes('DVM,Country' || chr(10) || 'code,name' || chr(10) || 'US,United States' || chr(10) || 'AR,Argentina'
                || chr(10) || 'BR,Brazil' || chr(10)), 'v2');
  t(status_of(l1, l2, 'Country.csv') = 'MODIFIED', 'lookup files pair whatever the upload name');
  select count(*) into n from table(ocd_diff.lines(l1, l2, 'Country.csv')) where kind <> 'SAME';
  t(n = 3, 'lookup diff: one changed and one new row');
  t(has_change(l1, l2, 'ADDED', 'LOOKUP', 'AR') and has_change(l1, l2, 'MODIFIED', 'LOOKUP', 'US'), 'lookup summary');

  -- authorization ---------------------------------------------------------------------------------
  as_('t2_view');
  select count(*) into n from table(ocd_diff.files(s1, s2));
  t(n > 0, 'viewer can compare');
  expect_error('viewer_upload', -20001, 'viewer cannot upload');
  as_('t2_out');
  expect_error('outsider', -20001, 'non member cannot read');
  t(ocd_review.is_approved_yn(s1) = 'N', 'non member gets N');
  sx := ocd_snapshot.upload(g_other, 'INTEGRATION', 'ORDER_SYNC', null, 'o.iar', iar('01.00.0000', 'o', false), 'other');
  as_('t2_dev');
  expect_error('cross_project', -20001, 'base from another project is refused');

  -- review ----------------------------------------------------------------------------------------
  r1 := ocd_review.open_review(g_project, s2, 'Order v2');
  select base_snapshot_id into n from ocd_reviews where review_id = r1;
  t(n = s1, 'default base is the previous revision');
  t(ocd_review.is_approved_yn(s2) = 'N', 'not approved yet');
  expect_error('approve_own', -20001, 'author cannot approve own (even with REVIEWER role)');
  as_('admin');
  ocd_review.add_comment(r1, 'looks fine', 'x', 3);
  as_('t2_view');
  expect_error('approve_own', -20001, 'viewer cannot approve');
  as_('t2_rev');
  ocd_review.decide(r1, 'APPROVED', 'ok');
  t(ocd_review.is_approved_yn(s2) = 'Y', 'approved');
  t(ocd_review.is_approved_yn(s3) = 'N', 'other content is not approved');
  as_('t2_dev');
  r2 := ocd_review.open_review(g_project, s3, 'Noise');
  select base_snapshot_id into n from ocd_reviews where review_id = r2;
  t(n = s2, 'default base is the last approved head');
  as_('admin');
  r2 := ocd_review.open_review(g_project, s3, 'Opened by someone else');
  as_('t2_dev');
  expect_error('approve_r2', -20001, 'uploader cannot approve a review opened by another person');
  ocd_review.close_review(r1);
  t(ocd_review.is_approved_yn(s2) = 'N', 'closing the review withdraws the approval');
exception
  when others then
    dbms_output.put_line(dbms_utility.format_error_backtrace);
    raise;
end;
/
commit;

-- Download and capture through the OIC client, against mock/oic_mock.py (only /dev is read).
declare
  c_mock constant varchar2(100) := 'http://host.docker.internal:8765';
  g_org     number;
  g_env     number;
  g_project number;
  g_sales   number;
  l_url     varchar2(4000);
  l_back    varchar2(4000);
  l_req     utl_http.req;
  l_res     utl_http.resp;
  l_file    varchar2(500);
  l_blob    blob;
  l_json    clob;
  s1 number; s2 number; l1 number; n number;
  l_had_uri number;

  procedure t(b boolean, m varchar2) is
  begin
    if not nvl(b, false) then raise_application_error(-20999, 'FAIL ' || m); end if;
    dbms_output.put_line('ok ' || m);
  end;

  function param(p_url varchar2, p_name varchar2) return varchar2 is
  begin
    return utl_url.unescape(regexp_substr(p_url, '[?&]' || p_name || '=([^&]*)', 1, 1, null, 1));
  end;

  function artifact(p_type varchar2, p_identifier varchar2, p_version varchar2 default '-') return number is
    l number;
  begin
    select artifact_id into l from ocd_artifacts
     where env_id = g_env and artifact_type = p_type and identifier = p_identifier and oic_version = p_version
       and oic_project_code is null;
    return l;
  end;
begin
  dbms_session.set_identifier('admin');
  select count(*) into l_had_uri from ocd_settings where name = 'OAUTH_REDIRECT_URI';
  merge into ocd_settings s using (select 'OAUTH_REDIRECT_URI' name from dual) x on (s.name = x.name)
    when not matched then insert (name, value) values (x.name, 'http://localhost/ocd/oauth-callback');
  select org_id into g_org from ocd_organizations where code = 'T2ORG';
  insert into ocd_environments (org_id, code, name, stage, base_url, service_instance, idcs_url, client_id,
                                client_secret_enc, scope, created_by)
  values (g_org, 'DEV', 'Mock DEV', 'DEV', c_mock || '/dev', 'mock-instance', c_mock || '/dev', 't2-client',
          ocd_sec.encrypt_text('t2-secret'), 'scope', ocd_sec.current_user_id)
  returning env_id into g_env;
  insert into ocd_projects (org_id, code, name, created_by)
  values (g_org, 'LOOSE', 'Loose', ocd_sec.current_user_id) returning project_id into g_project;
  insert into ocd_projects (org_id, code, name, oic_project_code, created_by)
  values (g_org, 'SALES', 'Sales', 'SALES', ocd_sec.current_user_id) returning project_id into g_sales;
  insert into ocd_project_environments values (g_project, g_env);
  insert into ocd_project_environments values (g_sales, g_env);
  insert into ocd_project_members (project_id, user_id, role_code)
  select g_project, user_id, 'DEVELOPER' from ocd_users where username = 't2_dev';
  insert into ocd_project_members (project_id, user_id, role_code)
  select g_sales, user_id, 'DEVELOPER' from ocd_users where username = 't2_out';
  commit;

  dbms_session.set_identifier('t2_dev');
  utl_http.set_follow_redirect(0);
  l_req := utl_http.begin_request(ocd_oauth.start_authorization(g_env));
  l_res := utl_http.get_response(l_req);
  utl_http.get_header_by_name(l_res, 'Location', l_back);
  utl_http.end_response(l_res);
  utl_http.set_follow_redirect(3);
  ocd_oauth.complete_authorization(param(l_back, 'state'), param(l_back, 'code'));
  commit;
  n := ocd_sync.refresh(g_project, g_env);

  l_blob := ocd_snapshot.download_artifact(g_project, artifact('INTEGRATION', 'ORDER_SYNC', '01.00.0000'), l_file);
  t(l_file = 'ORDER_SYNC_01.00.0000.iar' and rawtohex(dbms_lob.substr(l_blob, 4, 1)) = '504B0304',
    'download integration');
  s1 := ocd_snapshot.capture(g_project, artifact('INTEGRATION', 'ORDER_SYNC', '01.00.0000'), 'v1');
  s2 := ocd_snapshot.capture(g_project, artifact('INTEGRATION', 'ORDER_SYNC', '01.01.0000'), 'v2');
  t(ocd_snapshot.capture(g_project, artifact('INTEGRATION', 'ORDER_SYNC', '01.01.0000'), 'again') = s2,
    'capturing unchanged content adds no revision');
  select count(*) into n from table(ocd_diff.summary(s1, s2))
   where change_type = 'ADDED' and category = 'ACTIVITY' and name = 'invoke NotifyERP';
  t(n = 1, 'captured versions compare');
  l1 := ocd_snapshot.capture(g_project, artifact('LOOKUP', 'Country'), 'lookup');
  select count(*) into n from ocd_snapshot_files where snapshot_id = l1 and cmp_path = 'Country.csv';
  t(n = 1, 'capture lookup');
  l1 := ocd_snapshot.capture(g_project, artifact('LIBRARY', 'UTILS', '01.00.0000'), 'library');
  t(l1 > 0, 'capture library');
  l_blob := ocd_snapshot.download_artifact(g_project, artifact('CONNECTION', 'REST_SRC'), l_file);
  t(l_file = 'REST_SRC.json' and instr(utl_raw.cast_to_varchar2(dbms_lob.substr(l_blob, 2000, 1)), 'REST_SRC') > 0,
    'download connection metadata');
  begin
    l1 := ocd_snapshot.capture(g_sales, artifact('LOOKUP', 'Country'), 'x');
    t(false, 'no role on the other project');
  exception
    when others then
      if sqlcode <> -20001 then raise; end if;
      t(true, 'capture needs a role on that project');
  end;
  dbms_session.set_identifier('t2_out');
  begin
    l_blob := ocd_snapshot.download_artifact(g_sales, artifact('LOOKUP', 'Country'), l_file);
    t(false, 'artifact outside the project scope');
  exception
    when others then
      if sqlcode <> -20001 then raise; end if;
      t(true, 'artifact outside the project scope is refused');
  end;
  if l_had_uri = 0 then delete from ocd_settings where name = 'OAUTH_REDIRECT_URI'; end if;
  commit;
end;
/
prompt test_versioning: all passed
exit
