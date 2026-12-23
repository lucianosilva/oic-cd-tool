-- OAuth, OIC client and metadata refresh tests against mock/oic_mock.py.
-- Uses organization T1 and users t1_*. Only the mock's /test environment is modified (/dev is read only).
whenever sqlerror exit failure rollback
declare
  c_mock constant varchar2(100) := 'http://host.docker.internal:8765';

  g_org number; g_dev number; g_test number; g_unlinked number;
  g_loose number; g_sales number; g_page number; g_filter number;
  g_added_redirect boolean := false;
  l_url varchar2(4000); l_url2 varchar2(4000); l_state varchar2(100); l_code varchar2(100);
  l_tok varchar2(32767); l_tok2 varchar2(32767);
  l_n number; l_total number; l_blob blob; l_text clob; l_verifier varchar2(200); l_hash varchar2(200);

  procedure t(b boolean, m varchar2) is
  begin
    if not nvl(b, false) then raise_application_error(-20999, 'FAIL ' || m); end if;
    dbms_output.put_line('ok ' || m);
  end;

  -- Asserts that the last caught error has the expected code.
  procedure expect(p_code number, p_actual number, p_msg varchar2, m varchar2) is
  begin
    if p_actual <> p_code then
      raise_application_error(-20999, 'FAIL ' || m || ': ' || p_msg);
    end if;
    dbms_output.put_line('ok ' || m);
  end;

  procedure login(p_user varchar2) is
  begin
    dbms_session.set_identifier(p_user);
  end;

  procedure cleanup is
  begin
    delete from ocd_projects where org_id in (select org_id from ocd_organizations where code = 'T1');
    delete from ocd_environments where org_id in (select org_id from ocd_organizations where code = 'T1');
    delete from ocd_organizations where code = 'T1';
    delete from ocd_audit_log where username like 't1\_%' escape '\';
    delete from ocd_users where username like 't1\_%' escape '\';
    commit;
  end;

  function new_env(p_code varchar2, p_stage varchar2, p_path varchar2) return number is
    l_id number;
    l_secret raw(2000) := ocd_sec.encrypt_text('t1-client-secret');
  begin
    insert into ocd_environments (org_id, code, name, stage, base_url, service_instance, idcs_url, client_id,
                                  client_secret_enc, scope, created_by)
    values (g_org, p_code, p_code, p_stage, c_mock || p_path, 'mock-instance', c_mock || p_path, 't1-client',
            l_secret, 'urn:opc:resource:consumer::all', ocd_sec.current_user_id)
    returning env_id into l_id;
    return l_id;
  end;

  function new_project(p_code varchar2, p_oic varchar2, p_filter varchar2) return number is
    l_id number;
  begin
    insert into ocd_projects (org_id, code, name, oic_project_code, name_filter, created_by)
    values (g_org, p_code, p_code, p_oic, p_filter, ocd_sec.current_user_id)
    returning project_id into l_id;
    return l_id;
  end;

  procedure member(p_project number, p_username varchar2, p_role varchar2) is
  begin
    insert into ocd_project_members (project_id, user_id, role_code)
    select p_project, user_id, p_role from ocd_users where username = p_username;
  end;

  -- Plays the browser: opens the authorization URL without following the redirect back.
  function redirect_of(p_url varchar2) return varchar2 is
    l_req utl_http.req;
    l_res utl_http.resp;
    l_location varchar2(4000);
  begin
    utl_http.set_follow_redirect(0);
    l_req := utl_http.begin_request(p_url);
    l_res := utl_http.get_response(l_req);
    utl_http.get_header_by_name(l_res, 'Location', l_location);
    utl_http.end_response(l_res);
    utl_http.set_follow_redirect(3);
    return l_location;
  end;

  function param(p_url varchar2, p_name varchar2) return varchar2 is
  begin
    return utl_url.unescape(regexp_substr(p_url, '[?&]' || p_name || '=([^&]*)', 1, 1, null, 1));
  end;

  procedure authorize(p_env number) is
    l_back varchar2(4000);
  begin
    l_back := redirect_of(ocd_oauth.start_authorization(p_env));
    ocd_oauth.complete_authorization(param(l_back, 'state'), param(l_back, 'code'));
    commit;
  end;

  procedure reset_mock_test is
    l_req utl_http.req;
    l_res utl_http.resp;
  begin
    l_req := utl_http.begin_request(c_mock || '/test/__reset', 'POST');
    utl_http.set_header(l_req, 'Content-Length', '0');
    l_res := utl_http.get_response(l_req);
    utl_http.end_response(l_res);
  end;

  function artifacts(p_env number, p_type varchar2 default null, p_removed varchar2 default 'N') return number is
    l_c number;
  begin
    select count(*) into l_c from ocd_artifacts
     where env_id = p_env and is_removed = p_removed and artifact_type = nvl(p_type, artifact_type);
    return l_c;
  end;

  function has_artifact(p_env number, p_type varchar2, p_id varchar2, p_version varchar2 default '-',
                        p_removed varchar2 default 'N') return boolean is
    l_c number;
  begin
    select count(*) into l_c from ocd_artifacts
     where env_id = p_env and artifact_type = p_type and identifier = p_id and oic_version = p_version
       and is_removed = p_removed;
    return l_c = 1;
  end;

  procedure expire_row(p_env number) is
  begin
    update ocd_user_tokens set access_expires_at = systimestamp - interval '1' hour
     where env_id = p_env and user_id = ocd_sec.current_user_id;
    commit;
  end;
