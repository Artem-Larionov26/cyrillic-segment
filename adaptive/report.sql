\echo '1. Последовательный эксперимент: одинаковое начало, разные правила пополнения'
SELECT batch_id,suite_version,fixed_profile,adaptive_profile,parameters
FROM cyrillic_adaptive.batches WHERE batch_id=:batch_id;
\echo '2. Качество каждой страницы ДО её подтверждения'
SELECT f.page_no,f.page_key,round(f.boundary_f1::numeric,4) AS fixed_f1,
       round(a.boundary_f1::numeric,4) AS adaptive_f1,
       f.unknown_chars AS fixed_unknown,a.unknown_chars AS adaptive_unknown
FROM cyrillic_adaptive.page_summary f
JOIN cyrillic_adaptive.page_summary a ON a.batch_id=f.batch_id AND a.page_no=f.page_no AND a.arm='adaptive'
WHERE f.batch_id=:batch_id AND f.arm='fixed' ORDER BY f.page_no;
\echo '3. Накопленная F1: сумма TP/FP/FN, а не среднее оценок страниц'
SELECT f.page_no,round(f.boundary_f1::numeric,4) AS fixed_f1,
       round(a.boundary_f1::numeric,4) AS adaptive_f1
FROM cyrillic_adaptive.cumulative_summary f
JOIN cyrillic_adaptive.cumulative_summary a ON a.batch_id=f.batch_id AND a.page_no=f.page_no AND a.arm='adaptive'
WHERE f.batch_id=:batch_id AND f.arm='fixed' ORDER BY f.page_no;
\echo '4. Общий результат всех предсказаний до исправления текущей страницы'
SELECT arm,tp,fp,fn,round(boundary_precision::numeric,4) AS precision,
       round(boundary_recall::numeric,4) AS recall,round(boundary_f1::numeric,4) AS f1,
       exact_count,sample_count,unknown_chars
FROM cyrillic_adaptive.cumulative_summary
WHERE batch_id=:batch_id AND page_no=(SELECT max(page_no) FROM cyrillic_adaptive.steps WHERE batch_id=:batch_id)
ORDER BY arm;
\echo '5. Рост пополняемого словаря после подтверждения каждой страницы'
SELECT page_no,jsonb_array_length(after_adaptive_dictionary) AS dictionary_forms
FROM cyrillic_adaptive.steps WHERE batch_id=:batch_id ORDER BY page_no;
\echo '6. Что предсказывал каждый вариант (исходные слова сохранены)'
SELECT p.page_no,arm.arm,e.predicted_tokens,e.gold_tokens,e.extra_boundaries,e.missing_boundaries
FROM cyrillic_adaptive.steps st
JOIN cyrillic_adaptive.pages p ON p.batch_id=st.batch_id AND p.page_no=st.page_no
CROSS JOIN LATERAL (VALUES('fixed',st.fixed_run_id),('adaptive',st.adaptive_run_id)) arm(arm,run_id)
JOIN cyrillic_segment.evaluation_results e ON e.run_id=arm.run_id
WHERE st.batch_id=:batch_id ORDER BY p.page_no,arm.arm;
\echo 'Учебная последовательность с эталоном вместо реального эксперта; не оценка качества на рукописях.'
