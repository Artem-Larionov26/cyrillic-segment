BEGIN;
DO $$
DECLARE
    profile_name constant text := 'test_060_' || gen_random_uuid()::text;
    marked_text constant text := U&'а\0483бв';
    test_text text;
BEGIN
    IF (SELECT extversion FROM pg_extension WHERE extname = 'cyrillic_segment') IS DISTINCT FROM '0.6.0'
       OR to_regprocedure('cyrillic_segment.segment_tokens_manuscript_learned(text,text)') IS NULL THEN
        RAISE EXCEPTION 'Для проверки нужно расширение cyrillic_segment 0.6.0';
    END IF;
    INSERT INTO cyrillic_segment.dictionary (profile, surface_form, initial_frequency)
    VALUES (profile_name, 'даровъ', 8);
    IF EXISTS (SELECT FROM cyrillic_segment.segment_tokens_manuscript_learned('', profile_name))
       OR EXISTS (SELECT FROM cyrillic_segment.segment_tokens_manuscript_learned(NULL, profile_name)) THEN
        RAISE EXCEPTION 'Пустой или неопределённый вход породил токены';
    END IF;
    IF (SELECT array_agg(t.token ORDER BY t.start_pos)
        FROM cyrillic_segment.segment_tokens_manuscript(marked_text, profile_name) t)
       IS DISTINCT FROM ARRAY[marked_text] THEN
        RAISE EXCEPTION 'Изменилось исходное словарное разбиение';
    END IF;
    IF (SELECT array_agg(t.token ORDER BY t.start_pos)
        FROM cyrillic_segment.segment_tokens_manuscript_learned(marked_text, profile_name) t)
       IS DISTINCT FROM ARRAY[U&'а\0483', 'бв'] THEN
        RAISE EXCEPTION 'Модель не восстановила границу после надстрочного знака';
    END IF;
    IF (SELECT array_agg(t.known ORDER BY t.start_pos)
        FROM cyrillic_segment.segment_tokens_manuscript_learned('даровъ даровъ.', profile_name) t)
       IS DISTINCT FROM ARRAY[true, false, true, false] THEN
        RAISE EXCEPTION 'Неверные признаки совпадения со словарём';
    END IF;

    FOREACH test_text IN ARRAY ARRAY[marked_text, 'даровъ даровъ.', 'а', '  ',
                                      U&'\0483', U&'а\0301\0483б', '123.'] LOOP
        IF NOT EXISTS (
            SELECT FROM cyrillic_segment.segment_tokens_manuscript_learned(test_text, profile_name)
            HAVING string_agg(token, '' ORDER BY start_pos) = test_text
                   AND bool_and(token = substr(test_text, start_pos, end_pos - start_pos + 1))
                   AND max(end_pos) = char_length(test_text) AND min(start_pos) = 1
        ) THEN
            RAISE EXCEPTION 'Модель изменила исходные символы или вернула неверные позиции';
        END IF;
    END LOOP;
END;
$$;
ROLLBACK;

SELECT 'Проверки модели границ 0.6.0 пройдены' AS result;
