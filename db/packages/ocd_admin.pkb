create or replace package body ocd_admin as

  procedure fail(p_code pls_integer, p_msg varchar2) is
  begin
    raise_application_error(p_code, p_msg);
  end;

  function checked_code(p_code varchar2) return varchar2 is
    l_code varchar2(32767) := upper(trim(p_code));
  begin
    if l_code is null or not regexp_like(l_code, '^[A-Z0-9][A-Z0-9_-]{0,29}$') then
      fail(ocd_sec.e_invalid, 'Code must have 1 to 30 letters, digits, "_" or "-".');
    end if;
    return l_code;
  end;

  function required(p_value varchar2, p_label varchar2) return varchar2 is
  begin
    if trim(p_value) is null then fail(ocd_sec.e_invalid, p_label || ' is required.'); end if;
    return trim(p_value);
  end;

  function checked_flag(p_value varchar2) return varchar2 is
  begin
    if p_value is null or p_value not in ('Y','N') then fail(ocd_sec.e_invalid, 'Flag must be Y or N.'); end if;
    return p_value;
  end;

  function checked_url(p_url varchar2, p_label varchar2) return varchar2 is
    l_url varchar2(32767) := rtrim(required(p_url, p_label), '/');
  begin
    if not regexp_like(l_url, '^https?://[^[:space:]/?#@]+(/[^[:space:]?#]*)?$', 'i') then
      fail(ocd_sec.e_invalid, p_label || ' must be an http(s) URL without query string or credentials.');
    end if;
    return l_url;
  end;

  function project_org(p_project_id number) return number is
    l_org number;
  begin
    select org_id into l_org from ocd_projects where project_id = p_project_id;
    return l_org;
  exception
    when no_data_found then fail(ocd_sec.e_invalid, 'Project not found.');
  end;

  procedure assert_project_admin(p_project_id number) is
    l_org number;
  begin
    ocd_sec.assert_role(p_project_id, 'PROJECT_ADMIN');
    l_org := project_org(p_project_id);  -- platform admins pass any id, so reject unknown projects
  end;

  function create_organization(p_code varchar2, p_name varchar2) return number is
    l_id   number;
    l_code varchar2(30 char);
    l_name ocd_organizations.name%type;
    l_user number;
  begin
    ocd_sec.assert_platform_admin;
    l_code := checked_code(p_code);
    l_name := required(p_name, 'Name');
    l_user := ocd_sec.current_user_id;
    insert into ocd_organizations (code, name, created_by) values (l_code, l_name, l_user)
    returning org_id into l_id;
    ocd_sec.audit('ORG_CREATE', p_detail => 'org_id=' || l_id);
    return l_id;
  exception
    when dup_val_on_index then fail(ocd_sec.e_invalid, 'An organization with this code already exists.');
  end;

  function create_project(p_org_id number, p_code varchar2, p_name varchar2,
                          p_oic_project_code varchar2 default null, p_name_filter varchar2 default null,
                          p_require_review varchar2 default 'Y') return number is
    l_id   number;
    l_n    number;
    l_code varchar2(30 char);
    l_name ocd_projects.name%type;
    l_flag varchar2(1);
    l_user number;
  begin
    ocd_sec.assert_platform_admin;
    select count(*) into l_n from ocd_organizations where org_id = p_org_id;
    if l_n = 0 then fail(ocd_sec.e_invalid, 'Organization not found.'); end if;
    if trim(p_oic_project_code) is not null and trim(p_name_filter) is not null then
      fail(ocd_sec.e_invalid, 'The name filter applies only to loose integrations (no OIC project).');
    end if;
    l_code := checked_code(p_code);
    l_name := required(p_name, 'Name');
    l_flag := checked_flag(p_require_review);
    l_user := ocd_sec.current_user_id;
    insert into ocd_projects (org_id, code, name, oic_project_code, name_filter, require_review, created_by)
    values (p_org_id, l_code, l_name, trim(p_oic_project_code), trim(p_name_filter), l_flag, l_user)
    returning project_id into l_id;
    ocd_sec.audit('PROJECT_CREATE', l_id);
    return l_id;
  exception
    when dup_val_on_index then fail(ocd_sec.e_invalid, 'A project with this code already exists.');
  end;

  procedure update_project(p_project_id number, p_name varchar2, p_oic_project_code varchar2,
                           p_name_filter varchar2, p_require_review varchar2,
                           p_justification varchar2 default null) is
    l_name ocd_projects.name%type;
    l_flag varchar2(1);
    l_old  varchar2(1);
  begin
    assert_project_admin(p_project_id);
    if trim(p_oic_project_code) is not null and trim(p_name_filter) is not null then
      fail(ocd_sec.e_invalid, 'The name filter applies only to loose integrations (no OIC project).');
    end if;
    l_name := required(p_name, 'Name');
    l_flag := checked_flag(p_require_review);
    select require_review into l_old from ocd_projects where project_id = p_project_id for update;
    if l_old = 'Y' and l_flag = 'N' then
      if not ocd_sec.is_platform_admin then
        fail(ocd_sec.e_not_authorized, 'Only a platform administrator can turn the production approval off.');
      end if;
      if nvl(length(trim(p_justification)), 0) < 10 then
        fail(ocd_sec.e_invalid, 'Write a justification (10 characters or more) to turn the approval off.');
      end if;
    end if;
    update ocd_projects
       set name = l_name, oic_project_code = trim(p_oic_project_code),
           name_filter = trim(p_name_filter), require_review = l_flag
     where project_id = p_project_id;
    ocd_sec.audit('PROJECT_UPDATE', p_project_id,
                  p_detail => 'oic_project=' || trim(p_oic_project_code) || ' filter=' || trim(p_name_filter)
                              || ' require_review=' || p_require_review);
    if l_old != l_flag then
      ocd_sec.audit(case l_flag when 'Y' then 'APPROVAL_ENABLED' else 'APPROVAL_DISABLED' end, p_project_id,
                    p_detail => case l_flag when 'N' then 'justification: ' || trim(p_justification) end);
    end if;
  end;

  -- An environment is shared by the organization. Changing where it points (or its stage) affects every
  -- project linked to it, so a project administrator may only do it when they administer all of them.
  procedure assert_may_repoint(p_env_id number) is
  begin
    if ocd_sec.is_platform_admin then return; end if;
    for r in (select project_id from ocd_project_environments where env_id = p_env_id) loop
      if not ocd_sec.has_role(r.project_id, 'PROJECT_ADMIN') then
        fail(ocd_sec.e_not_authorized,
             'This environment is used by projects you do not administer. Ask a platform administrator.');
      end if;
    end loop;
  end;

  -- Stops a project administrator from skipping PROD approvals by relabelling or re-registering PROD.
  procedure assert_keeps_prod(p_env_id number, p_org_id number, p_stage varchar2, p_base_url varchar2,
                              p_service_instance varchar2) is
    l_old ocd_environments%rowtype;
    l_n   number;
  begin
    if ocd_sec.is_platform_admin then return; end if;
    select count(*) into l_n from ocd_projects where org_id = p_org_id and require_review = 'Y';
    if l_n = 0 then return; end if;
    if p_env_id is not null then
      begin
        select * into l_old from ocd_environments where env_id = p_env_id and org_id = p_org_id;
      exception
        when no_data_found then return;  -- not this organization's: refused by the caller's own check
      end;
      if l_old.stage = 'PROD'
         and (p_stage != 'PROD' or p_base_url != l_old.base_url
              or lower(p_service_instance) != lower(l_old.service_instance)) then
        fail(ocd_sec.e_not_authorized,
             'Only a platform administrator can change where PROD points or its stage.');
      end if;
    end if;
    if p_stage != 'PROD'
       and (p_env_id is null or lower(p_service_instance) != lower(l_old.service_instance)
            or p_stage != l_old.stage) then
      select count(*) into l_n from ocd_environments
       where org_id = p_org_id and stage = 'PROD' and lower(service_instance) = lower(p_service_instance);
      if l_n > 0 then
        fail(ocd_sec.e_not_authorized, 'This service instance is registered as PROD.');
      end if;
    end if;
  end;

  function save_environment(p_env_id number, p_org_id number, p_code varchar2, p_name varchar2, p_stage varchar2,
                            p_base_url varchar2, p_service_instance varchar2, p_idcs_url varchar2,
                            p_client_id varchar2, p_client_secret varchar2, p_scope varchar2) return number is
    l_old      ocd_environments%rowtype;
    l_code     varchar2(30 char);
    l_name     ocd_environments.name%type;
    l_base     ocd_environments.base_url%type;
    l_instance ocd_environments.service_instance%type;
    l_idcs     ocd_environments.idcs_url%type;
    l_client   ocd_environments.client_id%type;
    l_scope    ocd_environments.scope%type;
    l_secret   raw(2000);
    l_id       number;
    l_n        number;
    l_repoint  boolean;
  begin
    if p_org_id is null or not ocd_sec.can_manage_org_envs(p_org_id) then
      fail(ocd_sec.e_not_authorized, 'You cannot manage environments of this organization.');
    end if;
    select count(*) into l_n from ocd_organizations where org_id = p_org_id;
    if l_n = 0 then fail(ocd_sec.e_invalid, 'Organization not found.'); end if;
    l_code     := checked_code(p_code);
    l_name     := required(p_name, 'Name');
    l_base     := checked_url(p_base_url, 'Base URL');
    l_instance := required(p_service_instance, 'Service instance');
    l_idcs     := checked_url(p_idcs_url, 'Identity domain URL');
    l_client   := required(p_client_id, 'Client ID');
    l_scope    := required(p_scope, 'Scope');
    if p_stage is null or p_stage not in ('DEV','TEST','PROD') then
      fail(ocd_sec.e_invalid, 'Stage must be DEV, TEST or PROD.');
    end if;
    assert_keeps_prod(p_env_id, p_org_id, p_stage, l_base, l_instance);
    l_secret := ocd_sec.encrypt_text(p_client_secret);

    if p_env_id is null then
      insert into ocd_environments (org_id, code, name, stage, base_url, service_instance, idcs_url,
                                    client_id, client_secret_enc, scope, created_by)
      values (p_org_id, l_code, l_name, p_stage, l_base, l_instance, l_idcs, l_client, l_secret, l_scope,
              ocd_sec.current_user_id)
      returning env_id into l_id;
      ocd_sec.audit('ENV_CREATE', p_env_id => l_id, p_detail => l_code || ' ' || p_stage || ' ' || l_base);
      return l_id;
    end if;

    -- The organization filter prevents editing an environment that belongs to someone else.
    begin
      select * into l_old from ocd_environments where env_id = p_env_id and org_id = p_org_id for update;
    exception
      when no_data_found then fail(ocd_sec.e_not_authorized, 'Environment not found in this organization.');
    end;
    l_repoint := l_old.base_url != l_base or l_old.idcs_url != l_idcs or l_old.client_id != l_client
                 or l_old.scope != l_scope or l_old.service_instance != l_instance;
    if l_repoint or l_old.stage != p_stage or p_client_secret is not null then
      assert_may_repoint(p_env_id);
    end if;
    -- Never send a stored secret to a different identity domain.
    if l_old.idcs_url != l_idcs and l_old.client_secret_enc is not null and p_client_secret is null then
      fail(ocd_sec.e_invalid, 'Enter the client secret again when the identity domain URL changes.');
    end if;
    update ocd_environments
       set code = l_code, name = l_name, stage = p_stage, base_url = l_base, service_instance = l_instance,
           idcs_url = l_idcs, client_id = l_client, client_secret_enc = nvl(l_secret, client_secret_enc),
           scope = l_scope
     where env_id = p_env_id;
    -- Grants issued for the old endpoints must not be replayed against the new ones.
    if l_repoint then
      delete from ocd_user_tokens where env_id = p_env_id;
      delete from ocd_oauth_states where env_id = p_env_id;
    end if;
    ocd_sec.audit('ENV_UPDATE', p_env_id => p_env_id, p_detail => l_code || ' ' || p_stage || ' ' || l_base);
    return p_env_id;
  exception
    when dup_val_on_index then fail(ocd_sec.e_invalid, 'An environment with this code already exists.');
  end;

  procedure link_environment(p_project_id number, p_env_id number) is
    l_n   number;
    l_org number;
  begin
    assert_project_admin(p_project_id);
    l_org := project_org(p_project_id);
    select count(*) into l_n from ocd_environments
     where env_id = p_env_id and is_active = 'Y' and org_id = l_org;
    if l_n = 0 then fail(ocd_sec.e_not_authorized, 'Environment not found in the project organization.'); end if;
    insert into ocd_project_environments (project_id, env_id) values (p_project_id, p_env_id);
    ocd_sec.audit('ENV_LINK', p_project_id, p_env_id);
  exception
    when dup_val_on_index then null;  -- already linked
  end;

  procedure unlink_environment(p_project_id number, p_env_id number) is
  begin
    assert_project_admin(p_project_id);
    delete from ocd_project_environments where project_id = p_project_id and env_id = p_env_id;
    if sql%rowcount > 0 then ocd_sec.audit('ENV_UNLINK', p_project_id, p_env_id); end if;
  end;

  -- Validates a colon separated role list and adds the roles to the member.
  procedure grant_roles(p_project_id number, p_user_id number, p_roles varchar2) is
    l_role  varchar2(32767);
    l_n     number;
    l_count pls_integer := 0;
  begin
    for i in 1 .. regexp_count(p_roles, '[^:]+') loop
      l_role := upper(trim(regexp_substr(p_roles, '[^:]+', 1, i)));
      select count(*) into l_n from ocd_roles where role_code = l_role;
      if l_n = 0 then fail(ocd_sec.e_invalid, 'Unknown role: ' || substr(l_role, 1, 100)); end if;
      insert into ocd_project_members (project_id, user_id, role_code)
      select p_project_id, p_user_id, l_role from dual
       where not exists (select 1 from ocd_project_members
                          where project_id = p_project_id and user_id = p_user_id and role_code = l_role);
      l_count := l_count + 1;
    end loop;
    if l_count = 0 then fail(ocd_sec.e_invalid, 'Choose at least one role.'); end if;
  end;

  function add_member(p_project_id number, p_username varchar2, p_email varchar2, p_full_name varchar2,
                      p_temp_password varchar2, p_roles varchar2) return number is
    l_user  number;
    l_name  varchar2(32767) := lower(trim(p_username));
  begin
    assert_project_admin(p_project_id);
    if l_name is null then fail(ocd_sec.e_invalid, 'Username is required.'); end if;
    savepoint add_member;
    begin
      select user_id into l_user from ocd_users where username = l_name;
    exception
      when no_data_found then
        l_user := ocd_sec.create_user(l_name, p_email, p_full_name, p_temp_password, 'N', 'Y');
    end;
    begin
      grant_roles(p_project_id, l_user, p_roles);
    exception
      when others then
        rollback to add_member;  -- do not leave a user behind when the roles are invalid
        raise;
    end;
    ocd_sec.audit('MEMBER_ADD', p_project_id, p_detail => 'user_id=' || l_user || ' roles=' || p_roles);
    return l_user;
  end;

  procedure assert_member(p_project_id number, p_user_id number) is
    l_n number;
  begin
    select count(*) into l_n from ocd_project_members where project_id = p_project_id and user_id = p_user_id;
    if l_n = 0 then fail(ocd_sec.e_invalid, 'This user is not a member of the project.'); end if;
  end;

  procedure set_member_roles(p_project_id number, p_user_id number, p_roles varchar2) is
  begin
    assert_project_admin(p_project_id);
    assert_member(p_project_id, p_user_id);
    savepoint set_member_roles;
    begin
      delete from ocd_project_members where project_id = p_project_id and user_id = p_user_id;
      grant_roles(p_project_id, p_user_id, p_roles);
    exception
      when others then
        rollback to set_member_roles;
        raise;
    end;
    ocd_sec.audit('MEMBER_ROLES', p_project_id, p_detail => 'user_id=' || p_user_id || ' roles=' || p_roles);
  end;

  procedure remove_member(p_project_id number, p_user_id number) is
  begin
    assert_project_admin(p_project_id);
    assert_member(p_project_id, p_user_id);
    delete from ocd_project_members where project_id = p_project_id and user_id = p_user_id;
    ocd_sec.audit('MEMBER_REMOVE', p_project_id, p_detail => 'user_id=' || p_user_id);
  end;

  procedure set_user_active(p_user_id number, p_active varchar2) is
    l_active varchar2(1);
  begin
    ocd_sec.assert_platform_admin;
    l_active := checked_flag(p_active);
    if l_active = 'N' and p_user_id = ocd_sec.current_user_id then
      fail(ocd_sec.e_invalid, 'You cannot deactivate your own account.');
    end if;
    update ocd_users
       set is_active = l_active, failed_logins = 0, locked_until = null
     where user_id = p_user_id;
    if sql%rowcount = 0 then fail(ocd_sec.e_invalid, 'User not found.'); end if;
    if l_active = 'N' then
      delete from ocd_user_tokens where user_id = p_user_id;
      delete from ocd_oauth_states where user_id = p_user_id;
    end if;
    ocd_sec.audit('USER_ACTIVE', p_detail => 'user_id=' || p_user_id || ' active=' || l_active);
  end;

  procedure reset_password(p_user_id number, p_temp_password varchar2) is
    l_n number;
  begin
    ocd_sec.assert_platform_admin;
    select count(*) into l_n from ocd_users where user_id = p_user_id;
    if l_n = 0 then fail(ocd_sec.e_invalid, 'User not found.'); end if;
    ocd_sec.set_password(p_user_id, p_temp_password, 'Y');
  end;
end ocd_admin;
/
