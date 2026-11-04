\set ON_ERROR_STOP on
BEGIN;
DO $$
DECLARE r record; id bigint; before_id bigint; after_id bigint; harm_exact bigint; harm_fuzzy bigint;
        a text[]; src text; before_count bigint; rejected boolean; s text; option_sql text;
BEGIN
    DELETE FROM cyrillic_segment.evaluation_samples WHERE dataset IN ('__fuzzy__','__fuzzy_risk__');
    DELETE FROM cyrillic_segment.corrections WHERE profile IN ('__fuzzy__','__fuzzy_risk__');
    DELETE FROM cyrillic_segment.dictionary WHERE profile IN ('__fuzzy__','__fuzzy_risk__');
    INSERT INTO cyrillic_segment.dictionary(profile,surface_form,initial_frequency) VALUES
      ('__fuzzy__','градъ',10),('__fuzzy__','храмъ',10),('__fuzzy__','он',5);
    IF cyrillic_segment.edit_distance_with_limit('гратъ','градъ',1)<>1
       OR cyrillic_segment.edit_distance_with_limit('граъ','градъ',1)<>1
       OR cyrillic_segment.edit_distance_with_limit('граадъ','градъ',1)<>1
       OR cyrillic_segment.edit_distance_with_limit('абвг','абгв',1)<>2 THEN
        RAISE EXCEPTION 'Edit operations'; END IF;
    SELECT * INTO r FROM cyrillic_segment.find_similar_forms('гратъ','__fuzzy__');
    IF r.dictionary_form IS DISTINCT FROM 'градъ' OR r.edit_distance<>1 THEN
        RAISE EXCEPTION 'Candidate lookup'; END IF;
    IF EXISTS(SELECT 1 FROM cyrillic_segment.find_similar_forms('онъ','__fuzzy__')) THEN
        RAISE EXCEPTION 'Short word must not fuzzy-match'; END IF;
    IF EXISTS(SELECT 1 FROM cyrillic_segment.find_similar_forms('гра!ъ','__fuzzy__')) THEN
        RAISE EXCEPTION 'Punctuation must not fuzzy-match'; END IF;
    IF (SELECT count(*) FROM cyrillic_segment.find_similar_forms('градъ','__fuzzy__'))<>1 THEN
        RAISE EXCEPTION 'Exact span protected'; END IF;
    a:=cyrillic_segment.segment_text_fuzzy('гратъхрамь','__fuzzy__');
    IF a<>ARRAY['гратъ','храмь'] THEN RAISE EXCEPTION 'Fuzzy path: %',a; END IF;
    IF cyrillic_segment.segment_text_fuzzy('граъхрамъ','__fuzzy__')<>ARRAY['граъ','храмъ']
       OR cyrillic_segment.segment_text_fuzzy('граадъхрамъ','__fuzzy__')<>ARRAY['граадъ','храмъ'] THEN
        RAISE EXCEPTION 'Insertion/deletion path'; END IF;
    INSERT INTO cyrillic_segment.dictionary(profile,surface_form,initial_frequency) VALUES
      ('__candidates__','градъ',10),('__candidates__','гратъ',20),('__candidates__','гравъ',0);
    SELECT * INTO r FROM cyrillic_segment.find_similar_forms('гравъ','__candidates__',1,4,1);
    IF r.dictionary_form IS DISTINCT FROM 'гратъ' THEN RAISE EXCEPTION 'Candidate cap/frequency/inactive form'; END IF;
    INSERT INTO cyrillic_segment.dictionary(profile,surface_form,initial_frequency)
    VALUES ('__candidates__','гравъ',1) ON CONFLICT(profile,surface_form) DO UPDATE SET initial_frequency=1;
    SELECT * INTO r FROM cyrillic_segment.find_similar_forms('гравъ','__candidates__');
    IF r.dictionary_form IS DISTINCT FROM 'гравъ' OR r.edit_distance<>0 THEN
        RAISE EXCEPTION 'Exact must protect its span'; END IF;
    INSERT INTO cyrillic_segment.dictionary(profile,surface_form,initial_frequency)
    VALUES ('__distance2__','абвгдежз',1);
    IF EXISTS(SELECT 1 FROM cyrillic_segment.find_similar_forms('абвгдекл','__distance2__',1))
       OR NOT EXISTS(SELECT 1 FROM cyrillic_segment.find_similar_forms('абвгдекл','__distance2__',2)
                     WHERE edit_distance=2 AND dictionary_form='абвгдежз') THEN
        RAISE EXCEPTION 'Two-edit option'; END IF;
    IF cyrillic_segment.segment_text_fuzzy('абвгдекл','__distance2__',2)<>ARRAY['абвгдекл']
       OR NOT EXISTS(SELECT 1 FROM cyrillic_segment.segment_tokens_fuzzy('абвгдекл','__distance2__',2)
                     WHERE match_kind='fuzzy' AND edit_distance=2) THEN
        RAISE EXCEPTION 'Two-edit path metadata'; END IF;
    IF (SELECT count(*) FROM cyrillic_segment.segment_tokens_fuzzy('гратъхрамь','__fuzzy__')
        WHERE match_kind='fuzzy' AND edit_distance=1)<>2 THEN RAISE EXCEPTION 'Match metadata'; END IF;
    FOREACH src IN ARRAY ARRAY['гратъхрамь','граъхрамъ','граадъхрамъ','градъхрамъ','он!гратъ',
                               'а'||chr(769)||'гратъ', 'гратъ храмь','😀гратъ','', 'он'] LOOP
        SELECT coalesce(string_agg(token,'' ORDER BY start_pos),'') INTO s
        FROM cyrillic_segment.segment_tokens_fuzzy(src,'__fuzzy__');
        IF s IS DISTINCT FROM src THEN RAISE EXCEPTION 'Lost input: %',src; END IF;
        IF cyrillic_segment.segment_text_fuzzy(src,'__fuzzy__',0)
           IS DISTINCT FROM cyrillic_segment.segment_text(src,'__fuzzy__') THEN
            RAISE EXCEPTION 'Disabled fuzzy differs from exact'; END IF;
        IF EXISTS(SELECT 1 FROM cyrillic_segment.segment_tokens_fuzzy(src,'__fuzzy__') t
                  WHERE t.token<>substr(src,t.start_pos,t.end_pos-t.start_pos+1)) THEN
            RAISE EXCEPTION 'Wrong offsets'; END IF;
    END LOOP;
    SELECT count(*) INTO before_count FROM cyrillic_segment.dictionary WHERE profile='__fuzzy__';
    PERFORM cyrillic_segment.segment_text_fuzzy('гратъхрамь','__fuzzy__');
    IF before_count<>(SELECT count(*) FROM cyrillic_segment.dictionary WHERE profile='__fuzzy__') THEN
        RAISE EXCEPTION 'Fuzzy search trained automatically'; END IF;
    PERFORM cyrillic_segment.import_samples('__fuzzy__','[
      {"sample_key":"known","input_text":"градъхрамъ","gold_tokens":["градъ","храмъ"]},
      {"sample_key":"variants","input_text":"гратъхрамь","gold_tokens":["гратъ","храмь"]},
      {"sample_key":"unknown","input_text":"домъ","gold_tokens":["домъ"]}]'::jsonb);
    before_id:=cyrillic_segment.run_evaluation('__fuzzy__','__fuzzy__','exact');
    after_id:=cyrillic_segment.run_evaluation_fuzzy('__fuzzy__','__fuzzy__','fuzzy');
    SELECT * INTO r FROM cyrillic_segment.evaluation_summary(before_id);
    IF r.true_positive<>1 OR r.false_negative<>1 OR abs(r.boundary_f1-2.0/3)>1e-12 THEN
        RAISE EXCEPTION 'Exact benchmark'; END IF;
    SELECT * INTO r FROM cyrillic_segment.evaluation_summary(after_id);
    IF r.boundary_f1<>1 OR r.exact_count<>3 THEN RAISE EXCEPTION 'Fuzzy benchmark'; END IF;
    IF (SELECT parameters->>'mode' FROM cyrillic_segment.evaluation_runs WHERE run_id=after_id)<>'fuzzy'
       OR (SELECT jsonb_array_length(token_details) FROM cyrillic_segment.evaluation_results
           WHERE run_id=after_id AND sample_key='variants')<>2 THEN
        RAISE EXCEPTION 'Evaluation metadata'; END IF;
    PERFORM cyrillic_segment.confirm_segmentation('variants','гратъхрамь',ARRAY['гратъ','храмь'],'__fuzzy__');
    IF EXISTS(SELECT 1 FROM cyrillic_segment.segment_tokens_fuzzy('гратъхрамь','__fuzzy__')
               WHERE match_kind<>'exact') THEN RAISE EXCEPTION 'Confirmed variant must become exact'; END IF;
    IF (SELECT predicted_tokens FROM cyrillic_segment.evaluation_results
        WHERE run_id=before_id AND sample_key='variants')<>ARRAY['гратъхрамь'] THEN
        RAISE EXCEPTION 'Old prediction overwritten'; END IF;

    -- Deliberate negative control: a fictional single-word place name.
    INSERT INTO cyrillic_segment.dictionary(profile,surface_form,initial_frequency) VALUES
      ('__fuzzy_risk__','сѣверо',10),('__fuzzy_risk__','градь',10);
    PERFORM cyrillic_segment.import_samples('__fuzzy_risk__','[
      {"sample_key":"name","input_text":"североградъ","gold_tokens":["североградъ"]}]'::jsonb);
    harm_exact:=cyrillic_segment.run_evaluation('__fuzzy_risk__','__fuzzy_risk__');
    harm_fuzzy:=cyrillic_segment.run_evaluation_fuzzy('__fuzzy_risk__','__fuzzy_risk__');
    SELECT * INTO r FROM cyrillic_segment.evaluation_summary(harm_exact);
    IF r.boundary_f1<>1 THEN RAISE EXCEPTION 'Risk baseline'; END IF;
    SELECT * INTO r FROM cyrillic_segment.evaluation_summary(harm_fuzzy);
    IF r.false_positive<1 OR r.boundary_f1<>0 THEN RAISE EXCEPTION 'Negative control failed'; END IF;
    IF cyrillic_segment.segment_text_fuzzy(repeat('а',2000),'__empty__',0)<>ARRAY[repeat('а',2000)] THEN
        RAISE EXCEPTION 'Exact length compatibility'; END IF;
    FOREACH option_sql IN ARRAY ARRAY[
      $q$SELECT cyrillic_segment.segment_text_fuzzy(NULL)$q$,
      $q$SELECT cyrillic_segment.segment_text_fuzzy('гратъ','__fuzzy__',3)$q$,
      $q$SELECT cyrillic_segment.segment_text_fuzzy('гратъ','__fuzzy__',1,'NaN'::float8)$q$,
      $q$SELECT cyrillic_segment.segment_text_fuzzy('гратъ','__fuzzy__',1,'Infinity'::float8)$q$,
      $q$SELECT cyrillic_segment.segment_text_fuzzy('гратъ','__fuzzy__',1,0)$q$,
      $q$SELECT cyrillic_segment.segment_text_fuzzy('гратъ','__fuzzy__',1,6,3)$q$,
      $q$SELECT cyrillic_segment.segment_text_fuzzy('гратъ','__fuzzy__',1,6,4,0)$q$,
      $q$SELECT cyrillic_segment.segment_text_fuzzy(repeat('а',257))$q$
    ] LOOP
        rejected:=false;
        BEGIN EXECUTE option_sql; EXCEPTION WHEN raise_exception THEN rejected:=true; END;
        IF NOT rejected THEN RAISE EXCEPTION 'Invalid option accepted: %',option_sql; END IF;
    END LOOP;
    INSERT INTO cyrillic_segment.dictionary(profile,surface_form,initial_frequency)
    SELECT '__oversize__','слово'||g::text,1 FROM generate_series(1,2001) g;
    rejected:=false;
    BEGIN PERFORM cyrillic_segment.segment_text_fuzzy('гратъ','__oversize__');
    EXCEPTION WHEN raise_exception THEN rejected:=true; END;
    IF NOT rejected THEN RAISE EXCEPTION 'Dictionary limit'; END IF;
    RAISE NOTICE 'Проверки нечёткого режима пройдены';
END;
$$;
ROLLBACK;
