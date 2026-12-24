-- OIC CD Tool - database objects used only by the APEX application: views and the ocd_ui helper package.
-- Run as the application schema after install.sql (tables, seed and packages).
set define off

-- Projects visible to the signed-in user (platform administrators see all of them).
create or replace view ocd_v_user_projects as
select p.project_id, p.org_id, o.code as org_code, o.name as org_name, p.code, p.name,
       p.oic_project_code, p.name_filter, p.require_review, p.created_at,
       case when u.is_platform_admin = 'Y' then 'PLATFORM_ADMIN'
            else (select listagg(m.role_code, ':') within group (order by m.role_code)
                    from ocd_project_members m
                   where m.project_id = p.project_id and m.user_id = u.user_id) end as my_roles
  from ocd_users u
  join ocd_projects p
    on u.is_platform_admin = 'Y'
    or exists (select 1 from ocd_project_members m where m.project_id = p.project_id and m.user_id = u.user_id)
  join ocd_organizations o on o.org_id = p.org_id
 where u.is_active = 'Y'
   and u.username = lower(coalesce(sys_context('APEX$SESSION', 'APP_USER'), sys_context('USERENV', 'CLIENT_IDENTIFIER')));

-- Artifacts of each linked environment that fall inside the project scope (same rule as ocd_sync).
create or replace view ocd_v_project_artifacts as
select p.project_id, a.artifact_id, a.env_id, a.oic_project_code, a.artifact_type, a.identifier, a.oic_version,
       a.name, a.status, a.description, a.oic_updated_at, a.oic_updated_by, a.refreshed_at, a.is_removed
  from ocd_projects p
  join ocd_project_environments pe on pe.project_id = p.project_id
  join ocd_artifacts a on a.env_id = pe.env_id
 where (p.oic_project_code is not null and a.oic_project_code = p.oic_project_code)
    or (p.oic_project_code is null and a.oic_project_code is null
        and (a.artifact_type <> 'INTEGRATION' or p.name_filter is null
             or instr(upper(a.identifier), upper(p.name_filter)) = 1));

-- Versions without the file content.
create or replace view ocd_v_snapshots as
select s.snapshot_id, s.project_id, s.artifact_type, s.identifier, s.oic_version, s.revision_no,
       s.source_env_id, e.code as env_code, e.stage as env_stage, s.file_name,
       dbms_lob.getlength(s.content) as size_bytes, s.content_sha256, s.message,
       s.created_at, s.created_by, u.full_name as author_name
  from ocd_snapshots s
  join ocd_users u on u.user_id = s.created_by
  left join ocd_environments e on e.env_id = s.source_env_id;

create or replace view ocd_v_reviews as
select r.review_id, r.project_id, r.base_snapshot_id, r.head_snapshot_id, r.title, r.description, r.status,
       r.author_id, a.full_name as author_name, r.reviewer_id, v.full_name as reviewer_name,
       r.decision_note, r.created_at, r.decided_at,
       h.artifact_type, h.identifier, h.oic_version, h.revision_no as head_revision,
       b.revision_no as base_revision,
       (select count(*) from ocd_review_comments c where c.review_id = r.review_id) as comment_count
  from ocd_reviews r
  join ocd_users a on a.user_id = r.author_id
  left join ocd_users v on v.user_id = r.reviewer_id
  join ocd_snapshots h on h.snapshot_id = r.head_snapshot_id
  left join ocd_snapshots b on b.snapshot_id = r.base_snapshot_id;

create or replace view ocd_v_deployments as
select d.deployment_id, d.project_id, d.snapshot_id, d.artifact_type, d.identifier, d.oic_version,
       d.target_env_id, e.code as env_code, e.name as env_name, e.stage, d.action, d.status,
       d.backup_snapshot_id, d.http_status, dbms_lob.substr(d.response, 1000, 1) as response_excerpt,
       d.requested_by, u.full_name as requested_by_name, d.started_at, d.finished_at,
       s.revision_no
  from ocd_deployments d
  join ocd_environments e on e.env_id = d.target_env_id
  join ocd_users u on u.user_id = d.requested_by
  left join ocd_snapshots s on s.snapshot_id = d.snapshot_id;

