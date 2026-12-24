create or replace package ocd_admin as
  function create_organization(p_code varchar2, p_name varchar2) return number;                    -- platform admin
  function create_project(p_org_id number, p_code varchar2, p_name varchar2,
                          p_oic_project_code varchar2 default null, p_name_filter varchar2 default null,
                          p_require_review varchar2 default 'Y') return number;                    -- platform admin
  -- Turning require_review off takes a platform administrator and a justification (kept in the audit log).
  procedure update_project(p_project_id number, p_name varchar2, p_oic_project_code varchar2,
                           p_name_filter varchar2, p_require_review varchar2,
                           p_justification varchar2 default null);                                 -- PROJECT_ADMIN
  -- p_env_id null creates. p_client_secret null keeps the stored one. can_manage_org_envs.
  function save_environment(p_env_id number, p_org_id number, p_code varchar2, p_name varchar2, p_stage varchar2,
                            p_base_url varchar2, p_service_instance varchar2, p_idcs_url varchar2,
                            p_client_id varchar2, p_client_secret varchar2, p_scope varchar2) return number;
  procedure link_environment(p_project_id number, p_env_id number);                                -- PROJECT_ADMIN
  procedure unlink_environment(p_project_id number, p_env_id number);                              -- PROJECT_ADMIN
  -- Creates the user with a temporary password when the username does not exist. PROJECT_ADMIN.
  -- p_roles colon separated. Never changes an existing user's password or data.
  function add_member(p_project_id number, p_username varchar2, p_email varchar2, p_full_name varchar2,
                      p_temp_password varchar2, p_roles varchar2) return number;
  procedure set_member_roles(p_project_id number, p_user_id number, p_roles varchar2);             -- PROJECT_ADMIN
  procedure remove_member(p_project_id number, p_user_id number);                                  -- PROJECT_ADMIN
  procedure set_user_active(p_user_id number, p_active varchar2);                                  -- platform admin
  procedure reset_password(p_user_id number, p_temp_password varchar2);                            -- platform admin
end ocd_admin;
/
