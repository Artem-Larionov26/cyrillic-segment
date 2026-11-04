\echo '1. Пакет эксперимента и выбранная по dev конфигурация'
SELECT batch_id,suite_version,profile,selected_config,source_kind
FROM cyrillic_experiments.batches WHERE batch_id=:batch_id;
\echo '2. Подбор настроек только на dev (F1 и доли от 0 до 1)'
SELECT config_name,sample_count,true_positive AS tp,false_positive AS fp,false_negative AS fn,
       round(boundary_f1::numeric,4) AS f1,round(exact_rate::numeric,4) AS exact_rate,
       fuzzy_tokens,unknown_chars,round(unknown_char_rate::numeric,4) AS unknown_char_rate
FROM cyrillic_experiments.trial_summary WHERE batch_id=:batch_id AND split='dev'
ORDER BY boundary_f1 DESC,exact_rate DESC,fuzzy_tokens,config_priority;
\echo '3. Контрольная часть test: только exact и выбранный вариант'
SELECT config_name,sample_count,true_positive AS tp,false_positive AS fp,false_negative AS fn,
       round(boundary_precision::numeric,4) AS precision,round(boundary_recall::numeric,4) AS recall,
       round(boundary_f1::numeric,4) AS f1,round(exact_rate::numeric,4) AS exact_rate,
       fuzzy_tokens,unknown_chars
FROM cyrillic_experiments.trial_summary WHERE batch_id=:batch_id AND split='test' ORDER BY config_priority;
\echo '4. Результаты test по категориям'
SELECT config_name,category,sample_count,exact_count,true_positive AS tp,false_positive AS fp,
       false_negative AS fn,round(boundary_f1::numeric,4) AS f1
FROM cyrillic_experiments.category_summary WHERE batch_id=:batch_id AND split='test'
ORDER BY category,config_name;
\echo '5. Все ошибки на test: исходный текст, разбиение и позиции границ'
SELECT t.config_name,c.category,e.input_text,e.predicted_tokens,e.gold_tokens,
       e.extra_boundaries,e.missing_boundaries
FROM cyrillic_experiments.trials t
JOIN cyrillic_segment.evaluation_results e ON e.run_id=t.run_id
JOIN cyrillic_experiments.cases c ON c.batch_id=t.batch_id AND c.split=t.split AND c.sample_key=e.sample_key
WHERE t.batch_id=:batch_id AND t.split='test' AND NOT e.exact_match
ORDER BY t.config_priority,c.sample_key;
\echo 'Это искусственные диагностические примеры; показатели не описывают качество на рукописях.'
