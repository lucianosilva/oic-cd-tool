create or replace package body ocd_deploy as

  procedure fail(p_code pls_integer, p_msg varchar2) is
  begin
    raise_application_error(p_code, p_msg);
  end;

  function get_project(p_project_id number) return ocd_projects%rowtype is
    l_p ocd_projects%rowtype;
  begin
    select * into l_p from ocd_projects where project_id = p_project_id;
    return l_p;
  exception
    when no_data_found then fail(ocd_sec.e_invalid, 'Project not found.');
  end;

  -- Target environment linked to the project, after checking the role its stage requires.
  function authorized_target(p_project_id number, p_env_id number) return ocd_environments%rowtype is
    l_e ocd_environments%rowtype;
  begin
    begin
      select e.* into l_e
        from ocd_environments e
        join ocd_project_environments pe on pe.env_id = e.env_id
        join ocd_projects p on p.project_id = pe.project_id and p.org_id = e.org_id
       where pe.project_id = p_project_id and e.env_id = p_env_id and e.is_active = 'Y';
    exception
      when no_data_found then
        fail(ocd_sec.e_not_authorized, 'This environment is not available to the project.');
    end;
    ocd_sec.assert_role(p_project_id,
                        case l_e.stage when 'DEV' then 'DEVELOPER:RELEASE_MANAGER' else 'RELEASE_MANAGER' end);
    return l_e;
  end;

  -- Loose projects may only touch integrations whose identifier starts with their name filter.
  procedure assert_in_scope(p_project ocd_projects%rowtype, p_artifact_type varchar2, p_identifier varchar2) is
  begin
    if p_artifact_type = 'INTEGRATION' and p_project.oic_project_code is null
       and p_project.name_filter is not null
       and nvl(instr(upper(p_identifier), upper(p_project.name_filter)), 0) != 1 then
      fail(ocd_sec.e_not_authorized, 'This integration is outside the project name filter.');
    end if;
  end;

  -- An uploaded .iar must really contain the integration and version it is registered as, otherwise the
  -- existence check and the backup would look at a different integration than the one being imported.
  procedure assert_content_matches(p_snapshot ocd_snapshots%rowtype) is
    l_all   number;
    l_match number;
  begin
    select count(*),
           count(case when instr(path, 'project/' || p_snapshot.identifier || '_' || p_snapshot.oic_version || '/') > 0
                      then 1 end)
      into l_all, l_match
      from ocd_snapshot_files
     where snapshot_id = p_snapshot.snapshot_id and path like '%PROJECT-INF/project.xml';
    if l_all > 0 and l_match = 0 then
      fail(ocd_sec.e_invalid, 'The archive content does not match the integration code and version of this version.');
    end if;
  end;

  function base_path(p_project ocd_projects%rowtype, p_artifact_type varchar2) return varchar2 is
  begin
    return case when p_project.oic_project_code is not null
                then '/projects/' || ocd_oic.url_encode(p_project.oic_project_code) end
           || case p_artifact_type
                when 'INTEGRATION' then '/integrations'
                when 'LOOKUP' then '/lookups'
                when 'LIBRARY' then '/libraries'
              end;
  end;

  function item_path(p_base varchar2, p_artifact_type varchar2, p_identifier varchar2, p_version varchar2)
    return varchar2 is
  begin
    return p_base || '/' || ocd_oic.url_encode(
             case when p_artifact_type = 'LOOKUP' then p_identifier else p_identifier || '|' || p_version end);
  end;

  -- Returns null when the artifact does not exist in the environment.
  function find_target(p_env_id number, p_path varchar2) return clob is
  begin
    return ocd_oic.get_json(p_env_id, p_path);
  exception
    when others then
      if sqlcode = ocd_sec.e_oic and ocd_oic.g_last_status = 404 then return null; end if;
      raise;
  end;

  procedure change_status(p_env_id number, p_path varchar2, p_status varchar2) is
    l_response clob;
  begin
    l_response := ocd_oic.send_json(p_env_id, 'PATCH', p_path,
                                    to_clob('{"status":"' || p_status || '"}'));
  end;

  -- Registering a new library needs its identification as extra form fields.
  function library_parts(p_snapshot ocd_snapshots%rowtype) return varchar2 is
    l_parts json_object_t := json_object_t();
  begin
    l_parts.put('name', p_snapshot.identifier);
    l_parts.put('code', p_snapshot.identifier);
    l_parts.put('version', p_snapshot.oic_version);
    l_parts.put('type', 'API');
    return l_parts.to_string;
  end;

  function new_deployment(p_project_id number, p_snapshot_id number, p_type varchar2, p_identifier varchar2,
                          p_version varchar2, p_env_id number, p_action varchar2) return number is
    l_user number := ocd_sec.current_user_id;
    l_id   number;
  begin
    insert into ocd_deployments (project_id, snapshot_id, artifact_type, identifier, oic_version,
                                 target_env_id, action, status, requested_by)
    values (p_project_id, p_snapshot_id, p_type, p_identifier, p_version, p_env_id, p_action, 'RUNNING', l_user)
    returning deployment_id into l_id;
    return l_id;
  end;

  procedure finish(p_id number, p_status varchar2, p_http number, p_response clob) is
  begin
    update ocd_deployments
       set status = p_status, http_status = p_http, response = p_response, finished_at = systimestamp
     where deployment_id = p_id;
    commit;
  end;

  function deploy(p_project_id number, p_snapshot_id number, p_target_env_id number,
                  p_activate varchar2 default 'N') return number is
    l_project     ocd_projects%rowtype;
    l_env         ocd_environments%rowtype;
    l_snap        ocd_snapshots%rowtype;
    l_token       clob;
    l_id          number;
    l_base        varchar2(4000);
    l_item        varchar2(4000);
    l_current     clob;
    l_backup      blob;
    l_backup_id   number;
    l_response    clob;
    l_exists      boolean;
    l_deactivated boolean := false;
    l_imported    boolean := false;
    l_sent        boolean := false;
    l_status      number;
    l_error       varchar2(4000);
    l_parts       varchar2(4000);
  begin
    l_env := authorized_target(p_project_id, p_target_env_id);
    l_project := get_project(p_project_id);
    begin
      select * into l_snap from ocd_snapshots where snapshot_id = p_snapshot_id and project_id = p_project_id;
    exception
      when no_data_found then fail(ocd_sec.e_not_authorized, 'This version does not belong to the project.');
    end;

    if p_activate is null or p_activate not in ('Y','N') then fail(ocd_sec.e_invalid, 'Activate must be Y or N.'); end if;
    if l_snap.artifact_type = 'CONNECTION' then
      fail(ocd_sec.e_invalid, 'Connections cannot be deployed.');
    end if;
    if p_activate = 'Y' and l_snap.artifact_type != 'INTEGRATION' then
      fail(ocd_sec.e_invalid, 'Only integrations can be activated.');
    end if;
    if l_snap.artifact_type != 'LOOKUP' and l_snap.oic_version = '-' then
      fail(ocd_sec.e_invalid, 'This version has no OIC version number.');
    end if;
    assert_in_scope(l_project, l_snap.artifact_type, l_snap.identifier);
    if l_snap.artifact_type = 'INTEGRATION' then
      assert_content_matches(l_snap);
    end if;
    if l_env.stage = 'PROD' and l_project.require_review = 'Y'
       and ocd_review.is_approved_yn(p_snapshot_id) != 'Y' then
      fail(ocd_sec.e_not_authorized, 'Production deployment needs an approved review for this version.');
    end if;
    l_token := ocd_oauth.access_token(p_target_env_id);  -- ask for authorization before recording anything

    l_id := new_deployment(p_project_id, p_snapshot_id, l_snap.artifact_type, l_snap.identifier,
                           l_snap.oic_version, p_target_env_id, 'IMPORT_ADD');
    ocd_sec.audit('DEPLOY', p_project_id, p_target_env_id,
                  'deployment=' || l_id || ' ' || l_snap.artifact_type || ' ' || l_snap.identifier);
    commit;

    begin
      l_base := base_path(l_project, l_snap.artifact_type);
      l_item := item_path(l_base, l_snap.artifact_type, l_snap.identifier, l_snap.oic_version);
      l_current := find_target(p_target_env_id, l_item);
      l_exists := l_current is not null;

      if l_exists then
        update ocd_deployments set action = 'IMPORT_REPLACE' where deployment_id = l_id;
        -- Replacing a whole lookup would overwrite environment specific values. It is only allowed to
        -- restore a copy taken from this same environment.
        if l_snap.artifact_type = 'LOOKUP' and nvl(l_snap.source_env_id, -1) != p_target_env_id then
          fail(ocd_sec.e_invalid, 'The lookup already exists in the target. Use lookup promotion to move values.');
        end if;
        if l_snap.artifact_type = 'INTEGRATION' and json_value(l_current, '$.status') = 'ACTIVATED'
           and p_activate = 'N' then
          fail(ocd_sec.e_invalid, 'The target integration is active. Deactivate it first or deploy with activation.');
        end if;

        l_backup := ocd_oic.get_blob(p_target_env_id, l_item || '/archive');
        savepoint before_backup;
        begin
          l_backup_id := ocd_snapshot.store(
              p_project_id, l_snap.artifact_type, l_snap.identifier, l_snap.oic_version, p_target_env_id,
              l_snap.identifier || case when l_snap.oic_version != '-' then '_' || l_snap.oic_version end
                || case l_snap.artifact_type when 'INTEGRATION' then '.iar' when 'LOOKUP' then '.csv' else '.jar' end,
              l_backup, 'Backup before deployment ' || l_id, false);
        exception
          when others then
            rollback to before_backup;
            raise;
        end;
        update ocd_deployments set backup_snapshot_id = l_backup_id where deployment_id = l_id;
        commit;

        if l_snap.artifact_type = 'INTEGRATION' and json_value(l_current, '$.status') = 'ACTIVATED' then
          change_status(p_target_env_id, l_item, 'CONFIGURED');
          l_deactivated := true;
        end if;
      end if;

      if l_snap.artifact_type = 'LIBRARY' and not l_exists then
        l_parts := library_parts(l_snap);
      end if;
      l_sent := true;
      l_response := ocd_oic.send_file(
          p_target_env_id,
          case when l_exists and l_snap.artifact_type != 'LIBRARY' then 'PUT' else 'POST' end,
          case when l_exists and l_snap.artifact_type = 'LIBRARY' then l_item else l_base end || '/archive',
          l_snap.file_name, l_snap.content, l_parts);
      l_imported := true;
      l_status := ocd_oic.g_last_status;

      if p_activate = 'Y' then
        change_status(p_target_env_id, l_item, 'ACTIVATED');
        l_status := ocd_oic.g_last_status;
      end if;
      finish(l_id, 'SUCCESS', l_status, l_response);
    exception
      when others then
        l_status := ocd_oic.g_last_status;
        l_error := substr(case when l_imported then 'Imported, but activation failed. ' end || sqlerrm, 1, 3000);
        -- A failure must leave the target as it was before.
        declare
          l_kept  boolean := false;
          l_dummy clob;
        begin
          if not l_imported then
            -- A refusal (4xx) or a failure before any write changed nothing. Without an answer we cannot tell.
            l_kept := not l_sent or nvl(l_status between 400 and 499, false);
          elsif l_exists and l_snap.artifact_type = 'INTEGRATION' then
            l_dummy := ocd_oic.send_file(p_target_env_id, 'PUT', l_base || '/archive', l_snap.file_name, l_backup, null);
            l_error := l_error || ' The previous version was restored on the target.';
            l_kept := true;
          else
            l_error := l_error || ' The imported artifact remains on the target, not activated.';
          end if;
          if l_deactivated then
            change_status(p_target_env_id, l_item, 'ACTIVATED');
            l_error := l_error || ' The previous integration was reactivated.';
          end if;
          if l_kept then
            l_error := substr(l_error || ' The target was kept as it was.', 1, 4000);
          elsif not l_imported then
            l_error := substr(l_error || ' WARNING: check the target, it may have changed.', 1, 4000);
          end if;
        exception
          when others then
            l_error := substr(l_error || ' WARNING: could not restore the previous state. Check the target in OIC.', 1, 4000);
        end;
        finish(l_id, 'FAILED', l_status, l_error);
    end;
    return l_id;
  end;

  function set_activation(p_project_id number, p_env_id number, p_identifier varchar2, p_oic_version varchar2,
                          p_active varchar2) return number is
    l_project ocd_projects%rowtype;
    l_env     ocd_environments%rowtype;
    l_token   clob;
    l_id      number;
  begin
    l_env := authorized_target(p_project_id, p_env_id);
    l_project := get_project(p_project_id);
    if p_active is null or p_active not in ('Y','N') then fail(ocd_sec.e_invalid, 'Active must be Y or N.'); end if;
    if p_identifier is null or p_oic_version is null or p_oic_version = '-' then
      fail(ocd_sec.e_invalid, 'Integration code and version are required.');
    end if;
    assert_in_scope(l_project, 'INTEGRATION', p_identifier);
    l_token := ocd_oauth.access_token(p_env_id);

    l_id := new_deployment(p_project_id, null, 'INTEGRATION', p_identifier, p_oic_version, p_env_id,
                           case p_active when 'Y' then 'ACTIVATE' else 'DEACTIVATE' end);
    ocd_sec.audit(case p_active when 'Y' then 'ACTIVATE' else 'DEACTIVATE' end, p_project_id, p_env_id,
                  p_identifier || '|' || p_oic_version);
    commit;
    begin
      change_status(p_env_id,
                    item_path(base_path(l_project, 'INTEGRATION'), 'INTEGRATION', p_identifier, p_oic_version),
                    case p_active when 'Y' then 'ACTIVATED' else 'CONFIGURED' end);
      finish(l_id, 'SUCCESS', ocd_oic.g_last_status, null);
    exception
      when others then
        finish(l_id, 'FAILED', ocd_oic.g_last_status, substr(sqlerrm, 1, 4000));
    end;
    return l_id;
  end;
end ocd_deploy;
/
