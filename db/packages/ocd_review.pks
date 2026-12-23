create or replace package ocd_review as
  -- base = head of the latest APPROVED review of the same artifact, else the previous revision, else null.
  function open_review(p_project_id number, p_head_snapshot_id number, p_title varchar2,
                       p_description varchar2 default null, p_base_snapshot_id number default null) return number;
  procedure add_comment(p_review_id number, p_body varchar2, p_cmp_path varchar2 default null,
                        p_line_no number default null);                                  -- any member role
  -- p_status APPROVED or CHANGES_REQUESTED. REVIEWER or PROJECT_ADMIN, never the author.
  procedure decide(p_review_id number, p_status varchar2, p_note varchar2 default null);
  procedure close_review(p_review_id number);                                            -- author or PROJECT_ADMIN
  -- Y when some APPROVED review has this content (same sha256, type, identifier, project) as head.
  function is_approved_yn(p_snapshot_id number) return varchar2;
end ocd_review;
/
