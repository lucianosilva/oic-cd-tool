create or replace package body ocd_diff as
  c_members   constant varchar2(100) := 'PROJECT_ADMIN:DEVELOPER:REVIEWER:RELEASE_MANAGER:VIEWER';
  c_max_d     constant pls_integer := 1500;    -- beyond this edit distance a block is shown as replaced
  c_chunk     constant pls_integer := 1000;    -- characters; longer lines are wrapped
  c_max_rows  constant pls_integer := 6000;    -- HTML rows per file

  type t_text is table of varchar2(4000 byte) index by pls_integer;
  type t_int is table of pls_integer index by pls_integer;
  type t_dict is table of pls_integer index by varchar2(4000);
  type t_map is table of varchar2(4000) index by varchar2(1100);

  -- A file of one version while pairing.
  type t_entry is record (path varchar2(1000), cmp varchar2(1000), gen varchar2(1100), sha varchar2(64),
                          norm varchar2(64), bin varchar2(1), mate pls_integer);
  type t_entries is table of t_entry index by pls_integer;

  -- Model of one version: key "CATEGORY<tab>name" -> detail; "owners" names the generated folders.
  type t_model is record (items t_map, owners t_map);

  procedure fail(p_msg varchar2) is
  begin
    raise_application_error(ocd_sec.e_invalid, p_msg);
  end;

  -- Member role on the head's project; the base must belong to the same project.
  procedure authorize(p_base_id number, p_head_id number) is
    l_project number;
    l_base    number;
  begin
    begin
      select project_id into l_project from ocd_snapshots where snapshot_id = p_head_id;
    exception
      when no_data_found then
        raise_application_error(ocd_sec.e_not_authorized, 'Version not found.');
    end;
    ocd_sec.assert_role(l_project, c_members);
    if p_base_id is not null then
      select count(*) into l_base from ocd_snapshots where snapshot_id = p_base_id and project_id = l_project;
      if l_base = 0 then
        raise_application_error(ocd_sec.e_not_authorized, 'Both versions must belong to the same project.');
      end if;
    end if;
  end;

  --------------------------------------------------------------------------------------------------
  -- File pairing
  --------------------------------------------------------------------------------------------------

  function generic_path(p_cmp varchar2) return varchar2 is
  begin
    return regexp_replace(
             regexp_replace(p_cmp,
               '(processor|application|outbound|inbound|resourcegroup|resource|output|input|messagecontext)_\d+',
               '\1_#'),
             '_[0-9a-f]{32}', '_#');
  end;

  procedure load(p_snapshot_id number, p_list in out nocopy t_entries) is
  begin
    for r in (select path, cmp_path, sha256, norm_sha256, is_binary from ocd_snapshot_files
               where snapshot_id = p_snapshot_id order by cmp_path) loop
      declare
        i pls_integer := p_list.count + 1;
      begin
        p_list(i).path := r.path;
        p_list(i).cmp := r.cmp_path;
        p_list(i).gen := generic_path(r.cmp_path);
        p_list(i).sha := r.sha256;
        p_list(i).norm := r.norm_sha256;
        p_list(i).bin := r.is_binary;
      end;
    end loop;
  end;

  -- One pass: pairs still unmatched entries that agree on the pass key.
  procedure match(p_base in out nocopy t_entries, p_head in out nocopy t_entries, p_pass pls_integer) is
    type t_queue is table of t_int index by varchar2(2000);
    l_queue t_queue;
    l_count t_dict;
    l_key   varchar2(2000);

    function key_of(e t_entry) return varchar2 is
    begin
      return case p_pass
               when 1 then e.cmp || '|' || e.norm
               when 2 then e.gen || '|' || e.norm
               when 3 then e.cmp
               else e.gen
             end;
    end;
  begin
    for i in 1 .. p_base.count loop
      if p_base(i).mate is null then
        l_key := key_of(p_base(i));
        if not l_queue.exists(l_key) then
          l_queue(l_key)(1) := i;
        else
          l_queue(l_key)(l_queue(l_key).count + 1) := i;
        end if;
      end if;
    end loop;
    if p_pass = 4 then
      -- Only pair by shape when there is exactly one candidate on each side.
      for j in 1 .. p_head.count loop
        if p_head(j).mate is null then
          l_key := key_of(p_head(j));
          l_count(l_key) := case when l_count.exists(l_key) then l_count(l_key) else 0 end + 1;
        end if;
      end loop;
    end if;
    for j in 1 .. p_head.count loop
      continue when p_head(j).mate is not null;
      l_key := key_of(p_head(j));
      continue when not l_queue.exists(l_key);
      continue when l_queue(l_key).count = 0;
      continue when p_pass = 4 and (l_queue(l_key).count <> 1 or l_count(l_key) <> 1);
      declare
        k pls_integer := l_queue(l_key).first;
        i pls_integer := l_queue(l_key)(k);
      begin
        l_queue(l_key).delete(k);
        p_head(j).mate := i;
        p_base(i).mate := j;
      end;
    end loop;
  end;

  function pair_files(p_base_id number, p_head_id number) return t_files is
    l_base t_entries;
    l_head t_entries;
    l_out  t_files := t_files();
    l_used t_dict;
    l_f    t_file;

    procedure add(p_cmp varchar2, p_type varchar2, p_base_path varchar2, p_head_path varchar2, p_bin varchar2) is
    begin
      l_f.cmp_path := p_cmp;
      while l_used.exists(l_f.cmp_path) loop
        l_f.cmp_path := l_f.cmp_path || ' (previous)';
      end loop;
      l_used(l_f.cmp_path) := 1;
      l_f.change_type := p_type;
      l_f.base_path := p_base_path;
      l_f.head_path := p_head_path;
      l_f.is_binary := p_bin;
      l_out.extend;
      l_out(l_out.count) := l_f;
    end;
  begin
    if p_base_id is not null then load(p_base_id, l_base); end if;
    load(p_head_id, l_head);
    for p in 1 .. 4 loop
      match(l_base, l_head, p);
    end loop;
    for j in 1 .. l_head.count loop
      if l_head(j).mate is null then
        add(l_head(j).cmp, 'ADDED', null, l_head(j).path, l_head(j).bin);
      else
        declare
          b t_entry := l_base(l_head(j).mate);
        begin
          add(l_head(j).cmp,
              case when b.sha = l_head(j).sha then 'UNCHANGED'
                   when b.norm = l_head(j).norm then 'NOISE_ONLY'
                   else 'MODIFIED' end,
              b.path, l_head(j).path, case when 'Y' in (b.bin, l_head(j).bin) then 'Y' else 'N' end);
        end;
      end if;
    end loop;
    for i in 1 .. l_base.count loop
      if l_base(i).mate is null then
        add(l_base(i).cmp, 'REMOVED', l_base(i).path, null, l_base(i).bin);
      end if;
    end loop;
    return l_out;
  end;

  function files(p_base_id number, p_head_id number) return t_files pipelined is
    l t_files;
  begin
    authorize(p_base_id, p_head_id);
    l := pair_files(p_base_id, p_head_id);
    for i in 1 .. l.count loop
      pipe row (l(i));
    end loop;
    return;
  end;

  --------------------------------------------------------------------------------------------------
  -- Line diff (Myers), with common prefix/suffix and lines unique to one side removed first
  --------------------------------------------------------------------------------------------------
  procedure split_lines(p_content clob, p_lines in out nocopy t_text) is
    l_len pls_integer := nvl(dbms_lob.getlength(p_content), 0);
    l_pos pls_integer := 1;
    l_end pls_integer;
  begin
    while l_pos <= l_len loop
      l_end := dbms_lob.instr(p_content, chr(10), l_pos);
      if l_end = 0 then l_end := l_len + 1; end if;
      if l_end = l_pos then
        p_lines(p_lines.count + 1) := null;
      else
        while l_pos < l_end loop
          p_lines(p_lines.count + 1) := dbms_lob.substr(p_content, least(c_chunk, l_end - l_pos), l_pos);
          l_pos := l_pos + least(c_chunk, l_end - l_pos);
        end loop;
      end if;
      l_pos := l_end + 1;
    end loop;
  end;

  -- Sets p_mate(i) = j for the lines of a common subsequence of a(1..n) and b(1..m).
  -- ai / bi translate positions back to line numbers.
  procedure myers(a t_int, ai t_int, b t_int, bi t_int, p_mate in out nocopy t_int) is
    n       pls_integer := a.count;
    m       pls_integer := b.count;
    l_v     t_int;
    l_trace t_int;          -- x reached on diagonal k after d edits, at d*(d+1)/2 + (d+k)/2
    x       pls_integer;
    y       pls_integer;
    k       pls_integer;
    l_prev  pls_integer;
    l_px    pls_integer;
    l_start pls_integer;
    l_found pls_integer;

    function at_(p_d pls_integer, p_k pls_integer) return pls_integer is
    begin
      return l_trace(p_d * (p_d + 1) / 2 + (p_d + p_k) / 2);
    end;
  begin
    if n = 0 or m = 0 then return; end if;
    l_v(1) := 0;
    <<search>>
    for d in 0 .. least(n + m, c_max_d) loop
      k := -d;
      while k <= d loop
        if k = -d or (k <> d and l_v(k - 1) < l_v(k + 1)) then
          x := l_v(k + 1);
        else
          x := l_v(k - 1) + 1;
        end if;
        y := x - k;
        while x < n and y >= 0 and y < m loop
          exit when a(x + 1) <> b(y + 1);
          x := x + 1;
          y := y + 1;
        end loop;
        l_v(k) := x;
        l_trace(d * (d + 1) / 2 + (d + k) / 2) := x;
        if x = n and y = m then
          l_found := d;
          exit search;
        end if;
        k := k + 2;
      end loop;
    end loop;
    if l_found is null then return; end if;   -- too different: everything stays deleted/added

    -- Walk back: each step is one edit (from diagonal l_prev) followed by a run of equal lines.
    for d in reverse 1 .. l_found loop
      k := x - y;
      if k = -d then
        l_prev := k + 1;
      elsif k = d then
        l_prev := k - 1;
      elsif at_(d - 1, k - 1) < at_(d - 1, k + 1) then
        l_prev := k + 1;
      else
        l_prev := k - 1;
      end if;
      l_px := at_(d - 1, l_prev);
      l_start := case when l_prev = k + 1 then l_px else l_px + 1 end;
      while x > l_start loop
        p_mate(ai(x)) := bi(x - k);
        x := x - 1;
      end loop;
      x := l_px;
      y := l_px - l_prev;
    end loop;
    while x > 0 and y > 0 loop
      p_mate(ai(x)) := bi(y);
      x := x - 1;
      y := y - 1;
    end loop;
  end;

  function compare_lines(p_base clob, p_head clob) return t_lines is
    l_a     t_text;
    l_b     t_text;
    l_dict  t_dict;
    l_in_a  t_int;
    l_in_b  t_int;
    l_ida   t_int;
    l_idb   t_int;
    l_ra    t_int;
    l_rai   t_int;
    l_rb    t_int;
    l_rbi   t_int;
    l_mate  t_int;
    l_out   t_lines := t_lines();
    n       pls_integer;
    m       pls_integer;
    l_pre   pls_integer := 0;
    l_suf   pls_integer := 0;
    j       pls_integer := 1;

    function id_of(p_line varchar2) return pls_integer is
      l_key varchar2(4000) := nvl(p_line, chr(1));
    begin
      if not l_dict.exists(l_key) then l_dict(l_key) := l_dict.count + 1; end if;
      return l_dict(l_key);
    end;

    procedure add(p_kind varchar2, p_base_line number, p_head_line number, p_text varchar2) is
    begin
      l_out.extend;
      l_out(l_out.count).seq := l_out.count;
      l_out(l_out.count).kind := p_kind;
      l_out(l_out.count).base_line := p_base_line;
      l_out(l_out.count).head_line := p_head_line;
      l_out(l_out.count).text := p_text;
    end;
  begin
    split_lines(p_base, l_a);
    split_lines(p_head, l_b);
    n := l_a.count;
    m := l_b.count;
    for i in 1 .. n loop l_ida(i) := id_of(l_a(i)); end loop;
    for i in 1 .. m loop l_idb(i) := id_of(l_b(i)); end loop;

    while l_pre < n and l_pre < m loop
      exit when l_ida(l_pre + 1) <> l_idb(l_pre + 1);
      l_pre := l_pre + 1;
      l_mate(l_pre) := l_pre;
    end loop;
    while l_suf < n - l_pre and l_suf < m - l_pre loop
      exit when l_ida(n - l_suf) <> l_idb(m - l_suf);
      l_mate(n - l_suf) := m - l_suf;
      l_suf := l_suf + 1;
    end loop;

    for i in l_pre + 1 .. n - l_suf loop l_in_a(l_ida(i)) := 1; end loop;
    for i in l_pre + 1 .. m - l_suf loop l_in_b(l_idb(i)) := 1; end loop;
    for i in l_pre + 1 .. n - l_suf loop
      if l_in_b.exists(l_ida(i)) then
        l_ra(l_ra.count + 1) := l_ida(i);
        l_rai(l_rai.count + 1) := i;
      end if;
    end loop;
    for i in l_pre + 1 .. m - l_suf loop
      if l_in_a.exists(l_idb(i)) then
        l_rb(l_rb.count + 1) := l_idb(i);
        l_rbi(l_rbi.count + 1) := i;
      end if;
    end loop;
    myers(l_ra, l_rai, l_rb, l_rbi, l_mate);

    for i in 1 .. n loop
      if l_mate.exists(i) then
        while j < l_mate(i) loop
          add('ADD', null, j, l_b(j));
          j := j + 1;
        end loop;
        add('SAME', i, j, l_a(i));
        j := j + 1;
      else
        add('DEL', i, null, l_a(i));
      end if;
    end loop;
    while j <= m loop
      add('ADD', null, j, l_b(j));
      j := j + 1;
    end loop;
    return l_out;
  end;

  function content_of(p_snapshot_id number, p_path varchar2) return clob is
    l clob;
  begin
    if p_path is null then return null; end if;
    select norm_content into l from ocd_snapshot_files where snapshot_id = p_snapshot_id and path = p_path;
    return l;
  end;

  function find_file(p_base_id number, p_head_id number, p_cmp_path varchar2) return t_file is
    l t_files := pair_files(p_base_id, p_head_id);
  begin
    for i in 1 .. l.count loop
      if l(i).cmp_path = p_cmp_path then return l(i); end if;
    end loop;
    fail('File not found in these versions.');
  end;

  function file_lines(p_base_id number, p_head_id number, p_file t_file) return t_lines is
  begin
    if p_file.is_binary = 'Y' then return t_lines(); end if;
    return compare_lines(content_of(p_base_id, p_file.base_path), content_of(p_head_id, p_file.head_path));
  end;

  function lines(p_base_id number, p_head_id number, p_cmp_path varchar2) return t_lines pipelined is
    l t_lines;
  begin
    authorize(p_base_id, p_head_id);
    l := file_lines(p_base_id, p_head_id, find_file(p_base_id, p_head_id, p_cmp_path));
    for i in 1 .. l.count loop
      pipe row (l(i));
    end loop;
    return;
  end;

  function html(p_base_id number, p_head_id number, p_cmp_path varchar2, p_context number default 3) return clob is
    l_file    t_file;
    l         t_lines;
    l_show    t_int;
    l_context pls_integer := greatest(nvl(p_context, 3), 0);
    l_out     clob;
    l_buf     varchar2(32767);
    l_rows    pls_integer := 0;
    l_skipped pls_integer := 0;

    procedure put(p varchar2) is
    begin
      if nvl(lengthb(l_buf), 0) + nvl(lengthb(p), 0) > 32000 then
        dbms_lob.writeappend(l_out, length(l_buf), l_buf);
        l_buf := null;
      end if;
      l_buf := l_buf || p;
    end;

    procedure gap(p_text varchar2) is
    begin
      put('<tr class="gap"><td colspan="4">' || apex_escape.html(p_text) || '</td></tr>' || chr(10));
    end;

    procedure row_(r t_line) is
      l_text varchar2(32767) := apex_escape.html(r.text);
    begin
      put('<tr class="' || lower(r.kind) || '"><td class="ocd-ln">' || r.base_line || '</td><td class="ocd-code">');
      if r.kind <> 'ADD' then put(l_text); end if;
      put('</td><td class="ocd-ln">' || r.head_line || '</td><td class="ocd-code">');
      if r.kind <> 'DEL' then put(l_text); end if;
      put('</td></tr>' || chr(10));
    end;
  begin
    authorize(p_base_id, p_head_id);
    l_file := find_file(p_base_id, p_head_id, p_cmp_path);
    l := file_lines(p_base_id, p_head_id, l_file);
    for i in 1 .. l.count loop
      if l(i).kind <> 'SAME' then
        for k in greatest(i - l_context, 1) .. least(i + l_context, l.count) loop
          l_show(k) := 1;
        end loop;
      end if;
    end loop;

    dbms_lob.createtemporary(l_out, true);
    put('<table class="ocd-diff"><thead><tr><th>#</th><th>Base</th><th>#</th><th>Head</th></tr></thead><tbody>'
        || chr(10));
    if l_file.is_binary = 'Y' then
      gap('Binary file: ' || lower(l_file.change_type) || '.');
    elsif l_show.count = 0 then
      gap(case when l_file.change_type = 'NOISE_ONLY' then 'Only export noise changed (timestamps, ids, formatting).'
               else 'No differences.' end);
    else
      for i in 1 .. l.count loop
        if l_show.exists(i) then
          if l_skipped > 0 then
            gap(l_skipped || ' unchanged line(s)');
            l_skipped := 0;
          end if;
          row_(l(i));
          l_rows := l_rows + 1;
          if l_rows >= c_max_rows and i < l.count then
            gap('Output truncated: download both versions to compare the rest.');
            l_skipped := 0;
            exit;
          end if;
        else
          l_skipped := l_skipped + 1;
        end if;
      end loop;
      if l_skipped > 0 then gap(l_skipped || ' unchanged line(s)'); end if;
    end if;
    put('</tbody></table>');
    dbms_lob.writeappend(l_out, length(l_buf), l_buf);
    return l_out;
  end;

  --------------------------------------------------------------------------------------------------
  -- Integration summary
  --------------------------------------------------------------------------------------------------

  function local_name(p_node dbms_xmldom.domnode) return varchar2 is
    l varchar2(1000) := dbms_xmldom.getnodename(p_node);
  begin
    return substr(l, instr(l, ':') + 1);
  end;

  function attr(p_node dbms_xmldom.domnode, p_name varchar2) return varchar2 is
  begin
    return dbms_xmldom.getattribute(dbms_xmldom.makeelement(p_node), p_name);
  end;

  function elements(p_node dbms_xmldom.domnode, p_name varchar2 default null) return dbms_xmldom.domnodelist is
  begin
    return dbms_xmldom.getelementsbytagname(dbms_xmldom.makeelement(p_node), nvl(p_name, '*'));
  end;

  function child(p_node dbms_xmldom.domnode, p_local varchar2) return dbms_xmldom.domnode is
    l dbms_xmldom.domnode := dbms_xmldom.getfirstchild(p_node);
    l_none dbms_xmldom.domnode;
  begin
    while not dbms_xmldom.isnull(l) loop
      if dbms_xmldom.getnodetype(l) = dbms_xmldom.element_node and local_name(l) = p_local then return l; end if;
      l := dbms_xmldom.getnextsibling(l);
    end loop;
    return l_none;
  end;

  function text_of(p_node dbms_xmldom.domnode, p_local varchar2) return varchar2 is
    l dbms_xmldom.domnode;
  begin
    if dbms_xmldom.isnull(p_node) then return null; end if;
    l := child(p_node, p_local);
    if dbms_xmldom.isnull(l) then return null; end if;
    l := dbms_xmldom.getfirstchild(l);
    if dbms_xmldom.isnull(l) then return null; end if;
    return substr(trim(dbms_xmldom.getnodevalue(l)), 1, 1000);
  end;

  -- name="x" value="y" children of a node, as "x=y; ..."
  function properties_of(p_node dbms_xmldom.domnode) return varchar2 is
    l    dbms_xmldom.domnode := dbms_xmldom.getfirstchild(p_node);
    l_out varchar2(32767);
  begin
    while not dbms_xmldom.isnull(l) loop
      if dbms_xmldom.getnodetype(l) = dbms_xmldom.element_node and local_name(l) = 'property' then
        l_out := substr(l_out || '; ' || attr(l, 'name') || '=' || attr(l, 'value'), 1, 3000);
      end if;
      l := dbms_xmldom.getnextsibling(l);
    end loop;
    return l_out;
  end;

  procedure add_item(p_model in out nocopy t_model, p_category varchar2, p_name varchar2, p_detail varchar2) is
    l_base varchar2(1100) := substr(p_category || chr(9) || p_name, 1, 1000);
    l_key  varchar2(1100) := l_base;
    n      pls_integer := 1;
  begin
    while p_model.items.exists(l_key) loop
      n := n + 1;
      l_key := l_base || ' #' || n;
    end loop;
    p_model.items(l_key) := substr(p_detail, 1, 4000);
  end;

  procedure read_project(p_xml clob, p_model in out nocopy t_model) is
    l_doc   dbms_xmldom.domdocument;
    l_root  dbms_xmldom.domnode;
    l_list  dbms_xmldom.domnodelist;
    l_node  dbms_xmldom.domnode;
    l_sub   dbms_xmldom.domnode;
    l_none  dbms_xmldom.domnode;
    l_procs t_map;    -- processor id -> processorName
    l_apps  t_map;    -- application id -> adapter connection / operation
    l_ctx   t_map;    -- messageContext id -> owner folder
    l_out   t_map;    -- processor id -> messageContext it writes
    l_id    varchar2(1000);
    l_name  varchar2(4000);

    procedure walk(p_node dbms_xmldom.domnode, p_trail varchar2) is
      l_child  dbms_xmldom.domnode := dbms_xmldom.getfirstchild(p_node);
      l_kind   varchar2(1000);
      l_ref    varchar2(1000);
      l_label  varchar2(4000);
      l_target varchar2(1000);
    begin
      while not dbms_xmldom.isnull(l_child) loop
        if dbms_xmldom.getnodetype(l_child) = dbms_xmldom.element_node then
          l_kind := local_name(l_child);
          if l_kind = 'activity' and attr(l_child, 'type') is not null then l_kind := attr(l_child, 'type'); end if;
          if l_kind not in ('integrationMetadata', 'globalVariable', 'trackingVariableGroup') then
            l_ref := regexp_substr(attr(l_child, 'refUri'), '^[^/]+');
            l_label := attr(l_child, 'name');
            if l_label is null and l_ref is not null and l_procs.exists(l_ref) then l_label := l_procs(l_ref); end if;
            if l_label is null and l_ref is not null and l_apps.exists(l_ref) then l_label := l_apps(l_ref); end if;
            -- Unnamed mappings are identified by what they feed.
            if l_label is null and l_ref is not null and l_out.exists(l_ref) then
              if l_ctx.exists(l_out(l_ref)) then
                l_target := l_ctx(l_out(l_ref));
                if l_apps.exists(l_target) then l_label := 'to ' || l_apps(l_target);
                elsif l_procs.exists(l_target) then l_label := 'to ' || l_procs(l_target);
                end if;
              end if;
            end if;
            l_label := l_kind || case when l_label is not null then ' ' || l_label end;
            if l_ref is not null and not p_model.owners.exists(l_ref) then p_model.owners(l_ref) := l_label; end if;
            add_item(p_model, 'ACTIVITY', l_label, 'in ' || nvl(p_trail, 'main flow'));
            walk(l_child, substr(case when p_trail is not null then p_trail || ' > ' end || l_label, 1, 2000));
          end if;
        end if;
        l_child := dbms_xmldom.getnextsibling(l_child);
      end loop;
    end;
  begin
    if p_xml is null then return; end if;
    l_doc := dbms_xmldom.newdomdocument(xmltype(p_xml));
    l_root := dbms_xmldom.makenode(dbms_xmldom.getdocumentelement(l_doc));

    for f in (select 'projectCode' n from dual union all select 'projectName' from dual union all
              select 'projectVersion' from dual union all select 'projectDescription' from dual) loop
      l_name := text_of(l_root, f.n);
      if l_name is not null then add_item(p_model, 'PROPERTY', f.n, l_name); end if;
    end loop;

    l_list := elements(l_root);
    for i in 0 .. dbms_xmldom.getlength(l_list) - 1 loop
      l_node := dbms_xmldom.item(l_list, i);
      l_id := attr(l_node, 'name');
      case local_name(l_node)
        when 'application' then
          l_sub := child(l_node, 'adapter');
          if l_id is not null and not dbms_xmldom.isnull(l_sub) then
            l_apps(l_id) := text_of(l_sub, 'code')
                            || case when nvl(text_of(l_sub, 'name'), 'default') <> 'default'
                                    then ' / ' || text_of(l_sub, 'name') end;
            p_model.owners(l_id) := l_apps(l_id);
            add_item(p_model, 'CONNECTION', l_apps(l_id),
                     'role=' || text_of(l_node, 'role') || '; mep=' || text_of(l_node, 'mep') || properties_of(l_sub));
          end if;
        when 'processor' then
          if l_id is not null then
            l_name := text_of(l_node, 'processorName');
            if l_name is not null then l_procs(l_id) := l_name; end if;
            l_sub := child(l_node, 'output');
            if not dbms_xmldom.isnull(l_sub) then
              l_sub := child(l_sub, 'messageContextRef');
              if not dbms_xmldom.isnull(l_sub) then l_out(l_id) := attr(l_sub, 'refUri'); end if;
            end if;
          end if;
        when 'messageContext' then
          l_sub := child(l_node, 'resourceRef');
          if l_id is not null and not dbms_xmldom.isnull(l_sub) then
            l_ctx(l_id) := regexp_substr(attr(l_sub, 'refUri'), '^[^/]+');
          end if;
        when 'trackingVariable' then
          add_item(p_model, 'PROPERTY', 'tracking variable ' || text_of(l_node, 'name'),
                   'xpath=' || text_of(l_node, 'xpath') || '; primary=' || text_of(l_node, 'primary'));
        else null;
      end case;
    end loop;

    l_list := elements(l_root);
    for i in 0 .. dbms_xmldom.getlength(l_list) - 1 loop
      l_node := dbms_xmldom.item(l_list, i);
      if local_name(l_node) = 'orchestration' then
        walk(l_node, null);
        exit;
      end if;
    end loop;
    dbms_xmldom.freedocument(l_doc);
  end;

  -- Lookups referenced by mappings and expressions.
  procedure read_lookup_refs(p_snapshot_id number, p_model in out nocopy t_model) is
    l_n    pls_integer;
    l_name varchar2(4000);
  begin
    for f in (select norm_content from ocd_snapshot_files
               where snapshot_id = p_snapshot_id and norm_content is not null
                 and instr(norm_content, 'lookupValue') > 0) loop
      l_n := 1;
      loop
        -- the quote may appear literally or as &quot; / &apos; inside an attribute
        l_name := regexp_substr(f.norm_content,
                    'lookupValue(M)?[[:space:]]*\([[:space:]]*(''|"|&quot;|&apos;)([^''"&,)]+)', 1, l_n, null, 3);
        exit when l_name is null;
        l_name := regexp_replace(regexp_substr(l_name, '[^/]+$'), '\.dvm$');
        p_model.items(substr('LOOKUP' || chr(9) || l_name, 1, 1000)) := 'referenced by a mapping';
        l_n := l_n + 1;
      end loop;
    end loop;
  end;

  -- Rows of a lookup CSV keyed by the first column.
  procedure read_lookup_rows(p_snapshot_id number, p_model in out nocopy t_model) is
    l_lines  t_text;
    l_header pls_integer := 1;
    l_key    varchar2(4000);
  begin
    for f in (select norm_content from ocd_snapshot_files
               where snapshot_id = p_snapshot_id and norm_content is not null) loop
      l_lines.delete;
      split_lines(f.norm_content, l_lines);
      if l_lines.count = 0 then continue; end if;
      if upper(l_lines(1)) like 'DVM%' then l_header := 2; end if;
      if l_lines.exists(l_header) then
        add_item(p_model, 'PROPERTY', 'columns', l_lines(l_header));
      end if;
      for i in l_header + 1 .. l_lines.count loop
        l_key := regexp_substr(l_lines(i), '^("([^"]|"")*"|[^,]*)');
        add_item(p_model, 'LOOKUP', nvl(l_key, '(empty)'), l_lines(i));
      end loop;
    end loop;
  end;

  procedure read_model(p_snapshot_id number, p_model in out nocopy t_model) is
    l_type ocd_snapshots.artifact_type%type;
  begin
    if p_snapshot_id is null then return; end if;
    select artifact_type into l_type from ocd_snapshots where snapshot_id = p_snapshot_id;
    if l_type = 'LOOKUP' then
      read_lookup_rows(p_snapshot_id, p_model);
      return;
    end if;
    for f in (select norm_content from ocd_snapshot_files
               where snapshot_id = p_snapshot_id and path like '%PROJECT-INF/project.xml') loop
      begin
        read_project(f.norm_content, p_model);
      exception
        when others then
          add_item(p_model, 'PROPERTY', 'project.xml', 'could not be interpreted');
      end;
    end loop;
    read_lookup_refs(p_snapshot_id, p_model);
  end;

  function summary(p_base_id number, p_head_id number) return t_changes pipelined is
    l_base  t_model;
    l_head  t_model;
    l_files t_files;
    l_key   varchar2(1100);
    l_c     t_change;
    l_owner varchar2(4000);
    l_folder varchar2(1000);
    l_path  varchar2(1000);
    l_ext   varchar2(100);

    procedure set_key(p_key varchar2) is
    begin
      l_c.category := substr(p_key, 1, instr(p_key, chr(9)) - 1);
      l_c.name := substr(p_key, instr(p_key, chr(9)) + 1);
    end;
  begin
    authorize(p_base_id, p_head_id);
    read_model(p_base_id, l_base);
    read_model(p_head_id, l_head);

    l_key := l_head.items.first;
    while l_key is not null loop
      set_key(l_key);
      if not l_base.items.exists(l_key) then
        l_c.change_type := 'ADDED';
        l_c.detail := l_head.items(l_key);
        pipe row (l_c);
      elsif nvl(l_base.items(l_key), chr(1)) <> nvl(l_head.items(l_key), chr(1)) then
        l_c.change_type := 'MODIFIED';
        l_c.detail := substr('was: ' || l_base.items(l_key) || ' | now: ' || l_head.items(l_key), 1, 4000);
        pipe row (l_c);
      end if;
      l_key := l_head.items.next(l_key);
    end loop;
    l_key := l_base.items.first;
    while l_key is not null loop
      if not l_head.items.exists(l_key) then
        set_key(l_key);
        l_c.change_type := 'REMOVED';
        l_c.detail := l_base.items(l_key);
        pipe row (l_c);
      end if;
      l_key := l_base.items.next(l_key);
    end loop;

    l_files := pair_files(p_base_id, p_head_id);
    for i in 1 .. l_files.count loop
      continue when l_files(i).change_type in ('UNCHANGED', 'NOISE_ONLY');
      l_path := nvl(l_files(i).head_path, l_files(i).base_path);
      l_ext := lower(regexp_substr(l_path, '[^./!]+$'));
      -- Covered by the model above.
      continue when l_path like '%PROJECT-INF/project.xml' or l_ext = 'csv'
                 or lower(l_path) like '%stateinfo%';
      l_folder := regexp_substr(l_path, '(processor|application)_[0-9]+');
      l_owner := null;
      if l_folder is not null then
        if l_files(i).head_path is not null and l_head.owners.exists(l_folder) then
          l_owner := l_head.owners(l_folder);
        elsif l_files(i).head_path is null and l_base.owners.exists(l_folder) then
          l_owner := l_base.owners(l_folder);
        end if;
      end if;
      l_c.change_type := l_files(i).change_type;
      l_c.category := case
                        when l_path like '%appinstances/%' then 'CONNECTION'
                        when l_ext in ('xsl', 'xslt') then 'MAPPING'
                        when l_ext in ('xsd', 'wsdl') then 'SCHEMA'
                        when l_ext = 'jca' then 'CONNECTION'
                        when l_ext = 'properties' then 'PROPERTY'
                        when l_ext = 'dvm' then 'LOOKUP'
                        when l_ext in ('js', 'jar') then 'LIBRARY'
                        else 'FILE'
                      end;
      l_c.name := substr(case when l_owner is not null then l_owner || ': ' end
                         || regexp_replace(regexp_substr(l_path, '[^/]+$'), '_[0-9a-f]{32}'), 1, 1000);
      l_c.detail := substr(l_path, 1, 4000);
      pipe row (l_c);
    end loop;
    return;
  end;
end ocd_diff;
/
