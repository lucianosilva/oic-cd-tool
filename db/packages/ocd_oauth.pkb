create or replace package body ocd_oauth as
  c_state_minutes  constant pls_integer := 10;
  -- Tokens expiring within this margin are refreshed before use.
  c_margin_seconds constant pls_integer := 60;

  procedure fail(p_code pls_integer, p_msg varchar2) is
  begin
    raise_application_error(p_code, p_msg);
  end;

  procedure fail_authorization_required is
  begin
    fail(ocd_sec.e_oauth_required, 'Authorize this environment with your OIC account before continuing.');
  end;

  function environment(p_env_id number) return ocd_environments%rowtype is
    l_env ocd_environments%rowtype;
  begin
    select * into l_env from ocd_environments where env_id = p_env_id and is_active = 'Y';
    return l_env;
  exception
    when no_data_found then fail(ocd_sec.e_invalid, 'Environment not found or inactive.');
  end;

  -- A user may use an environment through a project linked to it, or when managing the organization.
  procedure assert_env_access(p_env ocd_environments%rowtype, p_user_id number) is
    l_n number;
  begin
    if ocd_sec.can_manage_org_envs(p_env.org_id) then return; end if;
    select count(*) into l_n
      from ocd_project_members m
      join ocd_project_environments pe on pe.project_id = m.project_id
     where m.user_id = p_user_id and pe.env_id = p_env.env_id;
    if l_n = 0 then
      fail(ocd_sec.e_not_authorized, 'You are not a member of a project that uses this environment.');
    end if;
  end;

  function redirect_uri return varchar2 is
    l_uri ocd_settings.value%type;
  begin
    select value into l_uri from ocd_settings where name = 'OAUTH_REDIRECT_URI';
    if l_uri is null then raise no_data_found; end if;
    return l_uri;
  exception
    when no_data_found then fail(ocd_sec.e_invalid, 'The setting OAUTH_REDIRECT_URI is not configured.');
  end;

  function base64url(p_data raw) return varchar2 is
  begin
    return rtrim(translate(replace(replace(utl_raw.cast_to_varchar2(utl_encode.base64_encode(p_data)),
                                           chr(13)), chr(10)), '+/', '-_'), '=');
  end;

  function to_blob_utf8(p_text clob) return blob is
  begin
    return apex_util.clob_to_blob(p_clob => p_text, p_charset => 'AL32UTF8');
  end;

  function to_clob_utf8(p_data blob) return clob is
  begin
    return apex_util.blob_to_clob(p_blob => p_data, p_charset => 'AL32UTF8');
  end;

  -- Calls the identity domain token endpoint with Basic client authentication.
  -- Response bodies are never logged or echoed because they carry tokens.
  procedure token_request(p_env ocd_environments%rowtype, p_body clob, p_status out pls_integer,
                          p_json out json_object_t) is
    l_response clob;
    l_secret   varchar2(2000) := ocd_sec.decrypt_text(p_env.client_secret_enc);
  begin
    if l_secret is null then
      fail(ocd_sec.e_invalid, 'The environment has no client secret configured.');
    end if;
    apex_web_service.g_request_headers.delete;
    apex_web_service.g_request_headers(1).name := 'Content-Type';
    apex_web_service.g_request_headers(1).value := 'application/x-www-form-urlencoded';
    apex_web_service.g_request_headers(2).name := 'Accept';
    apex_web_service.g_request_headers(2).value := 'application/json';
    begin
      l_response := apex_web_service.make_rest_request(
        p_url => rtrim(p_env.idcs_url, '/') || '/oauth2/v1/token', p_http_method => 'POST',
        p_username => p_env.client_id, p_password => l_secret, p_body => p_body);
    exception
      when others then
        apex_web_service.g_request_headers.delete;
        fail(ocd_sec.e_oic, 'Could not reach the identity domain: ' || substr(sqlerrm, 1, 500));
    end;
    apex_web_service.g_request_headers.delete;
    p_status := apex_web_service.g_status_code;
    begin
      p_json := json_object_t.parse(l_response);
    exception
      when others then p_json := json_object_t();
    end;
  end;

  procedure fail_token(p_status pls_integer, p_json json_object_t) is
  begin
    fail(ocd_sec.e_oic, 'The identity domain returned HTTP ' || p_status || ': '
         || substr(p_json.get_string('error') || ' ' || p_json.get_string('error_description'), 1, 500));
  end;

  function expiry(p_json json_object_t) return timestamp with time zone is
  begin
    return systimestamp + numtodsinterval(nvl(p_json.get_number('expires_in'), 3600), 'SECOND');
  end;

  -- Autonomous so that a grant, once obtained from the identity domain, survives a caller rollback.
  procedure store_grant(p_user_id number, p_env_id number, p_access blob, p_expires timestamp with time zone,
                        p_refresh blob) is
    pragma autonomous_transaction;
  begin
    delete from ocd_user_tokens where user_id = p_user_id and env_id = p_env_id;
    insert into ocd_user_tokens (user_id, env_id, access_token_enc, access_expires_at, refresh_token_enc)
    values (p_user_id, p_env_id, p_access, p_expires, p_refresh);
    commit;
  end;

  -- Deletes the state row before anything else so that a state can only be used once.
  procedure consume_state(p_state varchar2, p_user_id number, p_env_id out number, p_verifier out varchar2,
                          p_fresh out boolean) is
    pragma autonomous_transaction;
    l_created timestamp with time zone;
  begin
    delete from ocd_oauth_states where state = p_state and user_id = p_user_id
    returning env_id, code_verifier, created_at into p_env_id, p_verifier, l_created;
    commit;
    p_fresh := l_created > systimestamp - numtodsinterval(c_state_minutes, 'MINUTE');
  end;

  -- Autonomous: start_authorization may then be called from any context, and the state is committed
  -- before the browser leaves for the identity domain.
  function start_authorization(p_env_id number) return varchar2 is
    pragma autonomous_transaction;
    l_user      number := ocd_sec.current_user_id;
    l_env       ocd_environments%rowtype := environment(p_env_id);
    l_redirect  varchar2(4000) := redirect_uri;
    l_state     varchar2(64) := lower(rawtohex(dbms_crypto.randombytes(32)));
    l_verifier  varchar2(128) := base64url(dbms_crypto.randombytes(32));
    l_challenge varchar2(128);
    l_scope     varchar2(2000);
  begin
    assert_env_access(l_env, l_user);
    l_challenge := base64url(dbms_crypto.hash(utl_raw.cast_to_raw(l_verifier), dbms_crypto.hash_sh256));
    l_scope := trim(l_env.scope);
    if instr(' ' || l_scope || ' ', ' offline_access ') = 0 then
      l_scope := l_scope || ' offline_access';
    end if;
    delete from ocd_oauth_states
     where created_at < systimestamp - numtodsinterval(c_state_minutes, 'MINUTE');
    insert into ocd_oauth_states (state, user_id, env_id, code_verifier)
    values (l_state, l_user, p_env_id, l_verifier);
    commit;
    return rtrim(l_env.idcs_url, '/') || '/oauth2/v1/authorize?response_type=code'
      || '&client_id=' || ocd_oic.url_encode(l_env.client_id)
      || '&redirect_uri=' || ocd_oic.url_encode(l_redirect)
      || '&scope=' || ocd_oic.url_encode(l_scope)
      || '&state=' || l_state
      || '&code_challenge=' || l_challenge
      || '&code_challenge_method=S256';
  exception
    when others then
      rollback;
      raise;
  end;

  procedure complete_authorization(p_state varchar2, p_code varchar2) is
    l_user     number := ocd_sec.current_user_id;
    l_env      ocd_environments%rowtype;
    l_env_id   number;
    l_verifier varchar2(128);
    l_fresh    boolean;
    l_status   pls_integer;
    l_json     json_object_t;
    l_access   clob;
    l_refresh  clob;
  begin
    consume_state(p_state, l_user, l_env_id, l_verifier, l_fresh);
    if l_env_id is null or not nvl(l_fresh, false) then
      fail(ocd_sec.e_not_authorized, 'This authorization request is invalid or expired. Start again.');
    end if;
    if p_code is null then
      fail(ocd_sec.e_invalid, 'The identity domain did not return an authorization code.');
    end if;
    l_env := environment(l_env_id);
    assert_env_access(l_env, l_user);

    token_request(l_env,
      to_clob('grant_type=authorization_code&code=' || ocd_oic.url_encode(p_code)
              || '&redirect_uri=' || ocd_oic.url_encode(redirect_uri)
              || '&code_verifier=' || l_verifier),
      l_status, l_json);
    if l_status not between 200 and 299 then fail_token(l_status, l_json); end if;

    l_access := l_json.get_clob('access_token');
    l_refresh := l_json.get_clob('refresh_token');
    if l_access is null or l_refresh is null then
      fail(ocd_sec.e_oic, 'The identity domain did not return the expected tokens. Check that the client '
           || 'application allows the Authorization Code and Refresh Token grants.');
    end if;
    store_grant(l_user, l_env_id, ocd_sec.encrypt(to_blob_utf8(l_access)), expiry(l_json),
                ocd_sec.encrypt(to_blob_utf8(l_refresh)));
    ocd_sec.audit('OAUTH_GRANT', p_env_id => l_env_id);
  end;

  function has_token(p_env_id number) return boolean is
    l_n number;
  begin
    select count(*) into l_n
      from ocd_user_tokens t
      join ocd_users u on u.user_id = t.user_id
     where u.username = ocd_sec.current_username and u.is_active = 'Y' and t.env_id = p_env_id;
    return l_n > 0;
  end;

  function has_token_yn(p_env_id number) return varchar2 is
  begin
    return case when has_token(p_env_id) then 'Y' else 'N' end;
  end;

  -- Refreshes under a row lock: identity domains may rotate refresh tokens, so two sessions of the same
  -- user must not redeem one at the same time. Autonomous so that a rotated token is never rolled back.
  function refresh_grant(p_env ocd_environments%rowtype, p_user_id number) return clob is
    pragma autonomous_transaction;
    l_token   ocd_user_tokens%rowtype;
    l_status  pls_integer;
    l_json    json_object_t;
    l_access  clob;
    l_refresh clob;
    l_access_enc  blob;
    l_refresh_enc blob;
    l_expires timestamp with time zone;
  begin
    begin
      select * into l_token from ocd_user_tokens
       where user_id = p_user_id and env_id = p_env.env_id for update wait 60;
    exception
      when no_data_found then fail_authorization_required;
    end;
    if l_token.access_token_enc is not null
       and l_token.access_expires_at > systimestamp + numtodsinterval(c_margin_seconds, 'SECOND') then
      l_access := to_clob_utf8(ocd_sec.decrypt(l_token.access_token_enc));
      commit;
      return l_access;
    end if;

    l_refresh := to_clob_utf8(ocd_sec.decrypt(l_token.refresh_token_enc));
    token_request(p_env,
      to_clob('grant_type=refresh_token&refresh_token=' || ocd_oic.url_encode(to_char(l_refresh))),
      l_status, l_json);
    if l_json.get_string('error') = 'invalid_grant' then
      delete from ocd_user_tokens where user_id = p_user_id and env_id = p_env.env_id;
      commit;
      fail_authorization_required;
    end if;
    if l_status not between 200 and 299 then fail_token(l_status, l_json); end if;

    l_access := l_json.get_clob('access_token');
    if l_access is null then
      fail(ocd_sec.e_oic, 'The identity domain did not return an access token.');
    end if;
    l_access_enc := ocd_sec.encrypt(to_blob_utf8(l_access));
    l_expires := expiry(l_json);
    if l_json.has('refresh_token') then
      l_refresh_enc := ocd_sec.encrypt(to_blob_utf8(l_json.get_clob('refresh_token')));
    else
      l_refresh_enc := l_token.refresh_token_enc;
    end if;
    update ocd_user_tokens
       set access_token_enc = l_access_enc, access_expires_at = l_expires, refresh_token_enc = l_refresh_enc
     where user_id = p_user_id and env_id = p_env.env_id;
    commit;
    return l_access;
  exception
    when others then
      rollback;
      raise;
  end;

  function access_token(p_env_id number) return clob is
    l_user    number := ocd_sec.current_user_id;
    l_env     ocd_environments%rowtype := environment(p_env_id);
    l_access  blob;
    l_expires timestamp with time zone;
  begin
    assert_env_access(l_env, l_user);
    begin
      select access_token_enc, access_expires_at into l_access, l_expires
        from ocd_user_tokens where user_id = l_user and env_id = p_env_id;
    exception
      when no_data_found then fail_authorization_required;
    end;
    if l_access is not null and l_expires > systimestamp + numtodsinterval(c_margin_seconds, 'SECOND') then
      return to_clob_utf8(ocd_sec.decrypt(l_access));
    end if;
    return refresh_grant(l_env, l_user);
  end;

  procedure forget_token(p_env_id number) is
    l_user number := ocd_sec.current_user_id;
  begin
    delete from ocd_user_tokens where user_id = l_user and env_id = p_env_id;
    if sql%rowcount > 0 then
      ocd_sec.audit('OAUTH_REVOKE', p_env_id => p_env_id);
    end if;
  end;

  procedure expire_access_token(p_env_id number) is
    pragma autonomous_transaction;
    l_user number := ocd_sec.current_user_id;
  begin
    update ocd_user_tokens set access_expires_at = systimestamp - interval '1' second
     where user_id = l_user and env_id = p_env_id;
    commit;
  end;
end ocd_oauth;
/
