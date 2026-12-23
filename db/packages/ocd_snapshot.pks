create or replace package ocd_snapshot as
  -- Downloads the artifact from OIC and returns it without storing. Any member role.
  -- INTEGRATION -> .iar, LOOKUP -> .csv, LIBRARY -> .jar, CONNECTION -> .json (metadata only).
  function download_artifact(p_project_id number, p_artifact_id number, p_file_name out varchar2) return blob;
  -- Download + store as a new revision. DEVELOPER or RELEASE_MANAGER.
  function capture(p_project_id number, p_artifact_id number, p_message varchar2) return number;
  -- Manual upload of a file (e.g. an .iar exported by hand). DEVELOPER or RELEASE_MANAGER.
  function upload(p_project_id number, p_artifact_type varchar2, p_identifier varchar2, p_oic_version varchar2,
                  p_file_name varchar2, p_content blob, p_message varchar2) return number;
  -- Internal (no authorization): stores a revision and indexes its files. If p_dedupe and the content hash
  -- equals the latest revision of the same artifact, returns that snapshot instead.
  function store(p_project_id number, p_artifact_type varchar2, p_identifier varchar2, p_oic_version varchar2,
                 p_source_env_id number, p_file_name varchar2, p_content blob, p_message varchar2,
                 p_dedupe boolean default true) return number;
  -- Removes export noise (timestamps, generated ids, attribute order...) from a text file.
  function normalize(p_path varchar2, p_content clob) return clob;
end ocd_snapshot;
/
