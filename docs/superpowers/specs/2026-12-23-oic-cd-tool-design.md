# OIC CD Tool — design

## Intent
Give teams a way to version, compare, review and promote OIC Gen 3 artifacts without working inside each OIC console. Published as a community solution.

## Goals (MVP)
Organizations, projects and environments; roles; per-user OAuth (authorization code) so every change is attributed; metadata refresh into tables; download; versions with diff and code review; deploy; selective lookup value promotion. Loose integrations and OIC projects.

## Non-goals (MVP)
Editing integrations; `.car` project deployments; connection credential management; scheduled jobs.

## Constraints
Runs on APEX 26.1 / Autonomous Database Always Free. No external server. No customer data in the repository.

## Approaches
1. **All in the database (chosen):** APEX + PL/SQL. Easy to install; semantic diff takes more work.
2. Diff in the browser: richer visuals, weaker audit of what was reviewed.
3. External service: reuses existing parsers, but needs another server.

## Roles
Platform administrator (setup, organizations, projects); PROJECT_ADMIN (users, environments); DEVELOPER (versions, DEV deploy); REVIEWER (approves others' changes); RELEASE_MANAGER (TEST/PROD); VIEWER.

## Data model
See `db/01_tables.sql`. Interfaces between modules are the package specifications in `db/packages/*.pks`.

## Rules
- Nobody approves their own change.
- PROD deploy requires an approved review when the project says so.
- The target artifact is backed up before being replaced.
- Lookup promotion keeps every target value that was not explicitly selected.

## Verification limits
Tests use `mock/oic_mock.py`, written from the public REST documentation. Behaviour on a real OIC instance must be validated separately.
