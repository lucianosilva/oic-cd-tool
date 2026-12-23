create or replace package ocd_deploy as
  -- Imports a snapshot into a linked environment (add when absent, replace when the same code+version exists;
  -- the existing target is first captured as backup). DEV: DEVELOPER or RELEASE_MANAGER. TEST/PROD:
  -- RELEASE_MANAGER. PROD with require_review needs an approved review.
  -- Authorization failures raise. OIC failures are recorded with status FAILED and the id is returned.
  function deploy(p_project_id number, p_snapshot_id number, p_target_env_id number,
                  p_activate varchar2 default 'N') return number;
  -- p_active Y activates, N deactivates. Same role rules by stage.
  function set_activation(p_project_id number, p_env_id number, p_identifier varchar2, p_oic_version varchar2,
                          p_active varchar2) return number;
end ocd_deploy;
/
