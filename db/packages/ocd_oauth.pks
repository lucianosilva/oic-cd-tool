create or replace package ocd_oauth as
  -- OAuth 2.0 authorization code + PKCE, one grant per user per environment.
  -- Redirect URI is read from ocd_settings name 'OAUTH_REDIRECT_URI'.
  function start_authorization(p_env_id number) return varchar2;   -- URL to send the browser to
  procedure complete_authorization(p_state varchar2, p_code varchar2); -- current user must own the state
  function has_token(p_env_id number) return boolean;
  function has_token_yn(p_env_id number) return varchar2;
  -- Valid access token of the current user, refreshing when needed. Raises e_oauth_required.
  function access_token(p_env_id number) return clob;
  procedure forget_token(p_env_id number);
  -- Marks the current user's access token as expired so the next call refreshes it (used after a 401).
  procedure expire_access_token(p_env_id number);
end ocd_oauth;
/
