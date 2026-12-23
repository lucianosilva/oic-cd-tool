create or replace package ocd_oic as
  -- Thin client for the OIC Developer API using the current user's token.
  -- p_path starts after /ic/api/integration/v1, e.g. '/integrations'. integrationInstance is appended.
  -- p_query is an already URL-encoded 'a=b&c=d' without leading '?'.
  -- Non-2xx raises ocd_sec.e_oic with status and the start of the body.
  g_last_status pls_integer;

  function url_encode(p_value varchar2) return varchar2;
  function get_json(p_env_id number, p_path varchar2, p_query varchar2 default null) return clob;
  function get_blob(p_env_id number, p_path varchar2, p_query varchar2 default null,
                    p_method varchar2 default 'GET') return blob;
  -- p_method POST or PUT, or PATCH (sent as POST + X-HTTP-Method-Override). Returns response body.
  function send_json(p_env_id number, p_method varchar2, p_path varchar2, p_body clob) return clob;
  -- multipart/form-data with part 'file' plus type=application/octet-stream and optional extra text parts
  -- given as a JSON object, e.g. {"name":"x","code":"y"}.
  function send_file(p_env_id number, p_method varchar2, p_path varchar2, p_file_name varchar2,
                     p_content blob, p_parts_json varchar2 default null) return clob;
end ocd_oic;
/