begin
  apex_util.set_workspace('OCD');
  login('admin');
  reset_mock_test;
  cleanup;

  select count(*) into l_n from ocd_settings where name = 'OAUTH_REDIRECT_URI';
  if l_n = 0 then
    insert into ocd_settings values ('OAUTH_REDIRECT_URI', 'http://localhost/ocd/oauth-callback');
    g_added_redirect := true;
  end if;

  insert into ocd_organizations (code, name, created_by) values ('T1', 'Test org T1', ocd_sec.current_user_id)
  returning org_id into g_org;
  for u in (select column_value name from table(sys.odcivarchar2list('t1_dev', 't1_viewer', 't1_out'))) loop
    l_n := ocd_sec.create_user(u.name, u.name || '@example.com', u.name, 'ChangeMe-12345', 'N', 'N');
  end loop;
  g_dev := new_env('DEV', 'DEV', '/dev');
  g_test := new_env('TEST', 'TEST', '/test');
  g_unlinked := new_env('OTHER', 'DEV', '/dev');
  g_loose := new_project('LOOSE', null, null);
  g_sales := new_project('SALES', 'SALES', null);
  g_page := new_project('PAGE', 'T1PAGE', null);
  g_filter := new_project('FILTER', null, 'order');
  for p in (select project_id from ocd_projects where org_id = g_org) loop
    insert into ocd_project_environments values (p.project_id, g_dev);
    insert into ocd_project_environments values (p.project_id, g_test);
    member(p.project_id, 't1_dev', 'DEVELOPER');
  end loop;
  member(g_loose, 't1_viewer', 'VIEWER');
  commit;

  -- authorization required and role checks before any grant
  login('t1_dev');
  t(not ocd_oauth.has_token(g_dev) and ocd_oauth.has_token_yn(g_dev) = 'N', 'no token yet');
  begin
    l_n := ocd_sync.refresh(g_loose, g_dev);
    t(false, 'refresh without authorization must fail');
  exception when others then expect(-20004, sqlcode, sqlerrm, 'refresh without authorization raises e_oauth_required');
  end;
  login('t1_out');
  begin
    l_url := ocd_oauth.start_authorization(g_dev);
    t(false, 'outsider authorize');
  exception when others then expect(-20001, sqlcode, sqlerrm, 'non member cannot authorize an environment');
  end;
  begin
    l_n := ocd_sync.refresh(g_loose, g_dev);
    t(false, 'outsider refresh');
  exception when others then expect(-20001, sqlcode, sqlerrm, 'non member cannot refresh');
  end;

  -- authorization code + PKCE
  login('t1_dev');
  l_url := ocd_oauth.start_authorization(g_dev);
  t(l_url like c_mock || '/dev/oauth2/v1/authorize?response_type=code&%', 'authorize URL endpoint');
  t(param(l_url, 'scope') = 'urn:opc:resource:consumer::all offline_access', 'scope has offline_access');
  t(param(l_url, 'code_challenge_method') = 'S256' and param(l_url, 'client_id') = 't1-client', 'PKCE parameters');
  l_state := param(l_url, 'state');
  select code_verifier into l_verifier from ocd_oauth_states where state = l_state;
  select rtrim(translate(replace(replace(utl_raw.cast_to_varchar2(utl_encode.base64_encode(
           standard_hash(l_verifier, 'SHA256'))), chr(13)), chr(10)), '+/', '-_'), '=')
    into l_hash from dual;
  t(length(l_verifier) >= 43 and param(l_url, 'code_challenge') = l_hash, 'code challenge is S256 of verifier');
  l_url2 := redirect_of(l_url);
  l_code := param(l_url2, 'code');
  t(l_code is not null and param(l_url2, 'state') = l_state, 'identity domain redirects with code and state');

  login('t1_viewer');
  begin
    ocd_oauth.complete_authorization(l_state, l_code);
    t(false, 'foreign state');
  exception when others then expect(-20001, sqlcode, sqlerrm, 'state is bound to the user who started');
  end;
  login('t1_dev');
  ocd_oauth.complete_authorization(l_state, l_code);
  commit;
  t(ocd_oauth.has_token(g_dev), 'token stored');
  select count(*) into l_n from ocd_user_tokens
   where env_id = g_dev and instr(utl_raw.cast_to_varchar2(dbms_lob.substr(access_token_enc, 2000, 1)), 'at-') <> 1
     and instr(utl_raw.cast_to_varchar2(dbms_lob.substr(refresh_token_enc, 2000, 1)), 'rt-') <> 1;
  t(l_n = 1, 'tokens are encrypted at rest');
  begin
    ocd_oauth.complete_authorization(l_state, l_code);
    t(false, 'state reuse');
  exception when others then expect(-20001, sqlcode, sqlerrm, 'state is single use');
  end;
  l_url := ocd_oauth.start_authorization(g_dev);
  l_state := param(l_url, 'state');
  update ocd_oauth_states set created_at = systimestamp - interval '11' minute where state = l_state;
  commit;
  begin
    ocd_oauth.complete_authorization(l_state, 'x');
    t(false, 'expired state');
  exception when others then expect(-20001, sqlcode, sqlerrm, 'state expires after 10 minutes');
  end;

  l_url2 := redirect_of(ocd_oauth.start_authorization(g_dev));
  l_state := param(l_url2, 'state');
  update ocd_oauth_states set code_verifier = rpad('x', 43, 'x') where state = l_state;
  commit;
  begin
    ocd_oauth.complete_authorization(param(l_url2, 'state'), param(l_url2, 'code'));
    t(false, 'wrong verifier');
  exception when others then expect(-20003, sqlcode, sqlerrm, 'code exchange fails with a wrong PKCE verifier');
  end;

  -- refresh of expired and rejected tokens
  l_tok := ocd_oauth.access_token(g_dev);
  t(l_tok like 'at-%' and ocd_oauth.access_token(g_dev) = l_tok, 'valid token is reused');
  expire_row(g_dev);
  l_tok2 := ocd_oauth.access_token(g_dev);
  t(l_tok2 like 'at-%' and l_tok2 <> l_tok, 'expired token is refreshed');
  update ocd_user_tokens
     set access_token_enc = ocd_sec.encrypt(to_blob(utl_raw.cast_to_raw('at-revoked'))),
         access_expires_at = systimestamp + interval '1' hour
   where env_id = g_dev and user_id = ocd_sec.current_user_id;
  commit;
  l_text := ocd_oic.get_json(g_dev, '/integrations');
  t(ocd_oic.g_last_status = 200 and ocd_oauth.access_token(g_dev) <> 'at-revoked', '401 triggers refresh and retry');
  update ocd_user_tokens
     set refresh_token_enc = ocd_sec.encrypt(to_blob(utl_raw.cast_to_raw('revoked')))
   where env_id = g_dev and user_id = ocd_sec.current_user_id;
  expire_row(g_dev);
  begin
    l_tok := ocd_oauth.access_token(g_dev);
    t(false, 'revoked refresh token');
  exception when others then expect(-20004, sqlcode, sqlerrm, 'revoked refresh token requires new authorization');
  end;
  t(not ocd_oauth.has_token(g_dev), 'revoked grant is removed');
  authorize(g_dev);
  authorize(g_test);
  t(ocd_oauth.has_token(g_dev) and ocd_oauth.has_token(g_test), 'authorized DEV and TEST');

  -- refresh: loose scope
  l_total := ocd_sync.refresh(g_loose, g_dev);
  commit;
  t(l_total >= 6 and l_total = artifacts(g_dev), 'loose refresh stored ' || l_total || ' artifacts');
  t(has_artifact(g_dev, 'INTEGRATION', 'ORDER_SYNC', '01.00.0000')
    and has_artifact(g_dev, 'INTEGRATION', 'ORDER_SYNC', '01.01.0000'), 'integration versions');
  t(has_artifact(g_dev, 'LOOKUP', 'Country') and has_artifact(g_dev, 'LIBRARY', 'UTILS', '01.00.0000')
    and has_artifact(g_dev, 'CONNECTION', 'REST_SRC'), 'lookup, library and connection');
  t(not has_artifact(g_dev, 'INTEGRATION', 'INVOICE_SEND', '01.00.0000'), 'project integrations not in loose scope');
  select count(*) into l_n from ocd_artifacts
   where env_id = g_dev and identifier = 'ORDER_SYNC' and oic_version = '01.00.0000' and status = 'ACTIVATED'
     and oic_updated_at = timestamp '2026-12-01 10:00:00 +00:00' and oic_updated_by = 'mock@example.com'
     and name = 'Order Sync' and json_value(raw_json, '$.id') = 'ORDER_SYNC|01.00.0000';
  t(l_n = 1, 'metadata columns');
  t(ocd_sync.refresh(g_loose, g_dev) = l_total and artifacts(g_dev) = l_total, 'second refresh is idempotent');

  -- refresh: project scope
  l_n := ocd_sync.refresh(g_sales, g_dev);
  commit;
  t(has_artifact(g_dev, 'INTEGRATION', 'INVOICE_SEND', '01.00.0000') and has_artifact(g_dev, 'LOOKUP', 'SalesRegion'),
    'project scope refresh');
  t(artifacts(g_dev) = l_total + l_n and artifacts(g_dev, p_removed => 'Y') = 0, 'scopes do not flag each other');

  -- removal flagging respects the loose name filter
  insert into ocd_artifacts (env_id, artifact_type, identifier, oic_version, name, refreshed_at)
  values (g_dev, 'INTEGRATION', 'ORDER_GONE', '01.00.0000', 'gone', systimestamp - interval '1' day);
  insert into ocd_artifacts (env_id, artifact_type, identifier, oic_version, name, refreshed_at)
  values (g_dev, 'INTEGRATION', 'ZZZ_GONE', '01.00.0000', 'gone', systimestamp - interval '1' day);
  l_n := ocd_sync.refresh(g_filter, g_dev);
  t(has_artifact(g_dev, 'INTEGRATION', 'ORDER_GONE', '01.00.0000', 'Y')
    and has_artifact(g_dev, 'INTEGRATION', 'ZZZ_GONE', '01.00.0000', 'N'), 'filtered refresh flags only its prefix');
  l_n := ocd_sync.refresh(g_loose, g_dev);
  t(has_artifact(g_dev, 'INTEGRATION', 'ZZZ_GONE', '01.00.0000', 'Y'), 'loose refresh flags removed artifacts');
  commit;

  -- viewer may refresh after authorizing; unlinked environment is rejected
  login('t1_viewer');
  authorize(g_dev);
  t(ocd_sync.refresh(g_loose, g_dev) > 0, 'viewer can refresh');
  commit;
  login('t1_dev');
  begin
    l_n := ocd_sync.refresh(g_loose, g_unlinked);
    t(false, 'unlinked');
  exception when others then expect(-20002, sqlcode, sqlerrm, 'environment must be linked to the project');
  end;

  -- pagination and removal, on the mock /test environment
  for i in 1 .. 205 loop
    l_text := ocd_oic.send_json(g_test, 'POST', '/projects/T1PAGE/lookups',
      '{"name":"T1_LK_' || to_char(i, 'FM000') || '","columns":["a","b"],"rows":[]}');
  end loop;
  l_n := ocd_sync.refresh(g_page, g_test);
  commit;
  t(l_n = 205 and artifacts(g_test, 'LOOKUP') = 205, 'pagination reads all pages (205 lookups)');
  reset_mock_test;
  authorize(g_test);
  l_n := ocd_sync.refresh(g_page, g_test);
  commit;
  t(l_n = 0 and artifacts(g_test, p_removed => 'Y') = 205, 'vanished artifacts are flagged removed');

  -- client: binary download, multipart import, PATCH, PUT, errors
  l_blob := ocd_oic.get_blob(g_dev, '/integrations/' || ocd_oic.url_encode('ORDER_SYNC|01.01.0000') || '/archive');
  t(ocd_oic.url_encode('ORDER_SYNC|01.01.0000') = 'ORDER_SYNC%7C01.01.0000'
    and rawtohex(dbms_lob.substr(l_blob, 2, 1)) = '504B', 'binary download of an .iar');
  l_text := ocd_oic.send_file(g_test, 'POST', '/integrations/archive', 'ORDER_SYNC.iar', l_blob);
  t(ocd_oic.g_last_status = 204, 'multipart import (add)');
  t(dbms_lob.getlength(ocd_oic.get_blob(g_test, '/integrations/ORDER_SYNC%7C01.01.0000/archive'))
    = dbms_lob.getlength(l_blob), 'imported file arrives byte for byte');
  l_text := ocd_oic.send_file(g_test, 'PUT', '/integrations/archive', 'ORDER_SYNC.iar', l_blob);
  t(ocd_oic.g_last_status = 200, 'multipart import (replace)');
  begin
    l_text := ocd_oic.send_file(g_test, 'POST', '/integrations/archive', 'ORDER_SYNC.iar', l_blob);
    t(false, 'conflict');
  exception when others then
    expect(-20003, sqlcode, sqlerrm, 'HTTP error raises e_oic');
    t(ocd_oic.g_last_status = 409, 'status 409 exposed');
  end;
  l_text := ocd_oic.send_json(g_test, 'PATCH', '/integrations/ORDER_SYNC%7C01.01.0000', '{"status":"ACTIVATED"}');
  t(json_value(l_text, '$.status') = 'ACTIVATED', 'PATCH through method override');
  l_text := ocd_oic.send_json(g_test, 'PUT', '/lookups/Country',
                              '{"name":"Country","columns":["code","name"],"rows":[{"rowData":["PT","Portugal"]}]}');
  t(ocd_oic.get_json(g_test, '/lookups/Country') like '%Portugal%', 'PUT lookup');
  t(utl_raw.cast_to_varchar2(dbms_lob.substr(ocd_oic.get_blob(g_test, '/lookups/Country/archive'), 2000, 1))
    like 'DVM,Country%PT,Portugal%', 'lookup download');
  begin
    l_blob := ocd_oic.get_blob(g_test, '/integrations/NOPE%7C01.00.0000/archive');
    t(false, '404');
  exception when others then
    expect(-20003, sqlcode, sqlerrm, 'binary 404 raises e_oic');
    t(sqlerrm like '%404%not found%', 'error message carries status and body');
  end;

  ocd_oauth.forget_token(g_test);
  t(not ocd_oauth.has_token(g_test), 'forget_token');
  select count(*) into l_n from ocd_audit_log
   where username like 't1\_%' escape '\' and regexp_like(detail, '(at|rt)-[0-9a-f]{32}');
  t(l_n = 0, 'no tokens in the audit log');

  login('admin');
  cleanup;
  reset_mock_test;
  if g_added_redirect then
    delete from ocd_settings where name = 'OAUTH_REDIRECT_URI';
  end if;
  commit;
  dbms_output.put_line('ALL OIC TESTS PASSED');
end;
/
