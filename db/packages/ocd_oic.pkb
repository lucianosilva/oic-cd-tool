create or replace package body ocd_oic as
  c_api_root constant varchar2(30) := '/ic/api/integration/v1';

  procedure fail(p_code pls_integer, p_msg varchar2) is
  begin
    raise_application_error(p_code, p_msg);
  end;

  function url_encode(p_value varchar2) return varchar2 is
  begin
    return utl_url.escape(p_value, true, 'AL32UTF8');
  end;

  function request_url(p_env_id number, p_path varchar2, p_query varchar2) return varchar2 is
    l_base     ocd_environments.base_url%type;
    l_instance ocd_environments.service_instance%type;
  begin
    select base_url, service_instance into l_base, l_instance
      from ocd_environments where env_id = p_env_id and is_active = 'Y';
    return rtrim(l_base, '/') || c_api_root || p_path || '?'
      || case when p_query is not null then p_query || '&' end
      || 'integrationInstance=' || url_encode(l_instance);
  exception
    when no_data_found then fail(ocd_sec.e_invalid, 'Environment not found or inactive.');
  end;

  procedure add_header(p_name varchar2, p_value varchar2) is
    l_i pls_integer := apex_web_service.g_request_headers.count + 1;
  begin
    apex_web_service.g_request_headers(l_i).name := p_name;
    apex_web_service.g_request_headers(l_i).value := p_value;
  end;

  -- Single HTTP exchange used by all public calls. Exactly one of p_response_text / p_response_blob is set.
  -- A 401 is retried once after forcing a token refresh (token revoked or clocks out of step).
  procedure request(p_env_id number, p_method varchar2, p_path varchar2, p_query varchar2,
                    p_binary boolean, p_response_text out nocopy clob, p_response_blob out nocopy blob,
                    p_content_type varchar2 default null, p_body_text clob default empty_clob(),
                    p_body_blob blob default empty_blob(), p_multipart boolean default false,
                    p_parts apex_web_service.t_multipart_parts default cast(null as apex_web_service.t_multipart_parts),
                    p_override varchar2 default null) is
    l_url    varchar2(32767) := request_url(p_env_id, p_path, p_query);
    l_token  clob;
    l_body   blob := p_body_blob;
    l_error  varchar2(2000);
  begin
    g_last_status := null;
    for attempt in 1 .. 2 loop
      l_token := ocd_oauth.access_token(p_env_id);
      apex_web_service.g_request_headers.delete;
      apex_web_service.g_request_cookies.delete;
      if p_multipart then
        -- also sets the multipart Content-Type header with its boundary
        l_body := apex_web_service.generate_request_body(p_parts);
      end if;
      add_header('Authorization', 'Bearer ' || to_char(l_token));
      add_header('Accept', case when p_binary then 'application/octet-stream' else 'application/json' end);
      if p_content_type is not null then add_header('Content-Type', p_content_type); end if;
      if p_override is not null then add_header('X-HTTP-Method-Override', p_override); end if;
      begin
        if p_binary then
          p_response_blob := apex_web_service.make_rest_request_b(
            p_url => l_url, p_http_method => p_method, p_body => p_body_text, p_body_blob => l_body);
        else
          p_response_text := apex_web_service.make_rest_request(
            p_url => l_url, p_http_method => p_method, p_body => p_body_text, p_body_blob => l_body);
        end if;
      exception
        when others then
          apex_web_service.g_request_headers.delete;
          fail(ocd_sec.e_oic, 'Could not reach OIC: ' || substr(sqlerrm, 1, 500));
      end;
      apex_web_service.g_request_headers.delete;
      g_last_status := apex_web_service.g_status_code;
      exit when g_last_status <> 401 or attempt = 2;
      ocd_oauth.expire_access_token(p_env_id);
    end loop;

    if g_last_status not between 200 and 299 then
      if p_binary then
        if dbms_lob.getlength(p_response_blob) > 0 then
          l_error := utl_i18n.raw_to_char(dbms_lob.substr(p_response_blob, 500, 1), 'AL32UTF8');
        end if;
      else
        l_error := substr(p_response_text, 1, 500);
      end if;
      fail(ocd_sec.e_oic, 'OIC returned HTTP ' || g_last_status || ': ' || l_error);
    end if;
  end;

  function get_json(p_env_id number, p_path varchar2, p_query varchar2 default null) return clob is
    l_text clob;
    l_blob blob;
  begin
    request(p_env_id, 'GET', p_path, p_query, false, l_text, l_blob);
    return l_text;
  end;

  function get_blob(p_env_id number, p_path varchar2, p_query varchar2 default null,
                    p_method varchar2 default 'GET') return blob is
    l_text clob;
    l_blob blob;
  begin
    request(p_env_id, upper(p_method), p_path, p_query, true, l_text, l_blob);
    return l_blob;
  end;

  function send_json(p_env_id number, p_method varchar2, p_path varchar2, p_body clob) return clob is
    l_text  clob;
    l_blob  blob;
    l_patch boolean := upper(p_method) = 'PATCH';
  begin
    request(p_env_id, case when l_patch then 'POST' else upper(p_method) end, p_path, null, false,
            l_text, l_blob, p_content_type => 'application/json', p_body_text => nvl(p_body, empty_clob()),
            p_override => case when l_patch then 'PATCH' end);
    return l_text;
  end;

  function send_file(p_env_id number, p_method varchar2, p_path varchar2, p_file_name varchar2,
                     p_content blob, p_parts_json varchar2 default null) return clob is
    l_parts apex_web_service.t_multipart_parts;
    l_extra json_object_t := json_object_t();
    l_keys  json_key_list;
    l_text  clob;
    l_blob  blob;
  begin
    if p_content is null then fail(ocd_sec.e_invalid, 'There is no file content to send.'); end if;
    if p_parts_json is not null then
      l_extra := json_object_t.parse(p_parts_json);
    end if;
    -- The documented cURL imports send "type"; callers may override it (library imports do).
    if not l_extra.has('type') then
      l_extra.put('type', 'application/octet-stream');
    end if;
    apex_web_service.append_to_multipart(p_multipart => l_parts, p_name => 'file', p_filename => p_file_name,
                                         p_content_type => 'application/octet-stream', p_body_blob => p_content);
    l_keys := l_extra.get_keys;
    for i in 1 .. l_keys.count loop
      apex_web_service.append_to_multipart(p_multipart => l_parts, p_name => l_keys(i),
                                           p_body => to_clob(l_extra.get_string(l_keys(i))));
    end loop;
    request(p_env_id, upper(p_method), p_path, null, false, l_text, l_blob,
            p_multipart => true, p_parts => l_parts);
    return l_text;
  end;
end ocd_oic;
/
