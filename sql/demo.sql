\set ON_ERROR_STOP on
CREATE EXTENSION IF NOT EXISTS cyrillic_segment;
-- Only the separate demo profile is used; no changes to the default dictionary.
BEGIN;
SELECT pg_advisory_xact_lock(17012006, hashtext('demo'));
DELETE FROM cyrillic_segment.corrections WHERE profile = 'demo';
DELETE FROM cyrillic_segment.dictionary WHERE profile = 'demo';
INSERT INTO cyrillic_segment.dictionary(profile, surface_form, initial_frequency)
VALUES ('demo','он',10), ('demo','увидел',5), ('demo','лес',8);
COMMIT;
\echo '1. Известные слова'
SELECT * FROM cyrillic_segment.segment_tokens('онувиделлес','demo');
\echo '2. Неизвестное слово до исправления'
SELECT * FROM cyrillic_segment.segment_tokens('онувиделградъ','demo');
\echo '3. Эксперт подтверждает разбиение'
SELECT cyrillic_segment.confirm_segmentation(
 'page-1-line-1', 'онувиделградъ', ARRAY['он','увидел','градъ'], 'demo');
\echo '4. Другая строка использует пополненный словарь'
SELECT * FROM cyrillic_segment.segment_tokens('градъонувидел','demo');
\echo '5. Подтверждённые частоты'
SELECT * FROM cyrillic_segment.dictionary WHERE profile = 'demo' ORDER BY surface_form;
