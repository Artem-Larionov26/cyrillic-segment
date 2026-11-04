\set ON_ERROR_STOP on
\pset pager off
-- Artificial mechanics example; not a held-out historical benchmark.
BEGIN;
SELECT pg_advisory_xact_lock(17012006, hashtext('quality_demo'));
DELETE FROM cyrillic_segment.evaluation_samples WHERE dataset = 'quality_demo';
DELETE FROM cyrillic_segment.corrections WHERE profile = 'quality_demo';
DELETE FROM cyrillic_segment.dictionary WHERE profile = 'quality_demo';
INSERT INTO cyrillic_segment.dictionary(profile,surface_form,initial_frequency)
VALUES ('quality_demo','не',10), ('quality_demo','мой',10), ('quality_demo','немой',1),
       ('quality_demo','он',10), ('quality_demo','увидел',5), ('quality_demo','лес',8);
SELECT cyrillic_segment.import_samples('quality_demo','[
  {"sample_key":"extra","input_text":"немой","gold_tokens":["немой"]},
  {"sample_key":"missing","input_text":"ѣꙗ","gold_tokens":["ѣ","ꙗ"]},
  {"sample_key":"correct","input_text":"онувиделлес","gold_tokens":["он","увидел","лес"]}
]'::jsonb);
\echo 'До исправлений: ожидаем TP=2, FP=1, FN=1, F1 около 0.666667'
SELECT cyrillic_segment.run_evaluation('quality_demo','quality_demo','before');
SELECT s.* FROM cyrillic_segment.evaluation_summary(
    (SELECT max(run_id) FROM cyrillic_segment.evaluation_runs WHERE dataset='quality_demo')) s;
\echo 'Ошибки до исправлений: лишняя граница после символа 2 и пропущенная после символа 1'
SELECT sample_key, predicted_tokens, gold_tokens, extra_boundaries, missing_boundaries
FROM cyrillic_segment.evaluation_results
WHERE run_id=(SELECT max(run_id) FROM cyrillic_segment.evaluation_runs WHERE dataset='quality_demo')
  AND NOT exact_match ORDER BY sample_key;
SELECT cyrillic_segment.confirm_segmentation('training-'||i::text,'немой',ARRAY['немой'],'quality_demo')
FROM generate_series(1,3) AS g(i);
SELECT cyrillic_segment.confirm_segmentation('training-symbols','ѣꙗ',ARRAY['ѣ','ꙗ'],'quality_demo');
\echo 'После исправлений: ожидаем TP=3, FP=0, FN=0, F1=1'
SELECT cyrillic_segment.run_evaluation('quality_demo','quality_demo','after');
SELECT s.* FROM cyrillic_segment.evaluation_summary(
    (SELECT max(run_id) FROM cyrillic_segment.evaluation_runs WHERE dataset='quality_demo')) s;
COMMIT;
