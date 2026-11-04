\set ON_ERROR_STOP on
BEGIN;
DO $$
DECLARE r record; id bigint; id2 bigint; rejected boolean; saved text[];
BEGIN
    SELECT * INTO r FROM cyrillic_segment.compare_tokens('немой',ARRAY['не','мой'],ARRAY['немой']);
    IF r.true_positive <> 0 OR r.false_positive <> 1 OR r.false_negative <> 0
       OR r.extra_boundaries <> ARRAY[2] OR r.boundary_f1 <> 0 OR r.exact_match THEN
        RAISE EXCEPTION 'Extra boundary'; END IF;
    SELECT * INTO r FROM cyrillic_segment.compare_tokens('немой',ARRAY['немой'],ARRAY['не','мой']);
    IF r.missing_boundaries <> ARRAY[2] OR r.false_negative <> 1 OR r.boundary_f1 <> 0 THEN
        RAISE EXCEPTION 'Missing boundary'; END IF;
    SELECT * INTO r FROM cyrillic_segment.compare_tokens('абвгд',ARRAY['а','бв','гд'],ARRAY['а','б','вгд']);
    IF r.true_positive <> 1 OR r.false_positive <> 1 OR r.false_negative <> 1
       OR r.boundary_precision <> 0.5 OR r.boundary_recall <> 0.5 OR r.boundary_f1 <> 0.5 THEN
        RAISE EXCEPTION 'Mixed boundaries'; END IF;
    SELECT * INTO r FROM cyrillic_segment.compare_tokens('',ARRAY[]::text[],ARRAY[]::text[]);
    IF NOT r.exact_match OR r.boundary_f1 <> 1 THEN RAISE EXCEPTION 'Empty text'; END IF;
    SELECT * INTO r FROM cyrillic_segment.compare_tokens('градъ',ARRAY['градъ'],ARRAY['градъ']);
    IF r.true_positive <> 0 OR r.boundary_f1 <> 1 THEN RAISE EXCEPTION 'No internal boundaries'; END IF;
    IF cyrillic_segment.word_boundaries('ѣꙗа'||chr(769), ARRAY['ѣꙗ','а'||chr(769)]) <> ARRAY[2] THEN
        RAISE EXCEPTION 'Unicode positions'; END IF;
    IF cyrillic_segment.word_boundaries('аб', '[0:1]={а,б}'::text[]) <> ARRAY[1] THEN
        RAISE EXCEPTION 'Array lower bound'; END IF;
    rejected := false;
    BEGIN
        PERFORM cyrillic_segment.compare_tokens('аб',ARRAY['а','в'],ARRAY['аб']);
    EXCEPTION WHEN raise_exception THEN rejected := true; END;
    IF NOT rejected THEN RAISE EXCEPTION 'Changed input accepted'; END IF;
    rejected := false;
    BEGIN
        PERFORM cyrillic_segment.word_boundaries('аб',ARRAY['аб',NULL]);
    EXCEPTION WHEN raise_exception THEN rejected := true; END;
    IF NOT rejected THEN RAISE EXCEPTION 'Null token accepted'; END IF;
    rejected := false;
    BEGIN
        PERFORM cyrillic_segment.word_boundaries('аб',ARRAY[['а','б']]);
    EXCEPTION WHEN raise_exception THEN rejected := true; END;
    IF NOT rejected THEN RAISE EXCEPTION 'Multidimensional array accepted'; END IF;

    DELETE FROM cyrillic_segment.evaluation_samples WHERE dataset = '__quality_test__';
    DELETE FROM cyrillic_segment.corrections WHERE profile = '__quality_test__';
    DELETE FROM cyrillic_segment.dictionary WHERE profile = '__quality_test__';
    INSERT INTO cyrillic_segment.dictionary(profile,surface_form,initial_frequency)
    VALUES ('__quality_test__','не',10),('__quality_test__','мой',10),('__quality_test__','немой',1);
    PERFORM cyrillic_segment.import_samples('__quality_test__','[
      {"sample_key":"extra","input_text":"немой","gold_tokens":["немой"]},
      {"sample_key":"missing","input_text":"ѣꙗ","gold_tokens":["ѣ","ꙗ"]},
      {"sample_key":"one","input_text":"не","gold_tokens":["не"]}]'::jsonb);
    id := cyrillic_segment.run_evaluation('__quality_test__','__quality_test__','before');
    SELECT * INTO r FROM cyrillic_segment.evaluation_summary(id);
    IF r.sample_count <> 3 OR r.exact_count <> 1 OR r.false_positive <> 1 OR r.false_negative <> 1
       OR r.boundary_f1 <> 0 THEN RAISE EXCEPTION 'Micro summary before'; END IF;
    -- Gold data did not enter the dictionary.
    IF EXISTS (SELECT 1 FROM cyrillic_segment.dictionary WHERE profile='__quality_test__'
               AND surface_form='ѣ') THEN RAISE EXCEPTION 'Gold leakage'; END IF;
    SELECT predicted_tokens INTO saved FROM cyrillic_segment.evaluation_results
    WHERE run_id=id AND sample_key='extra';
    PERFORM cyrillic_segment.confirm_segmentation('training-'||i::text,'немой',ARRAY['немой'],'__quality_test__')
    FROM generate_series(1,3) AS g(i);
    PERFORM cyrillic_segment.confirm_segmentation('training-symbols','ѣꙗ',ARRAY['ѣ','ꙗ'],'__quality_test__');
    id2 := cyrillic_segment.run_evaluation('__quality_test__','__quality_test__','after');
    SELECT * INTO r FROM cyrillic_segment.evaluation_summary(id2);
    IF r.boundary_f1 <> 1 OR r.exact_count <> 3 THEN RAISE EXCEPTION 'Summary after'; END IF;
    IF saved IS DISTINCT FROM (SELECT predicted_tokens FROM cyrillic_segment.evaluation_results
                                WHERE run_id=id AND sample_key='extra') THEN
        RAISE EXCEPTION 'History overwritten'; END IF;
    IF (SELECT dictionary_snapshot FROM cyrillic_segment.evaluation_runs WHERE run_id=id)
       = (SELECT dictionary_snapshot FROM cyrillic_segment.evaluation_runs WHERE run_id=id2) THEN
        RAISE EXCEPTION 'Dictionary snapshot'; END IF;
    -- Unequal example lengths: micro F1 must use counts, not average example F1.
    PERFORM cyrillic_segment.import_samples('__quality_micro__','[
      {"sample_key":"a","input_text":"немой","gold_tokens":["не","мой"]},
      {"sample_key":"b","input_text":"не","gold_tokens":["не"]}]'::jsonb);
    id := cyrillic_segment.run_evaluation('__quality_micro__','__empty_profile__');
    SELECT * INTO r FROM cyrillic_segment.evaluation_summary(id);
    IF r.boundary_f1 <> 0 OR r.exact_rate <> 0.5 THEN RAISE EXCEPTION 'Micro not mean F1'; END IF;
    rejected := false;
    BEGIN
        PERFORM cyrillic_segment.import_samples('__invalid_batch__','[
          {"sample_key":"valid","input_text":"аб","gold_tokens":["аб"]},
          {"sample_key":"invalid","input_text":"аб","gold_tokens":["ав"]}]'::jsonb);
    EXCEPTION WHEN raise_exception THEN rejected := true; END;
    IF NOT rejected OR EXISTS(SELECT 1 FROM cyrillic_segment.evaluation_samples WHERE dataset='__invalid_batch__')
    THEN RAISE EXCEPTION 'Import must be atomic'; END IF;
    rejected := false;
    BEGIN
        PERFORM cyrillic_segment.run_evaluation('__does_not_exist__');
    EXCEPTION WHEN raise_exception THEN rejected := true; END;
    IF NOT rejected THEN RAISE EXCEPTION 'Empty dataset accepted'; END IF;
    RAISE NOTICE 'Проверки оценки качества пройдены';
END;
$$;
ROLLBACK;
