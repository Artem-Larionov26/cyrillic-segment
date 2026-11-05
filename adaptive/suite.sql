CREATE OR REPLACE FUNCTION cyrillic_adaptive.run_suite_v1()
RETURNS bigint LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog,pg_temp
AS $$
DECLARE id bigint; fixed_name text; adaptive_name text; dataset_name text;
        initial_snapshot jsonb; after_snapshot jsonb; p record;
        fixed_id bigint; adaptive_id bigint; correction text; event_id integer:=0;
BEGIN
    -- Share the lock with the earlier experiment harness to avoid concurrent table-lock upgrades.
    PERFORM pg_advisory_xact_lock(17012006,hashtext('segmentation_experiments_v1'));
    IF to_regprocedure('cyrillic_segment.run_evaluation_fuzzy(text,text,text,integer,double precision,integer,integer)') IS NULL THEN
        RAISE EXCEPTION 'Нужно расширение cyrillic_segment 0.3.0'; END IF;
    IF NOT EXISTS(SELECT 1 FROM cyrillic_adaptive.pages_v1())
       OR EXISTS(SELECT 1 FROM cyrillic_adaptive.pages_v1() GROUP BY page_no HAVING count(*)>1)
       OR EXISTS(SELECT 1 FROM cyrillic_adaptive.pages_v1() GROUP BY input_text HAVING count(*)>1) THEN
        RAISE EXCEPTION 'Нужны непустая последовательность и разные номера/исходные строки страниц'; END IF;
    SELECT coalesce(jsonb_agg(jsonb_build_object('surface_form',w.surface_form,
        'initial_frequency',w.frequency,'learned_frequency',0) ORDER BY w.surface_form COLLATE "C"),'[]'::jsonb)
    INTO initial_snapshot FROM cyrillic_adaptive.training_words_v1() w;
    INSERT INTO cyrillic_adaptive.batches(suite_version,source_kind,parameters,initial_dictionary)
    VALUES('adaptive_synthetic_v1','synthetic',
      '{"mode":"exact","max_distance":0,"edit_penalty":6,"min_length":4,"candidate_limit":8}'::jsonb,
      initial_snapshot) RETURNING batch_id INTO id;
    fixed_name:='adaptive_v1_'||id||'_fixed'; adaptive_name:='adaptive_v1_'||id||'_learning';
    IF EXISTS(SELECT 1 FROM cyrillic_segment.dictionary d WHERE d.profile IN(fixed_name,adaptive_name))
       OR EXISTS(SELECT 1 FROM cyrillic_segment.corrections c WHERE c.profile IN(fixed_name,adaptive_name)) THEN
        RAISE EXCEPTION 'Служебные профили уже заняты'; END IF;
    UPDATE cyrillic_adaptive.batches SET fixed_profile=fixed_name,adaptive_profile=adaptive_name WHERE batch_id=id;
    INSERT INTO cyrillic_segment.dictionary(profile,surface_form,initial_frequency)
    SELECT v.profile,w.surface_form,w.frequency FROM cyrillic_adaptive.training_words_v1() w
    CROSS JOIN (VALUES(fixed_name),(adaptive_name)) v(profile);
    INSERT INTO cyrillic_adaptive.pages(batch_id,page_no,page_key,input_text,gold_tokens)
    SELECT id,v.page_no,v.page_key,v.input_text,v.gold_tokens FROM cyrillic_adaptive.pages_v1() v;
    FOR p IN SELECT * FROM cyrillic_adaptive.pages WHERE batch_id=id ORDER BY page_no LOOP
        dataset_name:='adaptive_v1_'||id||'_page_'||p.page_no;
        IF EXISTS(SELECT 1 FROM cyrillic_segment.evaluation_samples s WHERE s.dataset=dataset_name) THEN
            RAISE EXCEPTION 'Служебный набор уже занят: %',dataset_name; END IF;
        INSERT INTO cyrillic_segment.evaluation_samples(dataset,sample_key,input_text,gold_tokens)
        VALUES(dataset_name,p.page_key,p.input_text,p.gold_tokens);
        -- Both predictions and their metrics are saved BEFORE this page is confirmed.
        fixed_id:=cyrillic_segment.run_evaluation(dataset_name,fixed_name,'fixed_before_page_'||p.page_no);
        event_id:=event_id+1;
        INSERT INTO cyrillic_adaptive.events VALUES(id,event_id,p.page_no,'evaluate_fixed',fixed_id);
        adaptive_id:=cyrillic_segment.run_evaluation(dataset_name,adaptive_name,'adaptive_before_page_'||p.page_no);
        event_id:=event_id+1;
        INSERT INTO cyrillic_adaptive.events VALUES(id,event_id,p.page_no,'evaluate_adaptive',adaptive_id);
        correction:='expert/'||p.page_key;
        PERFORM cyrillic_segment.confirm_segmentation(correction,p.input_text,p.gold_tokens,adaptive_name);
        event_id:=event_id+1;
        INSERT INTO cyrillic_adaptive.events VALUES(id,event_id,p.page_no,'confirm_adaptive',NULL);
        SELECT coalesce(jsonb_agg(jsonb_build_object('surface_form',d.surface_form,
            'initial_frequency',d.initial_frequency,'learned_frequency',d.learned_frequency)
            ORDER BY d.surface_form COLLATE "C"),'[]'::jsonb)
        INTO after_snapshot FROM cyrillic_segment.dictionary d WHERE d.profile=adaptive_name;
        INSERT INTO cyrillic_adaptive.steps(batch_id,page_no,fixed_run_id,adaptive_run_id,correction_key,after_adaptive_dictionary)
        VALUES(id,p.page_no,fixed_id,adaptive_id,correction,after_snapshot);
    END LOOP;
    UPDATE cyrillic_adaptive.batches SET completed_at=clock_timestamp() WHERE batch_id=id;
    RETURN id;
END;
$$;
