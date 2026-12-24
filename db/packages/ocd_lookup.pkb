create or replace package body ocd_lookup as
  c_max_key constant pls_integer := 1000;

  type t_index is table of pls_integer index by varchar2(4000);

  procedure fail(p_code pls_integer, p_msg varchar2) is
  begin
    raise_application_error(p_code, p_msg);
  end;

  -- Equality where two empty values are equal.
  function same(p_a varchar2, p_b varchar2) return boolean is
  begin
    return (p_a is null and p_b is null) or nvl(p_a = p_b, false);
  end;

  -- Value p_index (0 based) of a row as text. Missing and null values are both empty.
  function cell(p_values json_array_t, p_index pls_integer) return varchar2 is
    l_element json_element_t;
  begin
    if p_index >= p_values.get_size then return null; end if;
    l_element := p_values.get(p_index);
    if l_element.is_null then
      return null;
    elsif l_element.is_string then
      return p_values.get_string(p_index);
    end if;
    return l_element.to_string;
  end;

  -- Appends a string, writing "" (not null) for empty values.
  procedure append_value(p_values in out nocopy json_array_t, p_value varchar2) is
  begin
    if p_value is null then
      p_values.append(json_array_t.parse('[""]').get(0));
    else
      p_values.append(p_value);
    end if;
  end;

  function row_values(p_rows json_array_t, p_index pls_integer) return json_array_t is
  begin
    return treat(p_rows.get(p_index) as json_object_t).get_array('rowData');
  end;

  function rows_of(p_lookup json_object_t) return json_array_t is
  begin
    if p_lookup.has('rows') and p_lookup.get('rows').is_array then
      return p_lookup.get_array('rows');
    end if;
    return json_array_t();
  end;

  function lookup_path(p_project_id number, p_lookup_name varchar2 default null) return varchar2 is
    l_code ocd_projects.oic_project_code%type;
  begin
    select oic_project_code into l_code from ocd_projects where project_id = p_project_id;
    return case when l_code is not null then '/projects/' || ocd_oic.url_encode(l_code) end
           || '/lookups'
           || case when p_lookup_name is not null then '/' || ocd_oic.url_encode(p_lookup_name) end;
  end;

  -- Returns null when the lookup does not exist in the environment.
  function read_lookup(p_env_id number, p_path varchar2) return json_object_t is
    l_body clob;
  begin
    l_body := ocd_oic.get_json(p_env_id, p_path);
    return json_object_t.parse(l_body);
  exception
    when others then
      if sqlcode = ocd_sec.e_oic and ocd_oic.g_last_status = 404 then return null; end if;
      raise;
  end;

  -- Hash of the columns and values only, so that metadata such as lastUpdated does not count as a change.
  function content_hash(p_lookup json_object_t) return varchar2 is
    l_content json_object_t := json_object_t();
    l_values  json_array_t := json_array_t();
    l_rows    json_array_t;
  begin
    if p_lookup is null then return null; end if;
    l_rows := rows_of(p_lookup);
    for i in 0 .. l_rows.get_size - 1 loop
      l_values.append(row_values(l_rows, i));
    end loop;
    l_content.put('columns', p_lookup.get_array('columns'));
    l_content.put('rows', l_values);
    return ocd_sec.sha256_clob(l_content.to_clob);
  end;

  procedure assert_linked(p_project_id number, p_env_id number) is
    l_n number;
  begin
    select count(*) into l_n
      from ocd_project_environments pe
      join ocd_environments e on e.env_id = pe.env_id
      join ocd_projects p on p.project_id = pe.project_id and p.org_id = e.org_id
     where pe.project_id = p_project_id and pe.env_id = p_env_id and e.is_active = 'Y';
    if l_n = 0 then fail(ocd_sec.e_not_authorized, 'This environment is not available to the project.'); end if;
  end;

  function compare(p_project_id number, p_lookup_name varchar2, p_source_env_id number, p_target_env_id number,
                   p_key_column varchar2 default null) return number is
    l_path        varchar2(4000);
    l_source      json_object_t;
    l_target      json_object_t;
    l_columns     json_array_t;
    l_source_cols json_array_t;
    l_source_rows json_array_t;
    l_target_rows json_array_t := json_array_t();
    l_source_pos  t_index;  -- column name -> position in the source
    l_source_keys t_index;
    l_target_keys t_index;
    l_key_pos     pls_integer;
    l_key         varchar2(32767);
    l_id          number;
    l_row_no      pls_integer := 0;
    l_user        number;
    l_key_column  varchar2(32767);
    l_hash        varchar2(64);
    l_cols_json   clob;

    -- Row of a lookup as an array in the order of l_columns.
    function ordered(p_rows json_array_t, p_index pls_integer, p_is_source boolean) return json_array_t is
      l_in  json_array_t := row_values(p_rows, p_index);
      l_out json_array_t := json_array_t();
    begin
      for c in 0 .. l_columns.get_size - 1 loop
        append_value(l_out, cell(l_in, case when p_is_source then l_source_pos(l_columns.get_string(c)) else c end));
      end loop;
      return l_out;
    end;

    procedure index_keys(p_rows json_array_t, p_is_source boolean, p_keys in out nocopy t_index) is
      l_label varchar2(10) := case when p_is_source then 'source' else 'target' end;
    begin
      for i in 0 .. p_rows.get_size - 1 loop
        l_key := cell(ordered(p_rows, i, p_is_source), l_key_pos);
        if trim(l_key) is null then
          fail(ocd_sec.e_invalid, 'Row ' || (i + 1) || ' of the ' || l_label || ' lookup has a blank key.');
        elsif length(l_key) > c_max_key then
          fail(ocd_sec.e_invalid, 'Row ' || (i + 1) || ' of the ' || l_label || ' lookup has a key that is too long.');
        elsif p_keys.exists(l_key) then
          fail(ocd_sec.e_invalid, 'Duplicate key "' || substr(l_key, 1, 200) || '" in the ' || l_label
                                  || ' lookup. Choose another key column or fix the lookup.');
        end if;
        p_keys(l_key) := i;
      end loop;
    end;

    procedure add_row(p_key varchar2, p_status varchar2, p_source json_array_t, p_target json_array_t) is
      l_source_json clob;
      l_target_json clob;
    begin
      l_row_no := l_row_no + 1;
      if p_source is not null then l_source_json := p_source.to_clob; end if;
      if p_target is not null then l_target_json := p_target.to_clob; end if;
      insert into ocd_lookup_migration_rows (migration_id, row_no, key_value, diff_status, source_json, target_json)
      values (l_id, l_row_no, p_key, p_status, l_source_json, l_target_json);
    end;
  begin
    ocd_sec.assert_role(p_project_id, 'PROJECT_ADMIN:DEVELOPER:REVIEWER:RELEASE_MANAGER:VIEWER');
    if trim(p_lookup_name) is null then fail(ocd_sec.e_invalid, 'Lookup name is required.'); end if;
    if p_source_env_id = p_target_env_id then
      fail(ocd_sec.e_invalid, 'Source and target environments must be different.');
    end if;
    assert_linked(p_project_id, p_source_env_id);
    assert_linked(p_project_id, p_target_env_id);
    l_path := lookup_path(p_project_id, p_lookup_name);

    l_source := read_lookup(p_source_env_id, l_path);
    if l_source is null then fail(ocd_sec.e_invalid, 'The lookup does not exist in the source environment.'); end if;
    l_target := read_lookup(p_target_env_id, l_path);
    l_source_cols := l_source.get_array('columns');
    l_source_rows := rows_of(l_source);
    if l_target is null then
      l_columns := l_source_cols;
    else
      l_columns := l_target.get_array('columns');
      l_target_rows := rows_of(l_target);
    end if;

    for c in 0 .. l_source_cols.get_size - 1 loop
      if l_source_pos.exists(l_source_cols.get_string(c)) then
        fail(ocd_sec.e_invalid, 'The source lookup has duplicate column names.');
      end if;
      l_source_pos(l_source_cols.get_string(c)) := c;
    end loop;
    if l_columns.get_size != l_source_cols.get_size then
      fail(ocd_sec.e_invalid, 'Source and target lookups have different columns.');
    end if;
    l_key_column := nvl(p_key_column, l_columns.get_string(0));
    for c in 0 .. l_columns.get_size - 1 loop
      if not l_source_pos.exists(l_columns.get_string(c)) then
        fail(ocd_sec.e_invalid, 'Source and target lookups have different columns.');
      end if;
      if l_columns.get_string(c) = l_key_column then l_key_pos := c; end if;
    end loop;
    if l_key_pos is null then fail(ocd_sec.e_invalid, 'Key column not found in the lookup.'); end if;

    index_keys(l_source_rows, true, l_source_keys);
    index_keys(l_target_rows, false, l_target_keys);

    l_hash := content_hash(l_target);
    l_cols_json := l_columns.to_clob;
    l_user := ocd_sec.current_user_id;
    insert into ocd_lookup_migrations (project_id, lookup_name, source_env_id, target_env_id, key_column,
                                       columns_json, target_hash, created_by)
    values (p_project_id, p_lookup_name, p_source_env_id, p_target_env_id, l_key_column,
            l_cols_json, l_hash, l_user)
    returning migration_id into l_id;

    for i in 0 .. l_source_rows.get_size - 1 loop
      declare
        l_src  json_array_t := ordered(l_source_rows, i, true);
        l_tgt  json_array_t;
        l_same boolean := true;
      begin
        l_key := cell(l_src, l_key_pos);
        if l_target_keys.exists(l_key) then
          l_tgt := ordered(l_target_rows, l_target_keys(l_key), false);
          for c in 0 .. l_columns.get_size - 1 loop
            if not same(cell(l_src, c), cell(l_tgt, c)) then l_same := false; end if;
          end loop;
          add_row(l_key, case when l_same then 'SAME' else 'DIFFERENT' end, l_src, l_tgt);
        else
          add_row(l_key, 'ONLY_SOURCE', l_src, null);
        end if;
      end;
    end loop;
    for i in 0 .. l_target_rows.get_size - 1 loop
      declare
        l_tgt json_array_t := ordered(l_target_rows, i, false);
      begin
        l_key := cell(l_tgt, l_key_pos);
        if not l_source_keys.exists(l_key) then
          add_row(l_key, 'ONLY_TARGET', null, l_tgt);
        end if;
      end;
    end loop;
    ocd_sec.audit('LOOKUP_COMPARE', p_project_id, p_target_env_id, p_lookup_name || ' migration=' || l_id);
    return l_id;
  end;

  -- Locks a draft migration after checking the role required by the target stage.
  function editable_migration(p_migration_id number) return ocd_lookup_migrations%rowtype is
    l_m     ocd_lookup_migrations%rowtype;
    l_stage ocd_environments.stage%type;
  begin
    begin
      select * into l_m from ocd_lookup_migrations where migration_id = p_migration_id for update;
    exception
      when no_data_found then fail(ocd_sec.e_invalid, 'Comparison not found.');
    end;
    select stage into l_stage from ocd_environments where env_id = l_m.target_env_id;
    ocd_sec.assert_role(l_m.project_id,
                        case l_stage when 'DEV' then 'DEVELOPER:RELEASE_MANAGER' else 'RELEASE_MANAGER' end);
    if l_m.status != 'DRAFT' or l_m.deployment_id is not null then
      fail(ocd_sec.e_invalid, 'This comparison was already applied. Compare again.');
    end if;
    return l_m;
  end;

  -- Edited values must keep one value per column and must not change the key of the row.
  function checked_override(p_json clob, p_migration ocd_lookup_migrations%rowtype, p_key varchar2) return clob is
    l_columns json_array_t := json_array_t.parse(p_migration.columns_json);
    l_in      json_array_t;
    l_out     json_array_t := json_array_t();
  begin
    begin
      l_in := json_array_t.parse(p_json);
    exception
      when others then fail(ocd_sec.e_invalid, 'Edited values must be a JSON array.');
    end;
    if l_in.get_size != l_columns.get_size then
      fail(ocd_sec.e_invalid, 'Edited values need one value per column.');
    end if;
    for c in 0 .. l_in.get_size - 1 loop
      if not (l_in.get(c).is_string or l_in.get(c).is_null) then
        fail(ocd_sec.e_invalid, 'Edited values must be text.');
      end if;
      append_value(l_out, cell(l_in, c));
      if l_columns.get_string(c) = p_migration.key_column and nvl(cell(l_in, c) != p_key, true) then
        fail(ocd_sec.e_invalid, 'The key value cannot be edited.');
      end if;
    end loop;
    return l_out.to_clob;
  end;

  procedure withdraw_approval(p_migration_id number) is
  begin
    update ocd_lookup_migrations
       set approval_status = 'NONE', submitted_by = null, submitted_at = null,
           decided_by = null, decided_at = null, decision_note = null
     where migration_id = p_migration_id and approval_status != 'NONE';
  end;

  procedure set_action(p_migration_id number, p_row_no number, p_action varchar2,
                       p_override_json clob default null) is
    l_m        ocd_lookup_migrations%rowtype;
    l_row      ocd_lookup_migration_rows%rowtype;
    l_override clob;
    l_user     number;
  begin
    l_m := editable_migration(p_migration_id);
    begin
      select * into l_row from ocd_lookup_migration_rows
       where migration_id = p_migration_id and row_no = p_row_no;
    exception
      when no_data_found then fail(ocd_sec.e_invalid, 'Row not found.');
    end;
    if p_action is null or p_action not in ('ADD','UPDATE','KEEP')
       or (p_action = 'ADD' and l_row.diff_status != 'ONLY_SOURCE')
       or (p_action = 'UPDATE' and l_row.diff_status != 'DIFFERENT') then
      fail(ocd_sec.e_invalid, 'This action is not valid for the row.');
    end if;
    if p_action != 'KEEP' and p_override_json is not null then
      l_override := checked_override(p_override_json, l_m, l_row.key_value);
    end if;
    if l_row.action = p_action
       and ((l_row.override_json is null and l_override is null)
            or nvl(dbms_lob.compare(l_row.override_json, l_override), 1) = 0) then
      return;  -- saving the same choice again keeps the approval
    end if;
    l_user := ocd_sec.current_user_id;
    update ocd_lookup_migration_rows set action = p_action, override_json = l_override, changed_by = l_user
     where migration_id = p_migration_id and row_no = p_row_no;
    withdraw_approval(p_migration_id);
  end;

  procedure select_all_new(p_migration_id number) is
    l_m    ocd_lookup_migrations%rowtype;
    l_user number;
  begin
    l_m := editable_migration(p_migration_id);
    l_user := ocd_sec.current_user_id;
    update ocd_lookup_migration_rows set action = 'ADD', changed_by = l_user
     where migration_id = l_m.migration_id and diff_status = 'ONLY_SOURCE' and action != 'ADD';
    if sql%rowcount > 0 then withdraw_approval(l_m.migration_id); end if;
  end;

  function needs_approval_yn(p_migration_id number) return varchar2 is
    l_yn varchar2(1);
  begin
    select case when e.stage = 'PROD' and p.require_review = 'Y' then 'Y' else 'N' end into l_yn
      from ocd_lookup_migrations m
      join ocd_environments e on e.env_id = m.target_env_id
      join ocd_projects p on p.project_id = m.project_id
     where m.migration_id = p_migration_id;
    return l_yn;
  end;

  procedure submit(p_migration_id number) is
    l_m    ocd_lookup_migrations%rowtype;
    l_n    number;
    l_user number;
  begin
    l_m := editable_migration(p_migration_id);
    select count(*) into l_n from ocd_lookup_migration_rows
     where migration_id = p_migration_id and action in ('ADD','UPDATE');
    if l_n = 0 then fail(ocd_sec.e_invalid, 'Select at least one row to add or update.'); end if;
    l_user := ocd_sec.current_user_id;
    update ocd_lookup_migrations
       set approval_status = 'PENDING', submitted_by = l_user, submitted_at = systimestamp,
           decided_by = null, decided_at = null, decision_note = null
     where migration_id = p_migration_id;
    ocd_sec.audit('LOOKUP_SUBMIT', l_m.project_id, l_m.target_env_id,
                  l_m.lookup_name || ' migration=' || p_migration_id || ' rows=' || l_n);
  end;

  procedure decide(p_migration_id number, p_status varchar2, p_note varchar2 default null) is
    l_m    ocd_lookup_migrations%rowtype;
    l_user number;
    l_n    number;
  begin
    begin
      select * into l_m from ocd_lookup_migrations where migration_id = p_migration_id for update;
    exception
      when no_data_found then fail(ocd_sec.e_invalid, 'Comparison not found.');
    end;
    ocd_sec.assert_role(l_m.project_id, 'REVIEWER:PROJECT_ADMIN');
    if p_status is null or p_status not in ('APPROVED','CHANGES_REQUESTED') then
      fail(ocd_sec.e_invalid, 'Decision must be APPROVED or CHANGES_REQUESTED.');
    end if;
    if l_m.approval_status != 'PENDING' or l_m.status != 'DRAFT' then
      fail(ocd_sec.e_invalid, 'This selection is not waiting for approval.');
    end if;
    l_user := ocd_sec.current_user_id;
    select count(*) into l_n from ocd_lookup_migration_rows
     where migration_id = p_migration_id and changed_by = l_user;
    if l_n > 0 or l_user in (l_m.created_by, l_m.submitted_by) then
      fail(ocd_sec.e_not_authorized, 'You cannot approve a change you prepared.');
    end if;
    if p_status = 'CHANGES_REQUESTED' and trim(p_note) is null then
      fail(ocd_sec.e_invalid, 'Say what needs to change.');
    end if;
    update ocd_lookup_migrations
       set approval_status = p_status, decided_by = l_user, decided_at = systimestamp,
           decision_note = substr(trim(p_note), 1, 4000)
     where migration_id = p_migration_id;
    ocd_sec.audit('LOOKUP_' || p_status, l_m.project_id, l_m.target_env_id,
                  l_m.lookup_name || ' migration=' || p_migration_id);
  end;

  -- Current target (or a new lookup) with only the selected rows added or replaced.
  function merged(p_migration ocd_lookup_migrations%rowtype, p_target json_object_t) return json_object_t is
    c_read_only constant sys.odcivarchar2list := sys.odcivarchar2list(
      'rows-as-array', 'row-count', 'created', 'created-by', 'last-updated', 'last-updated-by', 'lastUpdated',
      'lastUpdatedBy', 'locked-by', 'locked-date', 'locked-flag', 'locked-dvm-flag', 'usage', 'usage-active',
      'resource-path', 'status', 'links');
    l_lookup  json_object_t := p_target;
    l_columns json_array_t := json_array_t.parse(p_migration.columns_json);
    l_rows    json_array_t := json_array_t();
    l_keys    t_index;
    l_key_pos pls_integer;
    l_row     json_object_t;
    l_values  json_array_t;
  begin
    for c in 0 .. l_columns.get_size - 1 loop
      if l_columns.get_string(c) = p_migration.key_column then l_key_pos := c; end if;
    end loop;
    if l_lookup is null then
      l_lookup := json_object_t();
      l_lookup.put('name', p_migration.lookup_name);
      l_lookup.put('columns', l_columns);
    else
      for i in 1 .. c_read_only.count loop
        l_lookup.remove(c_read_only(i));
      end loop;
      l_rows := rows_of(l_lookup);
    end if;
    for i in 0 .. l_rows.get_size - 1 loop
      l_keys(cell(row_values(l_rows, i), l_key_pos)) := i;
    end loop;

    for r in (select key_value, action, nvl(override_json, source_json) values_json
                from ocd_lookup_migration_rows
               where migration_id = p_migration.migration_id and action in ('ADD','UPDATE')
               order by row_no) loop
      l_values := json_array_t.parse(r.values_json);
      if r.action = 'UPDATE' then
        l_row := treat(l_rows.get(l_keys(r.key_value)) as json_object_t);
        l_row.put('rowData', l_values);
      else
        l_row := json_object_t();
        l_row.put('rowData', l_values);
        l_rows.append(l_row);
      end if;
    end loop;
    l_lookup.put('rows', l_rows);
    return l_lookup;
  end;

  -- Writes, for each selected row, what the target had, what the source has and what was written.
  procedure record_changes(p_m ocd_lookup_migrations%rowtype, p_deployment_id number, p_user number) is
    l_columns json_array_t := json_array_t.parse(p_m.columns_json);
    l_before  json_array_t;
    l_source  json_array_t;
    l_after   json_array_t;
    l_b       varchar2(4000);
    l_s       varchar2(4000);
    l_a       varchar2(4000);
    l_name    varchar2(400);

    function val(p_array json_array_t, p_i pls_integer) return varchar2 is
    begin
      if p_array is null or p_i >= p_array.get_size then return null; end if;
      return p_array.get_string(p_i);
    end;
  begin
    for r in (select * from ocd_lookup_migration_rows
               where migration_id = p_m.migration_id and action in ('ADD','UPDATE') order by row_no) loop
      l_before := case when r.target_json is not null then json_array_t.parse(r.target_json) end;
      l_source := json_array_t.parse(r.source_json);
      l_after  := json_array_t.parse(nvl(r.override_json, r.source_json));
      for c in 0 .. l_columns.get_size - 1 loop
        l_b := val(l_before, c);
        l_s := val(l_source, c);
        l_a := val(l_after, c);
        l_name := l_columns.get_string(c);
        if r.action = 'ADD' or nvl(l_b, chr(0)) != nvl(l_a, chr(0)) then
          insert into ocd_lookup_changes (deployment_id, project_id, lookup_name, source_env_id, target_env_id,
                                          operation, key_value, column_name, before_value, source_value, after_value,
                                          edited_yn, changed_by, approved_by, applied_by)
          values (p_deployment_id, p_m.project_id, p_m.lookup_name, p_m.source_env_id, p_m.target_env_id,
                  r.action, r.key_value, l_name, l_b, l_s, l_a,
                  case when nvl(l_s, chr(0)) != nvl(l_a, chr(0)) then 'Y' else 'N' end,
                  r.changed_by, case when p_m.approval_status = 'APPROVED' then p_m.decided_by end, p_user);
        end if;
      end loop;
    end loop;
  end;

  -- After a refused write: confirms the target still has what it had, writing it back if it does not.
  function keep_target(p_m ocd_lookup_migrations%rowtype, p_path varchar2, p_before json_object_t) return varchar2 is
    l_ignore clob;
  begin
    if same(content_hash(read_lookup(p_m.target_env_id, p_path)), p_m.target_hash) then
      return ' The target was kept as it was.';
    end if;
    if p_before is not null then
      l_ignore := ocd_oic.send_json(p_m.target_env_id, 'PUT', p_path, p_before.to_clob);
      return ' The previous values were written back. The target was kept as it was.';
    end if;
    return ' WARNING: check the target, it may have changed.';
  exception
    when others then
      return ' WARNING: could not confirm the target state. Check it in OIC.';
  end;

  function apply(p_migration_id number) return number is
    l_m         ocd_lookup_migrations%rowtype;
    l_path      varchar2(4000);
    l_token     clob;
    l_target    json_object_t;
    l_selected  number;
    l_user      number;
    l_id        number;
    l_backup    blob;
    l_backup_id number;
    l_body      clob;
    l_response  clob;
    l_error     varchar2(4000);
    l_status    number;
  begin
    l_m := editable_migration(p_migration_id);
    assert_linked(l_m.project_id, l_m.target_env_id);
    select count(*) into l_selected from ocd_lookup_migration_rows
     where migration_id = p_migration_id and action in ('ADD','UPDATE');
    if l_selected = 0 then fail(ocd_sec.e_invalid, 'Select at least one row to add or update.'); end if;
    if needs_approval_yn(p_migration_id) = 'Y' and l_m.approval_status != 'APPROVED' then
      fail(ocd_sec.e_not_authorized, 'Promoting to production needs approval of this selection.');
    end if;
    l_token := ocd_oauth.access_token(l_m.target_env_id);
    l_path := lookup_path(l_m.project_id, l_m.lookup_name);

    l_target := read_lookup(l_m.target_env_id, l_path);
    if not same(content_hash(l_target), l_m.target_hash) then
      fail(ocd_sec.e_invalid, 'The target lookup changed after the comparison. Compare again.');
    end if;

    l_user := ocd_sec.current_user_id;
    insert into ocd_deployments (project_id, artifact_type, identifier, oic_version, target_env_id,
                                 action, status, requested_by)
    values (l_m.project_id, 'LOOKUP', l_m.lookup_name, '-', l_m.target_env_id, 'LOOKUP_MERGE', 'RUNNING', l_user)
    returning deployment_id into l_id;
    -- Claiming the migration before the commit releases the lock prevents a second apply.
    update ocd_lookup_migrations set deployment_id = l_id where migration_id = p_migration_id;
    ocd_sec.audit('LOOKUP_APPLY', l_m.project_id, l_m.target_env_id,
                  l_m.lookup_name || ' migration=' || p_migration_id || ' rows=' || l_selected);
    commit;

    begin
      if l_target is not null then
        l_backup := ocd_oic.get_blob(l_m.target_env_id, l_path || '/archive');
        savepoint before_backup;
        begin
          l_backup_id := ocd_snapshot.store(l_m.project_id, 'LOOKUP', l_m.lookup_name, '-', l_m.target_env_id,
                                            l_m.lookup_name || '.csv', l_backup,
                                            'Backup before lookup promotion ' || l_id, false);
        exception
          when others then
            rollback to before_backup;
            raise;
        end;
        update ocd_deployments set backup_snapshot_id = l_backup_id where deployment_id = l_id;
        commit;
      end if;

      l_body := merged(l_m, l_target).to_clob;
      if l_target is null then
        l_response := ocd_oic.send_json(l_m.target_env_id, 'POST', lookup_path(l_m.project_id), l_body);
      else
        l_response := ocd_oic.send_json(l_m.target_env_id, 'PUT', l_path, l_body);
      end if;
      l_status := ocd_oic.g_last_status;
      update ocd_deployments set status = 'SUCCESS', http_status = l_status, response = l_response,
             finished_at = systimestamp
       where deployment_id = l_id;
      update ocd_lookup_migrations set status = 'APPLIED' where migration_id = p_migration_id;
      record_changes(l_m, l_id, l_user);
    exception
      when others then
        l_status := ocd_oic.g_last_status;
        l_error := substr(sqlerrm, 1, 3500);
        l_error := l_error || keep_target(l_m, l_path, l_target);
        delete from ocd_lookup_changes where deployment_id = l_id;
        update ocd_deployments set status = 'FAILED', http_status = l_status, response = l_error,
               finished_at = systimestamp
         where deployment_id = l_id;
        update ocd_lookup_migrations set status = 'FAILED' where migration_id = p_migration_id;
    end;
    commit;
    return l_id;
  end;
end ocd_lookup;
/
