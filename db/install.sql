-- Run as the application schema. Needs: grant execute on sys.dbms_crypto to <schema>;
set define off
whenever sqlerror exit failure rollback
@@01_tables.sql
@@02_seed.sql
@@packages.sql
