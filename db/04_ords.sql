-- OIC CD Tool - OAuth redirect endpoint. Run as the application schema, after 03_views.sql.
-- The identity domain sends the browser here (code and state in the query string). The handler only looks up
-- which APEX session started that authorization and redirects back to it; the APEX page, signed in as the
-- same user, exchanges the code. No token or credential passes through this endpoint in clear form.
-- Resulting URL: https://<host>/ords/<schema alias>/ocd/oauth/callback
set define off
begin
  ords.enable_schema;
  ords.define_module(p_module_name => 'ocd.oauth', p_base_path => '/ocd/oauth/');
  ords.define_template(p_module_name => 'ocd.oauth', p_pattern => 'callback');
  ords.define_handler(
    p_module_name => 'ocd.oauth',
    p_pattern     => 'callback',
    p_method      => 'GET',
    p_source_type => ords.source_type_plsql,
    p_source      => q'[
declare
  l_url ocd_oauth_returns.return_url%type;
  function esc(p_value varchar2) return varchar2 is
  begin
    return utl_url.escape(substr(p_value, 1, 2000), true, 'UTF-8');
  end;
begin
  delete from ocd_oauth_returns
   where state = :state and created_at > systimestamp - interval '15' minute
  returning return_url into l_url;
  if l_url is null then
    :status_code := 400;
    owa_util.mime_header('text/plain', true, 'utf-8');
    htp.p('Autorizacao invalida ou expirada. Volte ao OIC CD Tool e use "Conectar ao OIC" novamente.');
  else
    :status_code := 302;
    :forward_location := l_url || case when instr(l_url, '?') > 0 then '&' else '?' end
      || 'p30_state=' || esc(:state) || '&p30_code=' || esc(:code) || '&p30_error=' || esc(:error);
  end if;
  commit;
end;
]');
  -- Redirect status and location are returned as out parameters of the handler.
  ords.define_parameter(p_module_name => 'ocd.oauth', p_pattern => 'callback', p_method => 'GET',
    p_name => 'Location', p_bind_variable_name => 'forward_location', p_source_type => 'HEADER',
    p_param_type => 'STRING', p_access_method => 'OUT');
  ords.define_parameter(p_module_name => 'ocd.oauth', p_pattern => 'callback', p_method => 'GET',
    p_name => 'X-ORDS-STATUS-CODE', p_bind_variable_name => 'status_code', p_source_type => 'HEADER',
    p_param_type => 'INT', p_access_method => 'OUT');
  commit;
end;
/
