create or replace package ocd_sync as
  -- Mirrors integrations, lookups, libraries and connections of one environment into ocd_artifacts
  -- for the project's scope (OIC project code, or loose integrations filtered by name_filter).
  -- Requires any member role on the project and the environment linked to it.
  -- Artifacts no longer returned are flagged is_removed = 'Y'. Returns number of artifacts seen.
  function refresh(p_project_id number, p_env_id number) return number;
end ocd_sync;
/
