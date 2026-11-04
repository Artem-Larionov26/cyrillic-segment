\set ON_ERROR_STOP on
\pset pager off
BEGIN;
\ir schema.sql
\ir fixtures.sql
\ir suite.sql
SELECT cyrillic_experiments.run_suite_v1() AS batch_id \gset
COMMIT;
\ir report.sql
