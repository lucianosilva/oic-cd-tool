create or replace package ocd_diff as
  -- base snapshot null = everything is ADDED. Callers must have a member role on the head's project.
  type t_file is record (cmp_path varchar2(1000), change_type varchar2(12),  -- ADDED REMOVED MODIFIED NOISE_ONLY UNCHANGED
                         base_path varchar2(1000), head_path varchar2(1000), is_binary varchar2(1));
  type t_files is table of t_file;
  function files(p_base_id number, p_head_id number) return t_files pipelined;

  type t_line is record (seq number, kind varchar2(4),   -- SAME ADD DEL
                         base_line number, head_line number, text varchar2(4000));
  type t_lines is table of t_line;
  function lines(p_base_id number, p_head_id number, p_cmp_path varchar2) return t_lines pipelined;

  -- Integration level summary read from project.xml and related files.
  type t_change is record (change_type varchar2(12), category varchar2(30),   -- e.g. ACTIVITY, MAPPING, CONNECTION, LOOKUP, SCHEMA, PROPERTY
                           name varchar2(1000), detail varchar2(4000));
  type t_changes is table of t_change;
  function summary(p_base_id number, p_head_id number) return t_changes pipelined;

  -- Escaped side-by-side HTML of one file (table class "ocd-diff"), with p_context unchanged lines around changes.
  function html(p_base_id number, p_head_id number, p_cmp_path varchar2, p_context number default 3) return clob;
end ocd_diff;
/