-- Every movement of an artifact: deployments, activations and lookup promotions, with where it came from.
create or replace view ocd_v_artifact_history as
select d.deployment_id, d.project_id, d.artifact_type, d.identifier, d.oic_version, d.action, d.status,
       coalesce(m.source_env_id, s.source_env_id) as source_env_id, se.code as source_code, se.stage as source_stage,
       d.target_env_id, te.code as target_code, te.stage as target_stage, s.revision_no,
       d.requested_by, u.full_name as requested_by_name, d.started_at, d.finished_at,
       case when d.status = 'FAILED' then dbms_lob.substr(d.response, 1000, 1) end as error_message
  from ocd_deployments d
  join ocd_environments te on te.env_id = d.target_env_id
  join ocd_users u on u.user_id = d.requested_by
  left join ocd_snapshots s on s.snapshot_id = d.snapshot_id
  left join ocd_lookup_migrations m on m.deployment_id = d.deployment_id
  left join ocd_environments se on se.env_id = coalesce(m.source_env_id, s.source_env_id);

-- When each environment was last read (refresh) and last written (deployment or promotion).
create or replace view ocd_v_env_activity as
select e.env_id, e.org_id, r.at_time as last_refresh_at, r.username as last_refresh_by,
       d.started_at as last_deploy_at, u.full_name as last_deploy_by, d.status as last_deploy_status
  from ocd_environments e
  left join lateral (select a.at_time, a.username from ocd_audit_log a
                      where a.env_id = e.env_id and a.action = 'REFRESH'
                      order by a.audit_id desc fetch first 1 row only) r on 1 = 1
  left join lateral (select x.started_at, x.requested_by, x.status from ocd_deployments x
                      where x.target_env_id = e.env_id
                      order by x.deployment_id desc fetch first 1 row only) d on 1 = 1
  left join ocd_users u on u.user_id = d.requested_by;

-- Where to send the browser back to after the identity domain redirects to the ORDS callback (db/04_ords.sql).
declare
  e_exists exception;
  pragma exception_init(e_exists, -955);
begin
  execute immediate 'create table ocd_oauth_returns (
    state      varchar2(64 char) primary key,
    return_url varchar2(2000 char) not null,
    created_at timestamp with time zone default systimestamp not null)';
exception
  when e_exists then null;
end;
/

create or replace package ocd_ui as
  -- Server-side helpers of the APEX application: authorization, working context (project and environment),
  -- object ownership checks (no direct object references) and a few HTML fragments.
  c_members constant varchar2(100) := 'PROJECT_ADMIN:DEVELOPER:REVIEWER:RELEASE_MANAGER:VIEWER';

  function is_active_user return boolean;
  function must_change_password return boolean;
  -- Runs after authentication on every request: a pending password change blocks everything but page 3,
  -- then the working context is validated.
  procedure before_page(p_page_id number);
  procedure post_authentication;

  -- Keeps application items OCD_PROJECT_ID / OCD_ENV_ID pointing to something the user may see.
  procedure init_context;
  procedure set_context(p_project_id number, p_env_id number default null);
  function ctx_project return number;
  function ctx_env return number;
  function ctx_org return number;
  function has_ctx_role(p_roles varchar2) return boolean;
  function can_manage_envs return boolean;

  -- Each guard raises unless the object belongs to a project of the user, then makes that project current.
  procedure guard_snapshot(p_snapshot_id number);
  procedure guard_review(p_review_id number);
  -- What a failed deployment or promotion left on the target, in the user's words.
  function failure_message(p_deployment_id number) return varchar2;
  procedure guard_migration(p_migration_id number);
  -- These check the object against the current project and do not change the context.
  procedure assert_artifact(p_artifact_id number);
  procedure assert_env(p_env_id number);
  procedure assert_in_project(p_snapshot_id number);

  -- Starts the OIC authorization of the current user and remembers the APEX session to come back to.
  function connect_url(p_env_id number) return varchar2;
  -- Redirect URI of this installation (the ORDS handler), to register in the identity domain.
  function default_redirect_uri return varchar2;

  function badge(p_label varchar2, p_kind varchar2) return varchar2;
  function status_badge(p_status varchar2) return varchar2;
  function stage_badge(p_stage varchar2, p_text varchar2) return varchar2;
  function role_labels(p_roles varchar2) return varchar2;
  function env_stage(p_env_id number) return varchar2;

  procedure render_context_banner;
  procedure render_lookup_grid(p_migration_id number);
  procedure save_lookup_selection(p_migration_id number, p_json clob);

  function translate_error(p_message varchar2) return varchar2;
  function handle_error(p_error in apex_error.t_error) return apex_error.t_error_result;
