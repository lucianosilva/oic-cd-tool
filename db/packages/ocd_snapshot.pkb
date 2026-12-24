create or replace package body ocd_snapshot as
  c_members      constant varchar2(100) := 'PROJECT_ADMIN:DEVELOPER:REVIEWER:RELEASE_MANAGER:VIEWER';
  c_writers      constant varchar2(100) := 'DEVELOPER:RELEASE_MANAGER';
  c_max_upload   constant number := 50 * 1024 * 1024;    -- uploaded archive
  c_max_expanded constant number := 200 * 1024 * 1024;   -- total uncompressed size (zip bomb guard)
  c_max_files    constant pls_integer := 5000;
  c_max_depth    constant pls_integer := 5;              -- nested archive levels

  type t_used is table of pls_integer index by varchar2(32767);
  type t_attrs is table of varchar2(32767) index by varchar2(1000);

  -- Indexing state, reset by store().
  g_used  t_used;
  g_files pls_integer;
  g_bytes number;

  -- Normalizer output buffer.
  g_out clob;
  g_buf varchar2(32767);

  procedure fail(p_msg varchar2) is
  begin
    raise_application_error(ocd_sec.e_invalid, p_msg);
  end;

  --------------------------------------------------------------------------------------------------
  -- Normalization
  --------------------------------------------------------------------------------------------------
  procedure out_open is
  begin
    dbms_lob.createtemporary(g_out, true);
    g_buf := null;
  end;

  procedure flush is
  begin
    if g_buf is not null then
      dbms_lob.writeappend(g_out, length(g_buf), g_buf);
      g_buf := null;
    end if;
  end;

  procedure put(p_text varchar2) is
  begin
    if p_text is null then return; end if;
    if nvl(lengthb(g_buf), 0) + lengthb(p_text) > 32000 then flush; end if;
    if lengthb(p_text) > 32000 then
      dbms_lob.writeappend(g_out, length(p_text), p_text);
    else
      g_buf := g_buf || p_text;
    end if;
  end;

  procedure put_line(p_text varchar2) is
  begin
    put(p_text);
    put(chr(10));
  end;

  function local_name(p_name varchar2) return varchar2 is
  begin
    return lower(substr(p_name, instr(p_name, ':') + 1));
  end;

  function esc_xml(p_text varchar2, p_attr boolean default false) return varchar2 is
    l varchar2(32767) := replace(replace(replace(p_text, '&', '&amp;'), '<', '&lt;'), '>', '&gt;');
  begin
    if p_attr then
      l := replace(replace(replace(l, '"', '&quot;'), chr(10), '&#10;'), chr(9), '&#9;');
    end if;
    return l;
  end;

  -- Removal of "audit" data is deliberately limited to the files where it is export noise,
  -- so that a mapping or schema with a field called e.g. createdDate is never hidden.
  function noise_attribute(p_file varchar2, p_name varchar2) return boolean is
  begin
    if p_file in ('MAPPING', 'CONTRACT') then
      return p_name = 'xml:id';
    end if;
    return p_name = 'xml:id'
        or local_name(p_name) in ('timestamp', 'lastupdated', 'lastupdatedby', 'lastupdateddate', 'lastmodified',
                                  'lastmodifieddate', 'createddate', 'createdby', 'modifieddate');
  end;

  function noise_element(p_file varchar2, p_name varchar2) return boolean is
  begin
    return p_file = 'CONNECTION' and local_name(p_name) in ('securedauditinfo', 'auditinfo', 'lockinfo');
  end;

  function child_value(p_node dbms_xmldom.domnode, p_local varchar2) return varchar2 is
    l_child dbms_xmldom.domnode := dbms_xmldom.getfirstchild(p_node);
  begin
    while not dbms_xmldom.isnull(l_child) loop
      if dbms_xmldom.getnodetype(l_child) = dbms_xmldom.element_node
         and local_name(dbms_xmldom.getnodename(l_child)) = p_local then
        return dbms_xmldom.getnodevalue(dbms_xmldom.getfirstchild(l_child));
      end if;
      l_child := dbms_xmldom.getnextsibling(l_child);
    end loop;
    return null;
  end;

  procedure write_element(p_node dbms_xmldom.domnode, p_depth pls_integer, p_file varchar2,
                          p_hide_value boolean default false) is
    l_name  varchar2(1000) := dbms_xmldom.getnodename(p_node);
    l_pad   varchar2(400) := rpad(' ', least(p_depth, 100) * 2);
    l_map   dbms_xmldom.domnamednodemap;
    l_attr  dbms_xmldom.domnode;
    l_attrs t_attrs;
    l_key   varchar2(1000);
    l_line  varchar2(32767);
    l_child dbms_xmldom.domnode;
    l_type  pls_integer;
    l_elems boolean := false;
    l_text  varchar2(32767);
    l_csf   boolean := false;
    l_keep  boolean := local_name(l_name) = 'text' and p_file = 'MAPPING';  -- xsl:text is significant
  begin
    if noise_element(p_file, l_name) then return; end if;

    l_map := dbms_xmldom.getattributes(p_node);
    for i in 0 .. dbms_xmldom.getlength(l_map) - 1 loop
      l_attr := dbms_xmldom.item(l_map, i);
      l_key := dbms_xmldom.getnodename(l_attr);
      if not noise_attribute(p_file, l_key) then
        l_attrs(l_key) := dbms_xmldom.getnodevalue(l_attr);
      end if;
    end loop;

    l_line := '<' || l_name;
    l_key := l_attrs.first;
    while l_key is not null loop
      l_line := l_line || ' ' || l_key || '="' || esc_xml(l_attrs(l_key), true) || '"';
      l_key := l_attrs.next(l_key);
    end loop;
    if length(l_line) > 120 and l_attrs.count > 1 then
      put(l_pad || '<' || l_name);
      l_key := l_attrs.first;
      while l_key is not null loop
        put(chr(10) || l_pad || '    ' || l_key || '="' || esc_xml(l_attrs(l_key), true) || '"');
        l_key := l_attrs.next(l_key);
      end loop;
      l_line := null;
    else
      l_line := l_pad || l_line;
    end if;

    -- A connection property holding the credential store key differs on every export.
    if p_file = 'CONNECTION' and local_name(l_name) = 'connectionproperty' then
      l_csf := lower(child_value(p_node, 'name')) = 'csfkey';
    end if;

    l_child := dbms_xmldom.getfirstchild(p_node);
    while not dbms_xmldom.isnull(l_child) loop
      l_type := dbms_xmldom.getnodetype(l_child);
      if l_type = dbms_xmldom.element_node then
        l_elems := true;
      elsif l_type in (dbms_xmldom.text_node, dbms_xmldom.cdata_section_node) then
        l_text := l_text || dbms_xmldom.getnodevalue(l_child);
      end if;
      l_child := dbms_xmldom.getnextsibling(l_child);
    end loop;
    if not l_keep then
      l_text := trim(both chr(10) from trim(l_text));
      if translate(l_text, 'x' || chr(9) || chr(10) || chr(13) || ' ', 'x') is null then l_text := null; end if;
    end if;
    if p_hide_value and local_name(l_name) = 'value' then l_text := '{key}'; end if;
    if p_file = 'STATE' and l_text like 'file:/%' then l_text := 'file:{temp}'; end if;

    if not l_elems then
      if l_text is null then
        put_line(l_line || '/>');
      else
        put_line(l_line || '>' || esc_xml(l_text) || '</' || l_name || '>');
      end if;
      return;
    end if;

    put_line(l_line || '>');
    l_child := dbms_xmldom.getfirstchild(p_node);
    while not dbms_xmldom.isnull(l_child) loop
      l_type := dbms_xmldom.getnodetype(l_child);
      if l_type = dbms_xmldom.element_node then
        write_element(l_child, p_depth + 1, p_file, l_csf);
      elsif l_type in (dbms_xmldom.text_node, dbms_xmldom.cdata_section_node) then
        l_text := trim(both chr(10) from trim(dbms_xmldom.getnodevalue(l_child)));
        if translate(l_text, 'x' || chr(9) || chr(10) || chr(13) || ' ', 'x') is not null then
          put_line(l_pad || '  ' || esc_xml(l_text));
        end if;
      end if;
      l_child := dbms_xmldom.getnextsibling(l_child);
    end loop;
    put_line(l_pad || '</' || l_name || '>');
  end;

  function normalize_xml(p_content clob, p_file varchar2) return clob is
    l_doc  dbms_xmldom.domdocument;
    l_root dbms_xmldom.domnode;
  begin
    l_doc := dbms_xmldom.newdomdocument(xmltype(p_content));
    l_root := dbms_xmldom.makenode(dbms_xmldom.getdocumentelement(l_doc));
    out_open;
    write_element(l_root, 0, p_file);
    flush;
    dbms_xmldom.freedocument(l_doc);
    return g_out;
  end;

  procedure write_json(p_value json_element_t, p_depth pls_integer, p_prefix varchar2, p_suffix varchar2) is
    l_pad  varchar2(400) := rpad(' ', least(p_depth, 100) * 2);
    l_obj  json_object_t;
    l_arr  json_array_t;
    l_keys json_key_list;
    l_sort t_attrs;
    l_key  varchar2(1000);
    l_next varchar2(1000);
  begin
    if p_value.is_object then
      l_obj := treat(p_value as json_object_t);
      l_keys := l_obj.get_keys;
      if l_keys is not null then
        for i in 1 .. l_keys.count loop
          if lower(l_keys(i)) not in ('lastupdated', 'lastupdatedby', 'lastupdateddate', 'createddate', 'created',
                                      'createdby', 'updated', 'lastmodified', 'timestamp', 'lockedby', 'lockeddate',
                                      'links') then
            l_sort(l_keys(i)) := null;
          end if;
        end loop;
      end if;
      put_line(l_pad || p_prefix || '{');
      l_key := l_sort.first;
      while l_key is not null loop
        l_next := l_sort.next(l_key);
        write_json(l_obj.get(l_key), p_depth + 1, '"' || l_key || '": ',
                   case when l_next is not null then ',' end);
        l_key := l_next;
      end loop;
      put_line(l_pad || '}' || p_suffix);
    elsif p_value.is_array then
      l_arr := treat(p_value as json_array_t);
      put_line(l_pad || p_prefix || '[');
      for i in 0 .. l_arr.get_size - 1 loop
        write_json(l_arr.get(i), p_depth + 1, null, case when i < l_arr.get_size - 1 then ',' end);
      end loop;
      put_line(l_pad || ']' || p_suffix);
    else
      put_line(l_pad || p_prefix || p_value.to_string || p_suffix);
    end if;
  end;

  -- Splits a CLOB into lines. CR is removed.
  procedure split_lines(p_content clob, p_lines in out nocopy apex_t_clob) is
    l_len  pls_integer := nvl(dbms_lob.getlength(p_content), 0);
    l_pos  pls_integer := 1;
    l_end  pls_integer;
    l_line clob;
  begin
    p_lines := apex_t_clob();
    while l_pos <= l_len loop
      l_end := dbms_lob.instr(p_content, chr(10), l_pos);
      if l_end = 0 then l_end := l_len + 1; end if;
      p_lines.extend;
      if l_end - l_pos > 0 then
        dbms_lob.createtemporary(l_line, true);
        dbms_lob.copy(l_line, p_content, l_end - l_pos, 1, l_pos);
        p_lines(p_lines.count) := replace(l_line, chr(13));
      end if;
      l_pos := l_end + 1;
    end loop;
  end;

  -- Java .properties written by OIC: comment timestamps and volatile keys are noise, key order is random.
  function normalize_properties(p_content clob, p_project_attributes boolean) return clob is
    l_lines apex_t_clob;
    l_line  varchar2(32767);
    l_sort  t_attrs;
    l_key   varchar2(1000);
    l_n     pls_integer := 0;
  begin
    split_lines(p_content, l_lines);
    out_open;
    for i in 1 .. l_lines.count loop
      l_line := rtrim(dbms_lob.substr(l_lines(i), 8000, 1));
      if l_line like '#%' then
        continue;
      end if;
      if not p_project_attributes then
        put_line(l_line);
      elsif l_line is not null and not regexp_like(l_line,
              '^(mod|validity|version|lastUpdatedICSVersion|originalICSVersion|project_persisted_state|project_transient_state)=') then
        l_n := l_n + 1;
        l_sort(substr(l_line, 1, 900) || chr(1) || to_char(l_n, 'fm000000')) := l_line;
      end if;
    end loop;
    l_key := l_sort.first;
    while l_key is not null loop
      put_line(l_sort(l_key));
      l_key := l_sort.next(l_key);
    end loop;
    flush;
    return g_out;
  end;

  -- Lookup CSV: row order has no meaning, so data rows are sorted below the header line(s).
  function normalize_csv(p_content clob) return clob is
    l_lines  apex_t_clob;
    l_line   varchar2(32767);
    l_sort   t_attrs;
    l_key    varchar2(1000);
    l_n      pls_integer := 0;
    l_header pls_integer := 1;
    l_data   boolean := true;
  begin
    split_lines(p_content, l_lines);
    if l_lines.count > 0 and upper(dbms_lob.substr(l_lines(1), 3, 1)) = 'DVM' then l_header := 2; end if;
    -- A quoted value spanning lines makes sorting unsafe.
    for i in 1 .. l_lines.count loop
      l_line := dbms_lob.substr(l_lines(i), 8000, 1);
      if mod(nvl(length(l_line), 0) - nvl(length(replace(l_line, '"')), 0), 2) = 1 then l_data := false; end if;
    end loop;
    out_open;
    for i in 1 .. l_lines.count loop
      l_line := dbms_lob.substr(l_lines(i), 8000, 1);
      if i <= l_header or not l_data then
        put_line(l_line);
      elsif l_line is not null then
        l_n := l_n + 1;
        l_sort(substr(l_line, 1, 900) || chr(1) || to_char(l_n, 'fm000000')) := l_line;
      end if;
    end loop;
    l_key := l_sort.first;
    while l_key is not null loop
      put_line(l_sort(l_key));
      l_key := l_sort.next(l_key);
    end loop;
    flush;
    return g_out;
  end;

  function normalize_text(p_content clob) return clob is
    l_lines apex_t_clob;
  begin
    split_lines(p_content, l_lines);
    out_open;
    for i in 1 .. l_lines.count loop
      put_line(rtrim(dbms_lob.substr(l_lines(i), 8000, 1)));
    end loop;
    flush;
    return g_out;
  end;

  function normalize(p_path varchar2, p_content clob) return clob is
    l_path  varchar2(4000) := lower(p_path);
    l_ext   varchar2(100) := regexp_substr(lower(p_path), '[^./!]+$');
    l_head  varchar2(4000);
    l_in    clob := p_content;
    l_out   clob;
    l_file  varchar2(12) := 'OTHER';
  begin
    if p_content is null or dbms_lob.getlength(p_content) = 0 then return p_content; end if;
    if dbms_lob.substr(l_in, 1, 1) = unistr('\FEFF') then l_in := substr(l_in, 2); end if;
    l_head := ltrim(dbms_lob.substr(l_in, 1000, 1), ' ' || chr(9) || chr(10) || chr(13));

    if l_ext = 'properties' then
      return normalize_properties(l_in, l_path like '%ics\_project\_attributes.properties' escape '\');
    elsif l_ext = 'csv' then
      return normalize_csv(l_in);
    end if;

    if l_path like '%appinstances/%' then l_file := 'CONNECTION';
    elsif l_path like '%stateinfo.xml' then l_file := 'STATE';
    elsif l_ext in ('xsl', 'xslt') then l_file := 'MAPPING';
    elsif l_ext in ('xsd', 'wsdl', 'jca') then l_file := 'CONTRACT';
    elsif l_path like '%project.xml' then l_file := 'PROJECT';
    end if;

    begin
      if substr(l_head, 1, 1) = '<'
         -- DTDs are never processed (no entity expansion).
         and dbms_lob.instr(l_in, '<!DOCTYPE') = 0 and dbms_lob.instr(l_in, '<!ENTITY') = 0 then
        l_out := normalize_xml(l_in, l_file);
      elsif substr(l_head, 1, 1) in ('{', '[') then
        out_open;
        write_json(json_element_t.parse(l_in), 0, null, null);
        flush;
        l_out := g_out;
      end if;
    exception
      when others then l_out := null;   -- not well formed: compare as plain text
    end;
    if l_out is null then l_out := normalize_text(l_in); end if;

    -- Generated identifiers, only where they are never business data.
    if l_file in ('PROJECT', 'CONNECTION', 'STATE') then
      l_out := regexp_replace(l_out,
                 '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}|[0-9a-f]{32}', '{id}');
    end if;
    return l_out;
  end;

  --------------------------------------------------------------------------------------------------
  -- Indexing of the files inside a snapshot
  --------------------------------------------------------------------------------------------------
  function is_zip(p_content blob) return boolean is
  begin
    return dbms_lob.getlength(p_content) > 21 and rawtohex(dbms_lob.substr(p_content, 4, 1)) = '504B0304';
  end;

  function to_text(p_content blob) return clob is
    l_clob clob;
    l_dest integer := 1;
    l_src  integer := 1;
    l_lang integer := dbms_lob.default_lang_ctx;
    l_warn integer;
  begin
    dbms_lob.createtemporary(l_clob, true);
    if dbms_lob.getlength(p_content) > 0 then
      dbms_lob.converttoclob(l_clob, p_content, dbms_lob.lobmaxsize, l_dest, l_src,
                             nls_charset_id('AL32UTF8'), l_lang, l_warn);
    end if;
    return l_clob;
  end;

  function is_binary(p_path varchar2, p_content blob) return boolean is
    l_nul pls_integer;
  begin
    if regexp_like(p_path, '\.(jar|class|zip|iar|par|car|png|jpe?g|gif|ico|pdf|xlsx?|docx?|jks|p12|cer|der|gz)$', 'i') then
      return true;
    end if;
    if dbms_lob.getlength(p_content) = 0 then return false; end if;
    l_nul := dbms_lob.instr(p_content, hextoraw('00'), 1);
    return l_nul between 1 and 32000;
  end;

  -- Path used to pair files of two revisions: version folders (CODE_01.00.0000) do not count.
  -- Renumbered generated folders (processor_NN) are paired later, in ocd_diff, by content.
  function compare_path(p_path varchar2) return varchar2 is
    l_cmp  varchar2(4000) := substr(regexp_replace(p_path, '_\d{2}\.\d{2}\.\d{4}', ''), 1, 990);
    l_base varchar2(4000) := l_cmp;
    l_n    pls_integer := 1;
  begin
    while g_used.exists(l_cmp) loop
      l_n := l_n + 1;
      l_cmp := l_base || '~' || l_n;
    end loop;
    g_used(l_cmp) := 1;
    return l_cmp;
  end;

  procedure add_file(p_snapshot_id number, p_path varchar2, p_cmp_path varchar2, p_content blob) is
    l_path   varchar2(4000) := substr(p_path, 1, 1000);
    l_cmp    varchar2(4000) := compare_path(nvl(p_cmp_path, l_path));
    l_size   number := dbms_lob.getlength(p_content);
    l_sha    varchar2(64);
    l_norm   clob;
    l_nsha   varchar2(64);
    l_binary varchar2(1) := 'N';
  begin
    g_files := g_files + 1;
    if g_files > c_max_files then fail('The archive holds more than ' || c_max_files || ' files.'); end if;
    l_sha := case when l_size = 0 then ocd_sec.sha256_clob(null) else ocd_sec.sha256(p_content) end;
    if is_binary(l_path, p_content) then
      l_binary := 'Y';
      l_nsha := l_sha;
    else
      l_norm := normalize(l_path, to_text(p_content));
      l_nsha := ocd_sec.sha256_clob(l_norm);
    end if;
    insert into ocd_snapshot_files (snapshot_id, path, cmp_path, sha256, norm_sha256, is_binary, size_bytes,
                                    norm_content)
    values (p_snapshot_id, l_path, l_cmp, l_sha, l_nsha, l_binary, l_size, l_norm);
  end;

  procedure expand(p_snapshot_id number, p_zip blob, p_prefix varchar2, p_depth pls_integer) is
    l_dir     apex_zip.t_dir_entries;
    l_name    varchar2(32767);
    l_content blob;
  begin
    l_dir := apex_zip.get_dir_entries(p_zipped_blob => p_zip);
    l_name := l_dir.first;
    while l_name is not null loop
      g_bytes := g_bytes + l_dir(l_name).uncompressed_length;
      if g_bytes > c_max_expanded then fail('The archive is too large once uncompressed.'); end if;
      l_content := apex_zip.get_file_content(p_zipped_blob => p_zip, p_dir_entry => l_dir(l_name));
      if l_content is null then
        dbms_lob.createtemporary(l_content, true);
      end if;
      if p_depth < c_max_depth and is_zip(l_content)
         and regexp_like(l_name, '\.(iar|zip|car|par|jar)$', 'i') then
        expand(p_snapshot_id, l_content, p_prefix || l_name || '!/', p_depth + 1);
      else
        add_file(p_snapshot_id, p_prefix || l_name, null, l_content);
      end if;
      l_name := l_dir.next(l_name);
    end loop;
  end;

  function safe_file_name(p_name varchar2) return varchar2 is
  begin
    return substr(regexp_replace(regexp_substr(p_name, '[^/\\]+$'), '[[:cntrl:]"<>:*?|;]', '_'), 1, 250);
  end;

  function store(p_project_id number, p_artifact_type varchar2, p_identifier varchar2, p_oic_version varchar2,
                 p_source_env_id number, p_file_name varchar2, p_content blob, p_message varchar2,
                 p_dedupe boolean default true) return number is
    l_project number;
    l_version varchar2(30 char) := nvl(trim(p_oic_version), '-');
    l_file    varchar2(500 char) := nvl(safe_file_name(p_file_name), 'artifact');
    l_sha     varchar2(64);
    l_last    ocd_snapshots.content_sha256%type;
    l_last_id number;
    l_last_env number;
    l_rev     number;
    l_id      number;
  begin
    if p_identifier is null then fail('Identifier is required.'); end if;
    if nvl(p_artifact_type, '?') not in ('INTEGRATION', 'LOOKUP', 'LIBRARY', 'CONNECTION') then
      fail('Unknown artifact type.');
    end if;
    if p_content is null or dbms_lob.getlength(p_content) = 0 then fail('The file is empty.'); end if;
    l_sha := ocd_sec.sha256(p_content);

    -- Serializes revision numbering per project.
    select project_id into l_project from ocd_projects where project_id = p_project_id for update;

    begin
      select snapshot_id, content_sha256, revision_no, source_env_id into l_last_id, l_last, l_rev, l_last_env
        from ocd_snapshots
       where project_id = p_project_id and artifact_type = p_artifact_type and identifier = p_identifier
       order by revision_no desc
       fetch first 1 row only;
    exception
      when no_data_found then l_rev := 0;
    end;
    -- The same bytes read from another environment are a new version: the history needs the real origin.
    if p_dedupe and l_last = l_sha and nvl(l_last_env, -1) = nvl(p_source_env_id, -1) then return l_last_id; end if;

    insert into ocd_snapshots (project_id, artifact_type, identifier, oic_version, revision_no, source_env_id,
                               file_name, content, content_sha256, message, created_by)
    values (p_project_id, p_artifact_type, p_identifier, l_version, l_rev + 1, p_source_env_id,
            l_file, p_content, l_sha, substr(p_message, 1, 4000), ocd_sec.current_user_id)
    returning snapshot_id into l_id;

    g_used.delete;
    g_files := 0;
    g_bytes := 0;
    if is_zip(p_content) then
      expand(l_id, p_content, null, 1);
      if g_files = 0 then fail('The archive holds no files.'); end if;
    else
      -- Single file artifacts pair by identifier, whatever the uploaded file was called.
      add_file(l_id, l_file,
               p_identifier || case p_artifact_type when 'LOOKUP' then '.csv' when 'CONNECTION' then '.json' end,
               p_content);
    end if;
    return l_id;
  end;

  --------------------------------------------------------------------------------------------------
  -- Download, capture, upload
  --------------------------------------------------------------------------------------------------
  -- Connection metadata is stored for review: credential values never are.
  procedure strip_secrets(p_value json_element_t, p_secret boolean) is
    l_obj  json_object_t;
    l_arr  json_array_t;
    l_keys json_key_list;
  begin
    if p_value.is_object then
      l_obj := treat(p_value as json_object_t);
      if p_secret then l_obj.remove('propertyValue'); end if;
      l_keys := l_obj.get_keys;
      if l_keys is null then return; end if;
      for i in 1 .. l_keys.count loop
        if regexp_like(l_keys(i), 'password|secret|privatekey|passphrase', 'i') then
          l_obj.remove(l_keys(i));
        else
          strip_secrets(l_obj.get(l_keys(i)), p_secret or lower(l_keys(i)) = 'securityproperties');
        end if;
      end loop;
    elsif p_value.is_array then
      l_arr := treat(p_value as json_array_t);
      for i in 0 .. l_arr.get_size - 1 loop
        strip_secrets(l_arr.get(i), p_secret);
      end loop;
    end if;
  end;

  function to_utf8(p_text clob) return blob is
    l_blob blob;
    l_dest integer := 1;
    l_src  integer := 1;
    l_lang integer := dbms_lob.default_lang_ctx;
    l_warn integer;
  begin
    dbms_lob.createtemporary(l_blob, true);
    dbms_lob.converttoblob(l_blob, p_text, dbms_lob.lobmaxsize, l_dest, l_src,
                           nls_charset_id('AL32UTF8'), l_lang, l_warn);
    return l_blob;
  end;

  -- The artifact must be in the scope of the project: linked environment and same OIC project
  -- (or, for loose integrations, the identifier prefix).
  function scoped_artifact(p_project_id number, p_artifact_id number) return ocd_artifacts%rowtype is
    l_a ocd_artifacts%rowtype;
  begin
    select a.* into l_a
      from ocd_artifacts a
      join ocd_project_environments pe on pe.env_id = a.env_id and pe.project_id = p_project_id
      join ocd_projects p on p.project_id = pe.project_id
     where a.artifact_id = p_artifact_id
       and nvl(a.oic_project_code, '-') = nvl(p.oic_project_code, '-')
       and (p.oic_project_code is not null or p.name_filter is null or a.artifact_type <> 'INTEGRATION'
            or instr(upper(a.identifier), upper(p.name_filter)) = 1);
    return l_a;
  exception
    when no_data_found then
      raise_application_error(ocd_sec.e_not_authorized, 'This artifact does not belong to the project.');
  end;

  function download_artifact(p_project_id number, p_artifact_id number, p_file_name out varchar2) return blob is
    l_a      ocd_artifacts%rowtype;
    l_prefix varchar2(1000);
    l_id     varchar2(1000);
    l_json   json_element_t;
  begin
    ocd_sec.assert_role(p_project_id, c_members);
    l_a := scoped_artifact(p_project_id, p_artifact_id);
    if l_a.oic_project_code is not null then
      l_prefix := '/projects/' || ocd_oic.url_encode(l_a.oic_project_code);
    end if;
    l_id := case when l_a.artifact_type in ('INTEGRATION', 'LIBRARY') and l_a.oic_version <> '-'
                 then l_a.identifier || '|' || l_a.oic_version else l_a.identifier end;
    p_file_name := safe_file_name(replace(
                     l_a.identifier || case when l_a.oic_version <> '-' then '_' || l_a.oic_version end, '/', '_')
                   || case l_a.artifact_type
                        when 'INTEGRATION' then '.iar' when 'LOOKUP' then '.csv'
                        when 'LIBRARY' then '.jar' else '.json' end);
    ocd_sec.audit('DOWNLOAD', p_project_id, l_a.env_id, l_a.artifact_type || ' ' || l_id);

    if l_a.artifact_type = 'CONNECTION' then
      l_json := json_element_t.parse(
                  ocd_oic.get_json(l_a.env_id, l_prefix || '/connections/' || ocd_oic.url_encode(l_id)));
      strip_secrets(l_json, false);
      return to_utf8(l_json.to_clob);
    end if;
    return ocd_oic.get_blob(l_a.env_id,
             l_prefix || case l_a.artifact_type
                           when 'INTEGRATION' then '/integrations/'
                           when 'LOOKUP' then '/lookups/'
                           else '/libraries/' end
             || ocd_oic.url_encode(l_id) || '/archive');
  end;

  function capture(p_project_id number, p_artifact_id number, p_message varchar2) return number is
    l_a    ocd_artifacts%rowtype;
    l_file varchar2(500);
    l_blob blob;
    l_id   number;
  begin
    ocd_sec.assert_role(p_project_id, c_writers);
    l_a := scoped_artifact(p_project_id, p_artifact_id);
    l_blob := download_artifact(p_project_id, p_artifact_id, l_file);
    l_id := store(p_project_id, l_a.artifact_type, l_a.identifier, l_a.oic_version, l_a.env_id, l_file, l_blob,
                  p_message);
    ocd_sec.audit('CAPTURE', p_project_id, l_a.env_id, 'snapshot_id=' || l_id);
    return l_id;
  end;

  function upload(p_project_id number, p_artifact_type varchar2, p_identifier varchar2, p_oic_version varchar2,
                  p_file_name varchar2, p_content blob, p_message varchar2) return number is
    l_identifier varchar2(400 char) := trim(p_identifier);
    l_version    varchar2(30 char) := nvl(trim(p_oic_version), '-');
    l_id         number;
    l_code       varchar2(400);
    l_ver        varchar2(100);
  begin
    ocd_sec.assert_role(p_project_id, c_writers);
    if p_content is null then fail('Choose a file to upload.'); end if;
    if dbms_lob.getlength(p_content) > c_max_upload then fail('The file is larger than 50 MB.'); end if;
    if p_artifact_type = 'INTEGRATION' and not is_zip(p_content) then
      fail('An integration must be an .iar (ZIP) file.');
    end if;
    savepoint ocd_upload;
    l_id := store(p_project_id, p_artifact_type, l_identifier, l_version, null, p_file_name, p_content, p_message);

    -- The label must match the archive, otherwise a review would approve one thing and deploy another.
    if p_artifact_type = 'INTEGRATION' then
      for f in (select norm_content from ocd_snapshot_files
                 where snapshot_id = l_id and path like '%PROJECT-INF/project.xml') loop
        l_code := regexp_substr(f.norm_content, '<projectCode>([^<]*)</projectCode>', 1, 1, null, 1);
        l_ver := regexp_substr(f.norm_content, '<projectVersion>([^<]*)</projectVersion>', 1, 1, null, 1);
        if l_code is not null and l_code <> l_identifier then
          rollback to ocd_upload;
          fail('The archive contains integration ' || l_code || ', not ' || l_identifier || '.');
        end if;
        if l_ver is not null and l_version not in ('-', l_ver) then
          rollback to ocd_upload;
          fail('The archive contains version ' || l_ver || ', not ' || l_version || '.');
        end if;
        if l_ver is not null and l_version = '-' then
          update ocd_snapshots set oic_version = l_ver where snapshot_id = l_id and oic_version = '-';
        end if;
      end loop;
    end if;
    ocd_sec.audit('UPLOAD', p_project_id, p_detail => p_artifact_type || ' ' || l_identifier || ' snapshot_id=' || l_id);
    return l_id;
  end;
end ocd_snapshot;
/
