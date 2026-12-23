create or replace package body ocd_review as
  c_members constant varchar2(100) := 'PROJECT_ADMIN:DEVELOPER:REVIEWER:RELEASE_MANAGER:VIEWER';

  procedure fail(p_code pls_integer, p_msg varchar2) is
  begin
    raise_application_error(p_code, p_msg);
  end;

  function get_snapshot(p_snapshot_id number) return ocd_snapshots%rowtype is
    l ocd_snapshots%rowtype;
  begin
    select * into l from ocd_snapshots where snapshot_id = p_snapshot_id;
    return l;
  exception
    when no_data_found then fail(ocd_sec.e_invalid, 'Version not found.');
  end;

  function get_review(p_review_id number) return ocd_reviews%rowtype is
    l ocd_reviews%rowtype;
  begin
    select * into l from ocd_reviews where review_id = p_review_id for update;
    return l;
  exception
    when no_data_found then fail(ocd_sec.e_invalid, 'Review not found.');
  end;

  function open_review(p_project_id number, p_head_snapshot_id number, p_title varchar2,
                       p_description varchar2 default null, p_base_snapshot_id number default null) return number is
    l_head ocd_snapshots%rowtype;
    l_base ocd_snapshots%rowtype;
    l_base_id number := p_base_snapshot_id;
    l_id   number;
  begin
    ocd_sec.assert_role(p_project_id, 'PROJECT_ADMIN:DEVELOPER:RELEASE_MANAGER');
    if trim(p_title) is null then fail(ocd_sec.e_invalid, 'Give the review a title.'); end if;
    l_head := get_snapshot(p_head_snapshot_id);
    if l_head.project_id <> p_project_id then
      fail(ocd_sec.e_not_authorized, 'This version belongs to another project.');
    end if;

    if l_base_id is not null then
      l_base := get_snapshot(l_base_id);
      if l_base.project_id <> p_project_id or l_base.artifact_type <> l_head.artifact_type
         or l_base.identifier <> l_head.identifier or l_base.snapshot_id = l_head.snapshot_id then
        fail(ocd_sec.e_invalid, 'The base must be another version of the same artifact.');
      end if;
    else
      select max(s.snapshot_id) keep (dense_rank last order by r.decided_at, r.review_id) into l_base_id
        from ocd_reviews r
        join ocd_snapshots s on s.snapshot_id = r.head_snapshot_id
       where r.project_id = p_project_id and r.status = 'APPROVED' and s.artifact_type = l_head.artifact_type
         and s.identifier = l_head.identifier and s.snapshot_id <> l_head.snapshot_id;
      if l_base_id is null then
        select max(snapshot_id) keep (dense_rank last order by revision_no) into l_base_id
          from ocd_snapshots
         where project_id = p_project_id and artifact_type = l_head.artifact_type
           and identifier = l_head.identifier and revision_no < l_head.revision_no
           -- pre-deployment backups hold the target environment content, not a previous version
           and snapshot_id not in (select d.backup_snapshot_id from ocd_deployments d
                                    where d.backup_snapshot_id is not null);
      end if;
    end if;

    insert into ocd_reviews (project_id, base_snapshot_id, head_snapshot_id, title, description, author_id)
    values (p_project_id, l_base_id, p_head_snapshot_id, substr(trim(p_title), 1, 300),
            substr(p_description, 1, 4000), ocd_sec.current_user_id)
    returning review_id into l_id;
    ocd_sec.audit('REVIEW_OPEN', p_project_id, p_detail => 'review_id=' || l_id);
    return l_id;
  end;

  procedure add_comment(p_review_id number, p_body varchar2, p_cmp_path varchar2 default null,
                        p_line_no number default null) is
    l_r ocd_reviews%rowtype := get_review(p_review_id);
  begin
    ocd_sec.assert_role(l_r.project_id, c_members);
    if trim(p_body) is null then fail(ocd_sec.e_invalid, 'Write a comment first.'); end if;
    insert into ocd_review_comments (review_id, cmp_path, line_no, body, author_id)
    values (p_review_id, p_cmp_path, p_line_no, substr(p_body, 1, 4000), ocd_sec.current_user_id);
  end;

  procedure decide(p_review_id number, p_status varchar2, p_note varchar2 default null) is
    l_r     ocd_reviews%rowtype := get_review(p_review_id);
    l_user  number;
    l_head  ocd_snapshots%rowtype;
    l_first number;
  begin
    ocd_sec.assert_role(l_r.project_id, 'REVIEWER:PROJECT_ADMIN');
    if nvl(p_status, '?') not in ('APPROVED', 'CHANGES_REQUESTED') then
      fail(ocd_sec.e_invalid, 'Decision must be APPROVED or CHANGES_REQUESTED.');
    end if;
    if l_r.status not in ('OPEN', 'CHANGES_REQUESTED') then
      fail(ocd_sec.e_invalid, 'This review is already ' || lower(l_r.status) || '.');
    end if;
    l_user := ocd_sec.current_user_id;
    l_head := get_snapshot(l_r.head_snapshot_id);
    -- Nobody approves their own change: neither the review author, nor who stored the version,
    -- nor who first stored the same content.
    select min(created_by) keep (dense_rank first order by snapshot_id) into l_first
      from ocd_snapshots
     where project_id = l_head.project_id and artifact_type = l_head.artifact_type
       and identifier = l_head.identifier and content_sha256 = l_head.content_sha256;
    if l_user in (l_r.author_id, l_head.created_by, l_first) then
      fail(ocd_sec.e_not_authorized, 'You cannot decide on your own change.');
    end if;
    update ocd_reviews
       set status = p_status, reviewer_id = l_user, decision_note = substr(p_note, 1, 4000),
           decided_at = systimestamp
     where review_id = p_review_id;
    ocd_sec.audit('REVIEW_' || p_status, l_r.project_id, p_detail => 'review_id=' || p_review_id);
  end;

  procedure close_review(p_review_id number) is
    l_r ocd_reviews%rowtype := get_review(p_review_id);
  begin
    ocd_sec.assert_role(l_r.project_id, c_members);
    if l_r.author_id <> ocd_sec.current_user_id and not ocd_sec.has_role(l_r.project_id, 'PROJECT_ADMIN') then
      fail(ocd_sec.e_not_authorized, 'Only the author or a project administrator closes a review.');
    end if;
    update ocd_reviews set status = 'CLOSED' where review_id = p_review_id;
    ocd_sec.audit('REVIEW_CLOSE', l_r.project_id, p_detail => 'review_id=' || p_review_id);
  end;

  function is_approved_yn(p_snapshot_id number) return varchar2 is
    l_s ocd_snapshots%rowtype;
    l_n number;
  begin
    select * into l_s from ocd_snapshots where snapshot_id = p_snapshot_id;
    if not ocd_sec.has_role(l_s.project_id, c_members) then return 'N'; end if;
    select count(*) into l_n
      from ocd_reviews r
      join ocd_snapshots s on s.snapshot_id = r.head_snapshot_id
     where r.status = 'APPROVED' and r.project_id = l_s.project_id and s.project_id = l_s.project_id
       and s.artifact_type = l_s.artifact_type and s.identifier = l_s.identifier
       and s.content_sha256 = l_s.content_sha256;
    return case when l_n > 0 then 'Y' else 'N' end;
  exception
    when no_data_found then return 'N';
  end;
end ocd_review;
/
