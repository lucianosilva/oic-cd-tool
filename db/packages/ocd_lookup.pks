create or replace package ocd_lookup as
  -- Reads source and target lookup, stores a row level comparison. p_key_column null = first column.
  -- Any member role.
  function compare(p_project_id number, p_lookup_name varchar2, p_source_env_id number, p_target_env_id number,
                   p_key_column varchar2 default null) return number;
  -- p_action ADD (only ONLY_SOURCE rows), UPDATE (only DIFFERENT rows), KEEP. p_override_json: array of values.
  procedure set_action(p_migration_id number, p_row_no number, p_action varchar2,
                       p_override_json clob default null);                               -- same roles as apply
  -- Marks all ONLY_SOURCE rows as ADD.
  procedure select_all_new(p_migration_id number);
  -- Y when the target is PROD and the project requires approval.
  function needs_approval_yn(p_migration_id number) return varchar2;
  -- Sends the current selection for approval. Same roles as apply.
  procedure submit(p_migration_id number);
  -- p_status APPROVED or CHANGES_REQUESTED (note required). REVIEWER or PROJECT_ADMIN, never someone who
  -- compared, selected or submitted it.
  procedure decide(p_migration_id number, p_status varchar2, p_note varchar2 default null);
  -- Refuses PROD without the required approval.
  -- Re-reads target, refuses if it changed since compare, backs it up as a snapshot, merges and writes.
  -- Rows not selected keep their target value; target-only rows are preserved.
  -- DEV: DEVELOPER or RELEASE_MANAGER. TEST/PROD: RELEASE_MANAGER. Returns deployment id.
  function apply(p_migration_id number) return number;
end ocd_lookup;
/
