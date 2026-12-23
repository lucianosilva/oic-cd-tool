create or replace package body ocd_sync as
  c_page_size constant pls_integer := 100;
  c_max_pages constant pls_integer := 1000;
  c_any_role  constant varchar2(100) := 'PROJECT_ADMIN:DEVELOPER:REVIEWER:RELEASE_MANAGER:VIEWER';

  procedure fail(p_code pls_integer, p_msg varchar2) is
  begin
    raise_application_error(p_code, p_msg);
  end;

  -- First non-null value among the attribute spellings used by the API and its documentation.
  function attr(p_item json_object_t, p_name varchar2, p_alt1 varchar2 default null,
                p_alt2 varchar2 default null) return varchar2 is
    l_value varchar2(32767);
  begin
    l_value := p_item.get_string(p_name);
    if l_value is null and p_alt1 is not null then l_value := p_item.get_string(p_alt1); end if;
    if l_value is null and p_alt2 is not null then l_value := p_item.get_string(p_alt2); end if;
    return l_value;
  end;

  function parse_time(p_value varchar2) return timestamp with time zone is
    l_value varchar2(100) := substr(p_value, 1, 100);
  begin
    if l_value is null then return null; end if;
    l_value := regexp_replace(l_value, 'Z$', '+00:00');
    l_value := regexp_replace(l_value, '([+-]\d\d)(\d\d)$', '\1:\2');
    l_value := regexp_replace(l_value, '(T\d\d:\d\d:\d\d)([+-])', '\1.0\2');
    return to_timestamp_tz(l_value default null on conversion error, 'YYYY-MM-DD"T"HH24:MI:SS.FFTZH:TZM');
  end;

  procedure save_artifact(p_env_id number, p_oic_project varchar2, p_type varchar2, p_item json_object_t,
                          p_identifier varchar2, p_version varchar2, p_now timestamp with time zone) is
    l_name        ocd_artifacts.name%type;
    l_status      ocd_artifacts.status%type;
    l_description ocd_artifacts.description%type;
    l_updated_at  timestamp with time zone;
    l_updated_by  ocd_artifacts.oic_updated_by%type;
    l_raw         clob := p_item.to_clob;
    l_version     ocd_artifacts.oic_version%type := nvl(p_version, '-');
  begin
    l_name := substr(nvl(attr(p_item, 'name', 'displayName', 'display-name'), p_identifier), 1, 400);
    l_status := substr(attr(p_item, 'status'), 1, 60);
    l_description := substr(attr(p_item, 'description'), 1, 4000);
    l_updated_at := parse_time(coalesce(attr(p_item, 'lastUpdated', 'last-updated'),
                                        attr(p_item, 'lastUpdatedDate', 'last-updated-date')));
    l_updated_by := substr(attr(p_item, 'lastUpdatedBy', 'last-updated-by'), 1, 320);

    update ocd_artifacts
       set name = l_name, status = l_status, description = l_description, oic_updated_at = l_updated_at,
           oic_updated_by = l_updated_by, raw_json = l_raw, refreshed_at = p_now, is_removed = 'N'
     where env_id = p_env_id and nvl(oic_project_code, '-') = nvl(p_oic_project, '-')
       and artifact_type = p_type and identifier = p_identifier and oic_version = l_version;
    if sql%rowcount = 0 then
      insert into ocd_artifacts (env_id, oic_project_code, artifact_type, identifier, oic_version, name,
                                 status, description, oic_updated_at, oic_updated_by, raw_json, refreshed_at)
      values (p_env_id, p_oic_project, p_type, p_identifier, l_version, l_name,
              l_status, l_description, l_updated_at, l_updated_by, l_raw, p_now);
    end if;
  end;

  -- Reads every page of one list resource and stores its items. Returns the number of items stored.
  function load_type(p_env_id number, p_oic_project varchar2, p_type varchar2, p_resource varchar2,
                     p_name_filter varchar2, p_now timestamp with time zone) return number is
    l_path    varchar2(1000);
    l_page    json_object_t;
    l_items   json_array_t;
    l_item    json_object_t;
    l_id      varchar2(4000);
    l_code    varchar2(4000);
    l_version varchar2(4000);
    l_offset  pls_integer := 0;
    l_count   pls_integer := 0;
    l_more    boolean;
  begin
    l_path := case when p_oic_project is not null
                   then '/projects/' || ocd_oic.url_encode(p_oic_project) end || '/' || p_resource;
    for page in 1 .. c_max_pages loop
      l_page := json_object_t.parse(
        ocd_oic.get_json(p_env_id, l_path, 'limit=' || c_page_size || '&offset=' || l_offset));
      l_items := l_page.get_array('items');
      if l_items is null then
        fail(ocd_sec.e_oic, 'Unexpected response from OIC: no item list for ' || p_resource || '.');
      end if;

      for i in 0 .. l_items.get_size - 1 loop
        l_item := treat(l_items.get(i) as json_object_t);
        l_id := attr(l_item, 'id');
        l_version := null;
        if p_type in ('INTEGRATION', 'LIBRARY') then
          -- id is CODE|version
          l_code := nvl(attr(l_item, 'code'), regexp_substr(l_id, '^[^|]+'));
          l_version := nvl(attr(l_item, 'version'), regexp_substr(l_id, '[^|]+$', instr(l_id, '|') + 1));
        elsif p_type = 'LOOKUP' then
          l_code := attr(l_item, 'name');
        else
          l_code := nvl(l_id, attr(l_item, 'name'));
        end if;
        if l_code is not null
           and (p_name_filter is null or instr(upper(l_code), upper(p_name_filter)) = 1) then
          save_artifact(p_env_id, p_oic_project, p_type, l_item, l_code, l_version, p_now);
          l_count := l_count + 1;
        end if;
      end loop;

      l_offset := l_offset + l_items.get_size;
      -- The API examples use hasMore/totalResults, its schemas has-more/total-results.
      if l_page.has('hasMore') then
        l_more := l_page.get_boolean('hasMore');
      elsif l_page.has('has-more') then
        l_more := l_page.get_boolean('has-more');
      elsif l_page.has('totalResults') then
        l_more := l_offset < l_page.get_number('totalResults');
      elsif l_page.has('total-results') then
        l_more := l_offset < l_page.get_number('total-results');
      else
        l_more := l_items.get_size = c_page_size;
      end if;
      exit when not nvl(l_more, false) or l_items.get_size = 0;
    end loop;
    return l_count;
  end;

  function refresh(p_project_id number, p_env_id number) return number is
    l_project ocd_projects%rowtype;
    l_filter  ocd_projects.name_filter%type;
    l_linked  number;
    l_now     timestamp with time zone := systimestamp;
    l_count   number := 0;
    l_removed number;
  begin
    ocd_sec.assert_role(p_project_id, c_any_role);
    begin
      select * into l_project from ocd_projects where project_id = p_project_id;
    exception
      when no_data_found then fail(ocd_sec.e_invalid, 'Project not found.');
    end;
    select count(*) into l_linked from ocd_project_environments
     where project_id = p_project_id and env_id = p_env_id;
    if l_linked = 0 then
      fail(ocd_sec.e_invalid, 'The environment is not linked to this project.');
    end if;
    if l_project.oic_project_code is null then
      l_filter := l_project.name_filter;
    end if;

    savepoint ocd_sync_refresh;
    l_count := load_type(p_env_id, l_project.oic_project_code, 'INTEGRATION', 'integrations', l_filter, l_now)
             + load_type(p_env_id, l_project.oic_project_code, 'LOOKUP', 'lookups', null, l_now)
             + load_type(p_env_id, l_project.oic_project_code, 'LIBRARY', 'libraries', null, l_now)
             + load_type(p_env_id, l_project.oic_project_code, 'CONNECTION', 'connections', null, l_now);

    -- Only rows inside the refreshed scope can be declared removed.
    update ocd_artifacts
       set is_removed = 'Y'
     where env_id = p_env_id
       and nvl(oic_project_code, '-') = nvl(l_project.oic_project_code, '-')
       and refreshed_at < l_now
       and is_removed = 'N'
       and (artifact_type <> 'INTEGRATION' or l_filter is null or instr(upper(identifier), upper(l_filter)) = 1);
    l_removed := sql%rowcount;

    ocd_sec.audit('REFRESH', p_project_id, p_env_id, l_count || ' artifacts, ' || l_removed || ' removed');
    return l_count;
  exception
    when others then
      if l_linked > 0 then  -- the savepoint exists only past the link check
        rollback to savepoint ocd_sync_refresh;
      end if;
      raise;
  end;
end ocd_sync;
/
