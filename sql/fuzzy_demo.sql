\set ON_ERROR_STOP on
\pset pager off
-- All examples are constructed, not historical corpus evidence.
BEGIN;
SELECT pg_advisory_xact_lock(17012006,hashtext('fuzzy_demo'));
DELETE FROM cyrillic_segment.evaluation_samples WHERE dataset IN ('fuzzy_demo','fuzzy_risk_demo');
DELETE FROM cyrillic_segment.corrections WHERE profile IN ('fuzzy_demo','fuzzy_risk_demo');
DELETE FROM cyrillic_segment.dictionary WHERE profile IN ('fuzzy_demo','fuzzy_risk_demo');
INSERT INTO cyrillic_segment.dictionary(profile,surface_form,initial_frequency) VALUES
 ('fuzzy_demo','градъ',10),('fuzzy_demo','храмъ',10),('fuzzy_demo','он',5),
 ('fuzzy_risk_demo','сѣверо',10),('fuzzy_risk_demo','градь',10);
\echo '1. Точный режим: две неизвестные формы слиты в один фрагмент'
SELECT * FROM cyrillic_segment.segment_tokens('гратъхрамь','fuzzy_demo');
\echo '2. Нечёткий режим: исходные буквы сохранены; словарные формы показаны отдельно'
SELECT * FROM cyrillic_segment.segment_tokens_fuzzy('гратъхрамь','fuzzy_demo');
SELECT cyrillic_segment.import_samples('fuzzy_demo','[
 {"sample_key":"known","input_text":"градъхрамъ","gold_tokens":["градъ","храмъ"]},
 {"sample_key":"variants","input_text":"гратъхрамь","gold_tokens":["гратъ","храмь"]},
 {"sample_key":"unknown","input_text":"домъ","gold_tokens":["домъ"]}]'::jsonb);
\echo '3. Сравнение на одном словаре: exact F1=2/3, fuzzy F1=1'
SELECT cyrillic_segment.run_evaluation('fuzzy_demo','fuzzy_demo','exact_before');
SELECT cyrillic_segment.run_evaluation_fuzzy('fuzzy_demo','fuzzy_demo','fuzzy_before');
SELECT r.run_id,r.label,s.true_positive,s.false_positive,s.false_negative,s.boundary_f1
FROM cyrillic_segment.evaluation_runs r
CROSS JOIN LATERAL cyrillic_segment.evaluation_summary(r.run_id) s
WHERE r.run_id IN (SELECT run_id FROM cyrillic_segment.evaluation_runs
                  WHERE dataset='fuzzy_demo' ORDER BY run_id DESC LIMIT 2) ORDER BY r.run_id;
\echo '4. Эксперт подтверждает исходные варианты; затем оба совпадают точно'
SELECT cyrillic_segment.confirm_segmentation('line-variants','гратъхрамь',ARRAY['гратъ','храмь'],'fuzzy_demo');
SELECT * FROM cyrillic_segment.segment_tokens_fuzzy('гратъхрамь','fuzzy_demo');
\echo '5. Отрицательный пример: условное название Североградъ эталонно является одним словом'
SELECT cyrillic_segment.import_samples('fuzzy_risk_demo','[
 {"sample_key":"fictional_name","input_text":"североградъ","gold_tokens":["североградъ"]}]'::jsonb);
SELECT * FROM cyrillic_segment.segment_tokens_fuzzy('североградъ','fuzzy_risk_demo');
SELECT cyrillic_segment.run_evaluation('fuzzy_risk_demo','fuzzy_risk_demo','risk_exact');
SELECT cyrillic_segment.run_evaluation_fuzzy('fuzzy_risk_demo','fuzzy_risk_demo','risk_fuzzy');
SELECT r.run_id,r.label,s.false_positive,s.boundary_f1 FROM cyrillic_segment.evaluation_runs r
CROSS JOIN LATERAL cyrillic_segment.evaluation_summary(r.run_id) s
WHERE r.run_id IN (SELECT run_id FROM cyrillic_segment.evaluation_runs
                  WHERE dataset='fuzzy_risk_demo' ORDER BY run_id DESC LIMIT 2) ORDER BY r.run_id;
COMMIT;
