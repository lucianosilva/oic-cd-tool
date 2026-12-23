create or replace package ocd_sec as
  -- Errors: -20001 not authorized, -20002 invalid input, -20003 OIC/HTTP error, -20004 authorization with OIC required
  e_not_authorized  constant pls_integer := -20001;
  e_invalid         constant pls_integer := -20002;
  e_oic             constant pls_integer := -20003;
  e_oauth_required  constant pls_integer := -20004;

  -- APEX APP_USER, or CLIENT_IDENTIFIER outside APEX (jobs, tests).
  function current_username return varchar2;
  function current_user_id return number;

  function needs_setup return boolean;
  procedure first_setup(p_username varchar2, p_email varchar2, p_full_name varchar2, p_password varchar2,
                        p_org_code varchar2, p_org_name varchar2);
  -- Internal helper: callers authorize first.
  function create_user(p_username varchar2, p_email varchar2, p_full_name varchar2, p_password varchar2,
                       p_is_platform_admin varchar2 default 'N', p_must_change varchar2 default 'Y') return number;
  -- APEX custom authentication function.
  function authenticate(p_username in varchar2, p_password in varchar2) return boolean;
  procedure change_password(p_old_password varchar2, p_new_password varchar2);
  procedure set_password(p_user_id number, p_new_password varchar2, p_must_change varchar2 default 'Y');

  function is_platform_admin return boolean;
  -- p_roles is a colon separated list. Platform admins have every role.
  function has_role(p_project_id number, p_roles varchar2) return boolean;
  procedure assert_role(p_project_id number, p_roles varchar2);
  procedure assert_platform_admin;
  function can_manage_org_envs(p_org_id number) return boolean;
  -- Y/N wrapper usable from SQL and APEX authorization schemes.
  function has_role_yn(p_project_id number, p_roles varchar2) return varchar2;

  function encrypt(p_clear blob) return blob;
  function decrypt(p_encrypted blob) return blob;
  function encrypt_text(p_clear varchar2) return raw;   -- up to about 1900 bytes
  function decrypt_text(p_encrypted raw) return varchar2;
  function sha256(p_data blob) return varchar2;
  function sha256_clob(p_data clob) return varchar2;

  procedure audit(p_action varchar2, p_project_id number default null, p_env_id number default null,
                  p_detail varchar2 default null);
end ocd_sec;
/