end ocd_ui;
/

create or replace package body ocd_ui as

  function me return ocd_users%rowtype is
    l_u ocd_users%rowtype;
  begin
    select * into l_u from ocd_users where username = ocd_sec.current_username;
    return l_u;
  exception
    when no_data_found then return l_u;
  end;

  function is_active_user return boolean is
  begin
    return nvl(me().is_active, 'N') = 'Y';
  end;

  function must_change_password return boolean is
  begin
    return nvl(me().must_change_password, 'N') = 'Y';
  end;

  procedure post_authentication is
  begin
    ocd_sec.audit('LOGIN');
  end;

  -- Initializes on first use: authorization schemes are evaluated before any page process.
  function ctx_project return number is
  begin
    if v('OCD_PROJECT_ID') is null then
      init_context;
    end if;
    return to_number(v('OCD_PROJECT_ID'));
  end;

  function ctx_env return number is
  begin
    return to_number(v('OCD_ENV_ID'));
  end;

  function ctx_org return number is
    l_org number;
  begin
    select org_id into l_org from ocd_projects where project_id = ctx_project;
    return l_org;
  exception
    when no_data_found then return null;
  end;

  function is_member(p_project_id number) return boolean is
  begin
    return p_project_id is not null and ocd_sec.has_role(p_project_id, c_members);
  end;

  procedure init_context is
    l_project number := to_number(v('OCD_PROJECT_ID'));
    l_env     number := ctx_env;
    l_n       number := 0;
  begin
    if not is_active_user then return; end if;
    select count(*) into l_n from ocd_v_user_projects where project_id = l_project;
    if l_n = 0 then
      select min(project_id) keep (dense_rank first order by org_name, name) into l_project from ocd_v_user_projects;
      l_env := null;
    end if;
    select count(*) into l_n
      from ocd_project_environments pe join ocd_environments e on e.env_id = pe.env_id
     where pe.project_id = l_project and pe.env_id = l_env and e.is_active = 'Y';
    if l_n = 0 then
      select min(e.env_id) keep (dense_rank first
               order by decode(e.stage, 'DEV', 1, 'TEST', 2, 3), e.code)
        into l_env
        from ocd_project_environments pe join ocd_environments e on e.env_id = pe.env_id
       where pe.project_id = l_project and e.is_active = 'Y';
    end if;
    apex_util.set_session_state('OCD_PROJECT_ID', l_project);
    apex_util.set_session_state('OCD_ENV_ID', l_env);
  end;

  procedure before_page(p_page_id number) is
  begin
    if not is_active_user then return; end if;
    if must_change_password and p_page_id not in (3, 9999) then
      if owa_util.get_cgi_env('REQUEST_METHOD') = 'GET' then
        apex_util.redirect_url(apex_page.get_url(p_page => 3));
      else
        raise_application_error(ocd_sec.e_not_authorized, 'Change your temporary password first.');
      end if;
    end if;
    init_context;
  end;

  procedure set_context(p_project_id number, p_env_id number default null) is
  begin
    if not is_member(p_project_id) then
      raise_application_error(ocd_sec.e_not_authorized, 'You do not have access to this project.');
    end if;
    apex_util.set_session_state('OCD_PROJECT_ID', p_project_id);
    apex_util.set_session_state('OCD_ENV_ID', p_env_id);
    init_context;
  end;

  function has_ctx_role(p_roles varchar2) return boolean is
  begin
    return ctx_project is not null and ocd_sec.has_role(ctx_project, p_roles);
  end;

  function can_manage_envs return boolean is
  begin
    return ctx_org is not null and ocd_sec.can_manage_org_envs(ctx_org);
  end;

  procedure deny is
  begin
    raise_application_error(ocd_sec.e_not_authorized, 'Item not found or access denied.');
  end;

  procedure guard(p_project_id number) is
  begin
    if not is_member(p_project_id) then deny; end if;
    if nvl(ctx_project, -1) <> p_project_id then
      set_context(p_project_id);
    end if;
  end;

  procedure guard_snapshot(p_snapshot_id number) is
    l_project number;
  begin
    select project_id into l_project from ocd_snapshots where snapshot_id = p_snapshot_id;
    guard(l_project);
  exception
    when no_data_found then deny;
  end;

  procedure guard_review(p_review_id number) is
    l_project number;
  begin
    select project_id into l_project from ocd_reviews where review_id = p_review_id;
    guard(l_project);
  exception
    when no_data_found then deny;
  end;

  function failure_message(p_deployment_id number) return varchar2 is
    l_d ocd_deployments%rowtype;
    l_r varchar2(4000);
  begin
    select * into l_d from ocd_deployments where deployment_id = p_deployment_id;
    guard(l_d.project_id);
    if l_d.status != 'FAILED' then return null; end if;
    l_r := dbms_lob.substr(l_d.response, 4000, 1);
    return 'A publicação FALHOU. ' || case
             when instr(l_r, 'WARNING:') > 0 then 'ATENÇÃO: não foi possível confirmar o estado do destino. Confira no OIC.'
             when instr(l_r, 'The target was kept as it was.') > 0 then 'O destino continua como estava.'
             when instr(l_r, 'remains on the target') > 0 then 'O artefato foi importado, mas não ativado; ficou inativo no destino.'
             else 'Veja o detalhe em Publicações.'
           end;
  end;

  procedure guard_migration(p_migration_id number) is
    l_project number;
  begin
    select project_id into l_project from ocd_lookup_migrations where migration_id = p_migration_id;
    guard(l_project);
  exception
    when no_data_found then deny;
  end;

  procedure assert_artifact(p_artifact_id number) is
    l_n number;
  begin
    if not is_member(ctx_project) then deny; end if;
    select count(*) into l_n from ocd_v_project_artifacts
     where project_id = ctx_project and artifact_id = p_artifact_id;
    if l_n = 0 then deny; end if;
  end;

  procedure assert_env(p_env_id number) is
    l_n number;
  begin
    if not is_member(ctx_project) then deny; end if;
    select count(*) into l_n from ocd_project_environments
     where project_id = ctx_project and env_id = p_env_id;
    if l_n = 0 then deny; end if;
  end;

  procedure assert_in_project(p_snapshot_id number) is
    l_n number;
  begin
    if p_snapshot_id is null then return; end if;
    if not is_member(ctx_project) then deny; end if;
    select count(*) into l_n from ocd_snapshots
     where project_id = ctx_project and snapshot_id = p_snapshot_id;
    if l_n = 0 then deny; end if;
  end;

  function host_url return varchar2 is
  begin
    return rtrim(regexp_substr(apex_util.host_url(), '^https?://[^/]+'), '/');
  end;

  function default_redirect_uri return varchar2 is
    l_alias varchar2(200);
    l_root  varchar2(200);
  begin
    begin
      execute immediate 'select pattern from user_ords_schemas' into l_alias;
    exception
      when others then l_alias := lower(sys_context('USERENV', 'CURRENT_SCHEMA'));
    end;
    l_root := nvl(regexp_substr(apex_page.get_url(p_page => 1, p_plain_url => true), '^(.*?)/(r/|f\?)', 1, 1, null, 1), '/ords');
    return host_url || l_root || '/' || l_alias || '/ocd/oauth/callback';
  end;

  function connect_url(p_env_id number) return varchar2 is
    l_url    varchar2(32767);
    l_return varchar2(4000);
  begin
    assert_env(p_env_id);
    l_url := ocd_oauth.start_authorization(p_env_id);
    l_return := apex_page.get_url(p_page => 30, p_plain_url => true);
    if l_return not like 'http%' then
      l_return := host_url || l_return;
    end if;
    delete from ocd_oauth_returns where created_at < systimestamp - interval '15' minute;
    insert into ocd_oauth_returns (state, return_url)
    values (regexp_substr(l_url, '[?&]state=([^&]+)', 1, 1, null, 1), l_return);
    commit;
    return l_url;
  end;

  function badge(p_label varchar2, p_kind varchar2) return varchar2 is
  begin
    return '<span class="ocd-badge ocd-badge--' || apex_escape.html_attribute(p_kind) || '">'
           || apex_escape.html(p_label) || '</span>';
  end;

  function status_badge(p_status varchar2) return varchar2 is
  begin
    return case p_status
      when 'OPEN' then badge('Aberta', 'info')
      when 'APPROVED' then badge('Aprovada', 'ok')
      when 'CHANGES_REQUESTED' then badge('Ajustes solicitados', 'warn')
      when 'CLOSED' then badge('Encerrada', 'muted')
      when 'SUCCESS' then badge('Sucesso', 'ok')
      when 'FAILED' then badge('Falhou', 'danger')
      when 'RUNNING' then badge('Em andamento', 'info')
      when 'ADDED' then badge('Adicionado', 'ok')
      when 'REMOVED' then badge('Removido', 'danger')
      when 'MODIFIED' then badge('Alterado', 'warn')
      when 'NOISE_ONLY' then badge('Só ruído de exportação', 'muted')
      when 'UNCHANGED' then badge('Sem mudança', 'muted')
      when 'ACTIVATED' then badge('Ativada', 'ok')
      when 'CONFIGURED' then badge('Configurada', 'info')
      when 'ONLY_SOURCE' then badge('Novo na origem', 'ok')
      when 'ONLY_TARGET' then badge('Só no destino', 'muted')
      when 'DIFFERENT' then badge('Valor diferente', 'warn')
      when 'SAME' then badge('Igual', 'muted')
      else case when p_status is not null then badge(p_status, 'muted') end
    end;
  end;

  function stage_badge(p_stage varchar2, p_text varchar2) return varchar2 is
  begin
    return badge(p_text, case p_stage when 'PROD' then 'danger' when 'TEST' then 'warn' else 'info' end);
  end;

  function role_labels(p_roles varchar2) return varchar2 is
    l_out varchar2(1000);
  begin
    for r in (select column_value as code from table(apex_string.split(p_roles, ':'))) loop
      l_out := l_out || case when l_out is not null then ', ' end ||
        case r.code
          when 'PLATFORM_ADMIN' then 'Administrador da plataforma'
          when 'PROJECT_ADMIN' then 'Administrador do projeto'
          when 'DEVELOPER' then 'Desenvolvedor'
          when 'REVIEWER' then 'Revisor'
          when 'RELEASE_MANAGER' then 'Gestor de release'
          when 'VIEWER' then 'Leitor'
          else r.code
        end;
    end loop;
    return l_out;
  end;

  function env_stage(p_env_id number) return varchar2 is
    l_stage varchar2(4);
  begin
    select stage into l_stage from ocd_environments where env_id = p_env_id;
    return l_stage;
  exception
    when no_data_found then return null;
  end;

  -- Warns when the current environment still needs the user's own OIC authorization.
  procedure render_context_banner is
    l_name  ocd_environments.name%type;
    l_code  ocd_environments.code%type;
    l_stage ocd_environments.stage%type;
    function activity return varchar2 is
      l_text varchar2(1000);
    begin
      for a in (select * from ocd_v_env_activity where env_id = ctx_env) loop
        l_text := '<br>Última atualização dos artefatos: '
               || nvl(to_char(a.last_refresh_at, 'DD/MM/YYYY HH24:MI') || ' por ' || apex_escape.html(a.last_refresh_by), 'nunca')
               || ' · Última publicação: '
               || nvl(to_char(a.last_deploy_at, 'DD/MM/YYYY HH24:MI')
                      || case a.last_deploy_status when 'FAILED' then ' (<strong>falhou</strong>)' end, 'nenhuma');
      end loop;
      return l_text;
    end;
  begin
    if ctx_project is null then
      htp.p('<div class="ocd-note ocd-note--warn">Você ainda não participa de nenhum projeto. '
            || 'Peça a um administrador para incluir você.</div>');
      return;
    end if;
    if ctx_env is null then
      htp.p('<div class="ocd-note ocd-note--warn">Este projeto ainda não tem ambiente vinculado. '
            || 'Um administrador do projeto pode vincular em <strong>Ambientes</strong>.</div>');
      return;
    end if;
    select name, code, stage into l_name, l_code, l_stage from ocd_environments where env_id = ctx_env;
    if ocd_oauth.has_token(ctx_env) then
      htp.p('<div class="ocd-note ocd-note--ok">' || stage_badge(l_stage, l_code) || ' '
            || apex_escape.html(l_name) || ' · conectado com o seu usuário do OIC.' || activity || '</div>');
    else
      htp.p('<div class="ocd-note ocd-note--warn">' || stage_badge(l_stage, l_code) || ' '
            || apex_escape.html(l_name) || ' · <strong>você ainda não autorizou este ambiente.</strong> '
            || 'Use o botão <strong>Conectar ao OIC</strong> na página Visão geral para baixar, versionar ou publicar.'
            || activity || '</div>');
    end if;
  end;

  procedure render_lookup_grid(p_migration_id number) is
    l_m      ocd_lookup_migrations%rowtype;
    l_cols   json_array_t;
    l_source json_array_t;
    l_target json_array_t;
    l_over   json_array_t;
    l_edit   boolean;

    function val(p_array json_array_t, p_i pls_integer) return varchar2 is
    begin
      if p_array is null or p_i >= p_array.get_size then return null; end if;
      return p_array.get_string(p_i);
    end;
  begin
    guard_migration(p_migration_id);
    select * into l_m from ocd_lookup_migrations where migration_id = p_migration_id;
    l_cols := json_array_t.parse(l_m.columns_json);
    l_edit := l_m.status = 'DRAFT' and ocd_sec.has_role(l_m.project_id,
                case when env_stage(l_m.target_env_id) = 'DEV' then 'DEVELOPER:RELEASE_MANAGER'
                     else 'RELEASE_MANAGER' end);

    htp.p('<div class="ocd-scroll"><table class="ocd-grid" id="ocdLookupGrid"><thead><tr><th>Levar</th><th>Situação</th>');
    for i in 0 .. l_cols.get_size - 1 loop
      htp.p('<th>' || apex_escape.html(l_cols.get_string(i)) || '<span class="ocd-sub">valor a gravar</span></th>');
      htp.p('<th class="ocd-target">' || apex_escape.html(l_cols.get_string(i))
            || '<span class="ocd-sub">destino hoje</span></th>');
    end loop;
    htp.p('</tr></thead><tbody>');

    for r in (select * from ocd_lookup_migration_rows where migration_id = p_migration_id
               order by decode(diff_status, 'ONLY_SOURCE', 1, 'DIFFERENT', 2, 'ONLY_TARGET', 3, 4), row_no) loop
      l_source := case when r.source_json is not null then json_array_t.parse(r.source_json) end;
      l_target := case when r.target_json is not null then json_array_t.parse(r.target_json) end;
      l_over := case when r.override_json is not null then json_array_t.parse(r.override_json) end;
      htp.p('<tr class="ocd-row ocd-row--' || lower(r.diff_status) || '" data-row="' || r.row_no
            || '" data-status="' || r.diff_status || '" data-action="' || r.action || '">');
      if r.diff_status in ('ONLY_SOURCE', 'DIFFERENT') then
        htp.p('<td><input type="checkbox" class="ocd-pick" aria-label="Levar a linha '
              || apex_escape.html_attribute(r.key_value) || '"'
              || case when r.action <> 'KEEP' then ' checked' end
              || case when not l_edit then ' disabled' end || '></td>');
      else
        htp.p('<td></td>');
      end if;
      htp.p('<td>' || status_badge(r.diff_status) || '</td>');
      for i in 0 .. l_cols.get_size - 1 loop
        if r.diff_status in ('ONLY_SOURCE', 'DIFFERENT') and l_edit then
          htp.p('<td><input type="text" class="ocd-val" data-col="' || i || '" data-orig="'
                || apex_escape.html_attribute(val(l_source, i)) || '" value="'
                || apex_escape.html_attribute(case when l_over is not null then val(l_over, i) else val(l_source, i) end)
                || '" aria-label="' || apex_escape.html_attribute(l_cols.get_string(i)) || '"></td>');
        else
          htp.p('<td>' || apex_escape.html(case when l_over is not null then val(l_over, i) else val(l_source, i) end)
                || '</td>');
        end if;
        htp.p('<td class="ocd-target">' || apex_escape.html(val(l_target, i)) || '</td>');
      end loop;
      htp.p('</tr>');
    end loop;
    htp.p('</tbody></table></div>');
  end;

  -- p_json: [{"row":1,"pick":true,"values":["a","b"]}] ("values" only when edited).
  procedure save_lookup_selection(p_migration_id number, p_json clob) is
    l_rows   json_array_t;
    l_item   json_object_t;
    l_status ocd_lookup_migration_rows.diff_status%type;
    l_over   clob;
    l_row    number;
  begin
    guard_migration(p_migration_id);
    l_rows := json_array_t.parse(p_json);
    for i in 0 .. l_rows.get_size - 1 loop
      l_item := treat(l_rows.get(i) as json_object_t);
      l_row := l_item.get_number('row');  -- JSON object methods are not allowed inside SQL
      select diff_status into l_status from ocd_lookup_migration_rows
       where migration_id = p_migration_id and row_no = l_row;
      l_over := null;
      if l_item.get_boolean('pick') and l_item.has('values') then
        l_over := l_item.get_array('values').to_clob;
      end if;
      ocd_lookup.set_action(p_migration_id, l_row,
        case when not l_item.get_boolean('pick') then 'KEEP'
             when l_status = 'ONLY_SOURCE' then 'ADD' else 'UPDATE' end, l_over);
    end loop;
  end;

  function translate_error(p_message varchar2) return varchar2 is
    l_msg varchar2(4000) := p_message;
    procedure tr(p_en varchar2, p_pt varchar2) is
    begin
      l_msg := replace(l_msg, p_en, p_pt);
    end;
  begin
    tr('Both versions must belong to the same project.', 'As duas versões precisam ser do mesmo projeto.');
    tr('This artifact does not belong to the project.', 'Este artefato não pertence ao projeto.');
    tr('Version not found.', 'Versão não encontrada.');
    tr('Change your temporary password first.', 'Troque a senha temporária antes de continuar.');
    tr('Sign in required.', 'Entre novamente para continuar.');
    tr('Password needs at least 10 characters, with letters and numbers.', 'A senha precisa de pelo menos 10 caracteres, com letras e números.');
    tr('Current password is wrong.', 'A senha atual está incorreta.');
    tr('Choose a different password.', 'Escolha uma senha diferente da atual.');
    tr('Username, email and name are required.', 'Usuário, e-mail e nome são obrigatórios.');
    tr('Setup was already done.', 'A configuração inicial já foi feita.');
    tr('Organization code and name are required.', 'Informe o código e o nome da organização.');
    tr('Platform administrator required.', 'Somente o administrador da plataforma pode fazer isso.');
    tr('Your role does not allow this action', 'Seu papel no projeto não permite esta ação');
    tr('Authorize this environment with your OIC account before continuing.', 'Conecte-se ao OIC (autorize este ambiente com o seu usuário) antes de continuar.');
    tr('This authorization request is invalid or expired. Start again.', 'Esta autorização é inválida ou expirou. Comece novamente.');
    tr('The setting OAUTH_REDIRECT_URI is not configured.', 'A URL de redirecionamento OAuth ainda não foi configurada (Administração > Configurações).');
    tr('The environment has no client secret configured.', 'O ambiente não tem client secret configurado.');
    tr('Could not reach the identity domain', 'Não foi possível acessar o identity domain');
    tr('The identity domain returned', 'O identity domain respondeu');
    tr('Item not found or access denied.', 'Item não encontrado ou acesso negado.');
    tr('You do not have access to this project.', 'Você não tem acesso a este projeto.');
    tr('An organization with this code already exists.', 'Já existe uma organização com este código.');
    tr('A project with this code already exists.', 'Já existe um projeto com este código.');
    tr('An environment with this code already exists.', 'Já existe um ambiente com este código.');
    tr('Code must have 1 to 30 letters, digits, "_" or "-".', 'O código deve ter de 1 a 30 letras, números, "_" ou "-".');
    tr('must be an http(s) URL without query string or credentials.', 'deve ser uma URL http(s), sem parâmetros nem credenciais.');
    tr('Enter the client secret again when the identity domain URL changes.', 'Informe o client secret novamente ao mudar a URL do identity domain.');
    tr('Choose at least one role.', 'Escolha pelo menos um papel.');
    tr('You cannot deactivate your own account.', 'Você não pode desativar a própria conta.');
    tr('The name filter applies only to loose integrations (no OIC project).', 'O filtro de nome só vale para integrações soltas (sem projeto OIC).');
    tr('You cannot manage environments of this organization.', 'Você não pode gerenciar ambientes desta organização.');
    tr('Promoting to production needs approval of this selection.', 'Gravar em produção exige a aprovação desta seleção.');
    tr('This selection is not waiting for approval.', 'Esta seleção não está aguardando aprovação.');
    tr('You cannot approve a change you prepared.', 'Você não pode aprovar uma mudança que você preparou.');
    tr('Say what needs to change.', 'Explique o que precisa ser ajustado.');
    tr('Only a platform administrator can turn the production approval off.', 'Somente o administrador da plataforma pode desligar a aprovação para produção.');
    tr('Write a justification (10 characters or more) to turn the approval off.', 'Escreva uma justificativa (10 caracteres ou mais) para desligar a aprovação.');
    tr('Only a platform administrator can change where PROD points or its stage.', 'Somente o administrador da plataforma pode mudar o destino ou o estágio do ambiente de produção.');
    tr('This service instance is registered as PROD.', 'Esta service instance já está cadastrada como produção.');
    tr('Production deployment needs an approved review for this version.', 'Publicar em produção exige uma revisão aprovada desta versão.');
    tr('The lookup already exists in the target. Use lookup promotion to move values.', 'A lookup já existe no destino. Use a Promoção de lookups para levar valores.');
    tr('The target integration is active. Deactivate it first or deploy with activation.', 'A integração de destino está ativa. Desative antes ou publique com ativação.');
    tr('Connections cannot be deployed.', 'Conexões não podem ser publicadas.');
    tr('Source and target environments must be different.', 'Origem e destino precisam ser ambientes diferentes.');
    tr('The lookup does not exist in the source environment.', 'A lookup não existe no ambiente de origem.');
    tr('Source and target lookups have different columns.', 'As lookups de origem e destino têm colunas diferentes.');
    tr('This environment is not available to the project.', 'Este ambiente não está disponível para o projeto.');
    tr('Give the review a title.', 'Dê um título para a revisão.');
    tr('The base must be another version of the same artifact.', 'A base precisa ser outra versão do mesmo artefato.');
    tr('is required.', 'é obrigatório.');
    return l_msg;
  end;

  function handle_error(p_error in apex_error.t_error) return apex_error.t_error_result is
    l_result apex_error.t_error_result := apex_error.init_error_result(p_error);
    l_msg    varchar2(32767);
  begin
    if p_error.ora_sqlcode between -20999 and -20000 then
      -- Application errors: show the message only, without ORA prefix or call stack.
      l_msg := apex_error.get_first_ora_error_text(p_error => p_error);
      l_result.message := apex_escape.html(translate_error(l_msg));
      l_result.additional_info := null;
      if p_error.ora_sqlcode = ocd_sec.e_oauth_required then
        l_result.message := l_result.message || ' Abra a Visão geral do projeto e use "Conectar ao OIC".';
      end if;
    elsif p_error.is_internal_error and nvl(p_error.apex_error_code, 'x') not like 'APEX.SESSION%'
          and nvl(p_error.apex_error_code, 'x') not like 'APEX.AUTHORIZATION%'
          and nvl(p_error.apex_error_code, 'x') not like 'APEX.PAGE%'
          and p_error.ora_sqlcode is not null then
      apex_debug.error('OCD internal error %s: %s', p_error.ora_sqlcode, p_error.ora_sqlerrm);
      l_result.message := 'Ocorreu um erro inesperado. Informe o administrador (ID '
                          || apex_application.g_instance || ').';
      l_result.additional_info := null;
    end if;
    return l_result;
  end;
end ocd_ui;
/
