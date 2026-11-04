CREATE OR REPLACE FUNCTION cyrillic_experiments.run_suite_v1()
RETURNS bigint LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE id bigint; profile_name text; dev_dataset text; test_dataset text;
        cfg record; winner text; started timestamptz; evaluation_id bigint;
BEGIN
    -- Serializes this harness before writes; evaluation locks last to transaction end.
    PERFORM pg_advisory_xact_lock(17012006,hashtext('segmentation_experiments_v1'));
    IF to_regprocedure('cyrillic_segment.run_evaluation_fuzzy(text,text,text,integer,double precision,integer,integer)') IS NULL THEN
        RAISE EXCEPTION 'Нужно установить cyrillic_segment 0.3.0'; END IF;
    IF EXISTS (SELECT 1 FROM cyrillic_experiments.cases_v1() GROUP BY input_text HAVING count(*)>1) THEN
        RAISE EXCEPTION 'Обнаружены повторяющиеся исходные строки dev/test'; END IF;
    INSERT INTO cyrillic_experiments.batches(suite_version,selection_rule,source_kind)
    VALUES ('synthetic_v1','dev F1 DESC, exact_rate DESC, fuzzy_tokens ASC, priority ASC','synthetic')
    RETURNING batch_id INTO id;
    profile_name:='experiment_v1_'||id::text;
    dev_dataset:=profile_name||'_dev'; test_dataset:=profile_name||'_test';
    -- Refuse collision instead of resetting or mixing user data.
    IF EXISTS(SELECT 1 FROM cyrillic_segment.dictionary d WHERE d.profile=profile_name)
       OR EXISTS(SELECT 1 FROM cyrillic_segment.corrections c WHERE c.profile=profile_name)
       OR EXISTS(SELECT 1 FROM cyrillic_segment.evaluation_samples s WHERE s.dataset IN (dev_dataset,test_dataset)) THEN
        RAISE EXCEPTION 'Служебные имена эксперимента уже заняты: %',profile_name; END IF;
    UPDATE cyrillic_experiments.batches SET profile=profile_name WHERE batch_id=id;
    INSERT INTO cyrillic_segment.dictionary(profile,surface_form,initial_frequency)
    SELECT profile_name,w.surface_form,w.frequency FROM cyrillic_experiments.training_words_v1() w;
    INSERT INTO cyrillic_experiments.cases(batch_id,split,sample_key,category,input_text,gold_tokens)
    SELECT id,c.split,c.sample_key,c.category,c.input_text,c.gold_tokens FROM cyrillic_experiments.cases_v1() c;
    INSERT INTO cyrillic_segment.evaluation_samples(dataset,sample_key,input_text,gold_tokens)
    SELECT CASE WHEN c.split='dev' THEN dev_dataset ELSE test_dataset END,c.sample_key,c.input_text,c.gold_tokens
    FROM cyrillic_experiments.cases c WHERE c.batch_id=id;
    -- Only dev scores are available at selection time. No confirmation/training calls.
    FOR cfg IN SELECT * FROM cyrillic_experiments.configs_v1() ORDER BY priority LOOP
        started:=clock_timestamp();
        evaluation_id:=cyrillic_segment.run_evaluation_fuzzy(dev_dataset,profile_name,cfg.config_name,
            cfg.max_distance,cfg.edit_penalty,cfg.min_length,cfg.candidate_limit);
        INSERT INTO cyrillic_experiments.trials(batch_id,split,config_name,config_priority,run_id,elapsed_ms)
        VALUES(id,'dev',cfg.config_name,cfg.priority,evaluation_id,
               1000*extract(epoch FROM clock_timestamp()-started));
    END LOOP;
    SELECT s.config_name INTO winner FROM cyrillic_experiments.trial_summary s
    WHERE s.batch_id=id AND s.split='dev'
    ORDER BY s.boundary_f1 DESC,s.exact_rate DESC,s.fuzzy_tokens ASC,s.config_priority LIMIT 1;
    UPDATE cyrillic_experiments.batches SET selected_config=winner WHERE batch_id=id;
    -- Test only the baseline and the selected configuration, never the full grid.
    FOR cfg IN SELECT * FROM cyrillic_experiments.configs_v1()
               WHERE config_name IN ('exact',winner) ORDER BY priority LOOP
        started:=clock_timestamp();
        evaluation_id:=cyrillic_segment.run_evaluation_fuzzy(test_dataset,profile_name,cfg.config_name,
            cfg.max_distance,cfg.edit_penalty,cfg.min_length,cfg.candidate_limit);
        INSERT INTO cyrillic_experiments.trials(batch_id,split,config_name,config_priority,run_id,elapsed_ms)
        VALUES(id,'test',cfg.config_name,cfg.priority,evaluation_id,
               1000*extract(epoch FROM clock_timestamp()-started));
    END LOOP;
    UPDATE cyrillic_experiments.batches SET completed_at=clock_timestamp() WHERE batch_id=id;
    RETURN id;
END;
$$;
