\set ON_ERROR_STOP on
CREATE EXTENSION IF NOT EXISTS cyrillic_segment;
BEGIN;
-- Tests run in a transaction and roll back all their data.
DELETE FROM cyrillic_segment.corrections WHERE profile = '__test__';
DELETE FROM cyrillic_segment.dictionary WHERE profile = '__test__';
DO $$
DECLARE a text[]; before_count bigint; after_count bigint; s text; r record; rejected boolean;
BEGIN
    a := cyrillic_segment.segment_text('', '__test__');
    IF a <> ARRAY[]::text[] THEN RAISE EXCEPTION 'Empty input'; END IF;
    a := cyrillic_segment.segment_text('ѣꙗградъ', '__test__');
    IF a <> ARRAY['ѣꙗградъ'] THEN RAISE EXCEPTION 'Unknown input'; END IF;
    INSERT INTO cyrillic_segment.dictionary(profile, surface_form, initial_frequency)
    VALUES ('__test__','он',10), ('__test__','увидел',5), ('__test__','лес',8);
    IF cyrillic_segment.segment_text('онувиделлес','__test__') <> ARRAY['он','увидел','лес'] THEN
        RAISE EXCEPTION 'Known segmentation';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM cyrillic_segment.segment_tokens('онградъ','__test__')
                   WHERE token = 'градъ' AND NOT known AND start_pos = 3 AND end_pos = 7) THEN
        RAISE EXCEPTION 'Unknown offsets';
    END IF;
    PERFORM cyrillic_segment.confirm_segmentation('line1','онградъ',ARRAY['он','градъ'],'__test__');
    IF cyrillic_segment.segment_text('градъон','__test__') <> ARRAY['градъ','он'] THEN
        RAISE EXCEPTION 'Learning';
    END IF;
    SELECT sum(learned_frequency) INTO before_count FROM cyrillic_segment.dictionary WHERE profile = '__test__';
    PERFORM cyrillic_segment.confirm_segmentation('line1','онградъ',ARRAY['он','градъ'],'__test__');
    SELECT sum(learned_frequency) INTO after_count FROM cyrillic_segment.dictionary WHERE profile = '__test__';
    IF before_count <> after_count THEN RAISE EXCEPTION 'Duplicate correction'; END IF;
    PERFORM cyrillic_segment.confirm_segmentation('line1','онградъ',ARRAY['онградъ'],'__test__');
    IF (SELECT learned_frequency FROM cyrillic_segment.dictionary
        WHERE profile = '__test__' AND surface_form = 'градъ') <> 0 THEN
        RAISE EXCEPTION 'Replacing correction';
    END IF;
    PERFORM cyrillic_segment.confirm_segmentation('line2','ѣꙗѣꙗ',ARRAY['ѣꙗ','ѣꙗ'],'__test__');
    IF (SELECT learned_frequency FROM cyrillic_segment.dictionary
        WHERE profile = '__test__' AND surface_form = 'ѣꙗ') <> 2 THEN
        RAISE EXCEPTION 'Repeated word count';
    END IF;
    -- Historical letters, combining marks, punctuation and whitespace survive unchanged.
    FOREACH s IN ARRAY ARRAY['ѣꙗѣꙗ', 'а' || chr(769) || 'он!', 'он лес', 'XYZ', 'онувиделлес'] LOOP
        SELECT string_agg(token, '' ORDER BY start_pos) INTO r
        FROM cyrillic_segment.segment_tokens(s,'__test__');
        IF r.string_agg IS DISTINCT FROM s THEN RAISE EXCEPTION 'Source preservation'; END IF;
    END LOOP;
    rejected := false;
    BEGIN
        PERFORM cyrillic_segment.confirm_segmentation('bad','он',ARRAY['она'],'__test__');
    EXCEPTION WHEN raise_exception THEN rejected := true;
    END;
    IF NOT rejected THEN RAISE EXCEPTION 'Must reject changed letters'; END IF;
    rejected := false;
    BEGIN
        PERFORM cyrillic_segment.confirm_segmentation('bad','он',ARRAY['он',NULL],'__test__');
    EXCEPTION WHEN raise_exception THEN rejected := true;
    END;
    IF NOT rejected THEN RAISE EXCEPTION 'Must reject null token'; END IF;
    IF cyrillic_segment.segment_text('градъон','__empty_profile__') <> ARRAY['градъон'] THEN
        RAISE EXCEPTION 'Profile isolation';
    END IF;
    -- Greedy longest-prefix would choose 'абв' and leave unknown 'г'; DP finds a complete path.
    INSERT INTO cyrillic_segment.dictionary(profile,surface_form,initial_frequency)
    VALUES ('__test__','абв',1), ('__test__','аб',1), ('__test__','вг',1);
    IF cyrillic_segment.segment_text('абвг','__test__') <> ARRAY['аб','вг'] THEN
        RAISE EXCEPTION 'Global path';
    END IF;
    RAISE NOTICE 'Все функциональные проверки пройдены';
END;
$$;
ROLLBACK;
