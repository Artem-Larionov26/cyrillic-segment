-- Пустой профиль выделяет эффект модели на условном примере с надстрочным знаком.
WITH demo AS MATERIALIZED (
    SELECT U&'а\0483бв' AS input_text, 'demo_060_' || gen_random_uuid()::text AS profile
)
SELECT 'dictionary' AS method, t.token, t.start_pos, t.end_pos, t.known
FROM demo d
CROSS JOIN LATERAL cyrillic_segment.segment_tokens_manuscript(d.input_text, d.profile) t
UNION ALL
SELECT 'learned', t.token, t.start_pos, t.end_pos, t.known
FROM demo d
CROSS JOIN LATERAL cyrillic_segment.segment_tokens_manuscript_learned(d.input_text, d.profile) t
ORDER BY method, start_pos;
