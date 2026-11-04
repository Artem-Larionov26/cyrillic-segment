-- Version 0.3: optional fuzzy segmentation. Exact APIs remain compatible.
CREATE INDEX dictionary_profile_length_idx ON cyrillic_segment.dictionary
    (profile, (char_length(surface_form)));

CREATE FUNCTION cyrillic_segment.edit_distance_with_limit(p_left text, p_right text, p_limit integer DEFAULT 1)
RETURNS integer LANGUAGE plpgsql IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    n integer; m integer; prev integer[]; curr integer[];
    i integer; j integer; lo integer; hi integer; row_min integer; cost integer;
BEGIN
    IF p_left IS NULL OR p_right IS NULL OR p_limit IS NULL OR p_limit NOT BETWEEN 0 AND 2 THEN
        RAISE EXCEPTION 'Укажите две строки и предел расстояния от 0 до 2';
    END IF;
    n := char_length(p_left); m := char_length(p_right);
    IF n > 66 OR m > 66 THEN RAISE EXCEPTION 'Расстояние вычисляется для строк до 66 символов'; END IF;
    IF abs(n-m) > p_limit THEN RETURN p_limit+1; END IF;
    IF n = 0 THEN RETURN least(m,p_limit+1); END IF;
    IF m = 0 THEN RETURN least(n,p_limit+1); END IF;
    prev := ARRAY(SELECT s FROM generate_series(0,m) s);
    FOR i IN 1..n LOOP
        curr := array_fill(p_limit+1, ARRAY[m+1]); curr[1] := i;
        lo := greatest(1,i-p_limit); hi := least(m,i+p_limit);
        row_min := curr[1];
        FOR j IN lo..hi LOOP
            cost := CASE WHEN substr(p_left,i,1) = substr(p_right,j,1) THEN 0 ELSE 1 END;
            curr[j+1] := least(prev[j+1]+1,curr[j]+1,prev[j]+cost);
            row_min := least(row_min,curr[j+1]);
        END LOOP;
        IF row_min > p_limit THEN RETURN p_limit+1; END IF;
        prev := curr;
    END LOOP;
    RETURN least(prev[m+1],p_limit+1);
END;
$$;

CREATE FUNCTION cyrillic_segment._validate_fuzzy_options(
    p_profile text, p_max_distance integer, p_edit_penalty double precision,
    p_min_length integer, p_candidate_limit integer)
RETURNS void LANGUAGE plpgsql IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    IF p_profile IS NULL OR p_profile = '' OR p_max_distance IS NULL
       OR p_max_distance NOT BETWEEN 0 AND 2 OR p_edit_penalty IS NULL
       OR NOT (p_edit_penalty > 0 AND p_edit_penalty < 'Infinity'::double precision)
       OR p_min_length IS NULL OR p_min_length NOT BETWEEN 4 AND 64
       OR p_candidate_limit IS NULL OR p_candidate_limit NOT BETWEEN 1 AND 64 THEN
        RAISE EXCEPTION 'Нужен профиль; distance=0..2, конечный penalty>0, min_length=4..64, candidate_limit=1..64';
    END IF;
END;
$$;

-- Explicit character ranges avoid dependence on database LC_CTYPE.
-- Cyrillic letters in supported blocks and ASCII letters only; combining signs are excluded.
CREATE FUNCTION cyrillic_segment._is_fuzzy_word(p_text text)
RETURNS boolean LANGUAGE sql IMMUTABLE STRICT
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT p_text COLLATE "C" ~ '^[A-Za-zЀ-ҁҊ-ԯꙀ-ꙮꙿ-ꚝᲀ-᲏]+$';
$$;

CREATE FUNCTION cyrillic_segment.find_similar_forms(
    p_token text, p_profile text DEFAULT 'default', p_max_distance integer DEFAULT 1,
    p_min_length integer DEFAULT 4, p_candidate_limit integer DEFAULT 8)
RETURNS TABLE(dictionary_form text, edit_distance integer, frequency double precision)
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE n integer;
BEGIN
    PERFORM cyrillic_segment._validate_fuzzy_options(p_profile,p_max_distance,6.0,p_min_length,p_candidate_limit);
    IF p_token IS NULL OR char_length(p_token) NOT BETWEEN 1 AND 66 THEN
        RAISE EXCEPTION 'Для поиска нужна непустая строка до 66 символов';
    END IF;
    n := char_length(p_token);
    -- An exact entry protects the same span from replacement by a frequent neighbour.
    RETURN QUERY SELECT d.surface_form,0,d.initial_frequency::double precision+d.learned_frequency
        FROM cyrillic_segment.dictionary d WHERE d.profile=p_profile AND d.surface_form=p_token
        AND d.initial_frequency::numeric+d.learned_frequency>0;
    IF FOUND OR p_max_distance=0 OR n<p_min_length OR NOT cyrillic_segment._is_fuzzy_word(p_token) THEN RETURN; END IF;
    RETURN QUERY
    SELECT c.form,c.distance,c.freq FROM (
        SELECT d.surface_form AS form,
               cyrillic_segment.edit_distance_with_limit(p_token,d.surface_form,p_max_distance) AS distance,
               d.initial_frequency::double precision+d.learned_frequency AS freq
        FROM cyrillic_segment.dictionary d
        WHERE d.profile=p_profile AND d.initial_frequency::numeric+d.learned_frequency>0
          AND char_length(d.surface_form) BETWEEN greatest(p_min_length,n-p_max_distance) AND n+p_max_distance
          AND cyrillic_segment._is_fuzzy_word(d.surface_form)
        OFFSET 0
    ) c
    WHERE c.distance BETWEEN 1 AND p_max_distance
      AND 4*c.distance <= least(n,char_length(c.form))
    ORDER BY c.distance,c.freq DESC,c.form COLLATE "C" LIMIT p_candidate_limit;
END;
$$;

CREATE FUNCTION cyrillic_segment.segment_tokens_fuzzy(
    p_input text, p_profile text DEFAULT 'default', p_max_distance integer DEFAULT 1,
    p_edit_penalty double precision DEFAULT 6.0, p_min_length integer DEFAULT 4,
    p_candidate_limit integer DEFAULT 8)
RETURNS TABLE(token text,start_pos integer,end_pos integer,match_kind text,dictionary_form text,edit_distance integer)
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    n integer; max_len integer; total_weight double precision; dict_size integer;
    costs double precision[]; previous integer[]; forms text[]; distances integer[];
    i integer; j integer; k integer; span_len integer; r record; c record; word text;
    candidate_cost double precision; comparisons bigint:=0;
    starts integer[]:=ARRAY[]::integer[]; ends integer[]:=ARRAY[]::integer[];
    path_forms text[]:=ARRAY[]::text[]; path_distances integer[]:=ARRAY[]::integer[];
    pending_start integer:=NULL; pending_end integer;
BEGIN
    PERFORM cyrillic_segment._validate_fuzzy_options(
        p_profile,p_max_distance,p_edit_penalty,p_min_length,p_candidate_limit);
    IF p_input IS NULL THEN RAISE EXCEPTION 'Исходный текст не может быть NULL'; END IF;
    IF p_max_distance=0 THEN
        RETURN QUERY SELECT t.token,t.start_pos,t.end_pos,
            CASE WHEN t.known THEN 'exact' ELSE 'unknown' END,
            CASE WHEN t.known THEN t.token ELSE NULL END,
            CASE WHEN t.known THEN 0 ELSE NULL END
        FROM cyrillic_segment.segment_tokens(p_input,p_profile) t;
        RETURN;
    END IF;
    n:=char_length(p_input);
    IF n>256 THEN RAISE EXCEPTION 'Нечёткий прототип принимает до 256 символов; exact-режим — до 2000'; END IF;
    IF n=0 THEN RETURN; END IF;
    SELECT count(*),coalesce(max(char_length(d.surface_form)),1),
        coalesce(sum(d.initial_frequency::double precision+d.learned_frequency+1),0)+1
    INTO dict_size,max_len,total_weight FROM cyrillic_segment.dictionary d
    WHERE d.profile=p_profile AND d.initial_frequency::numeric+d.learned_frequency>0;
    IF dict_size>2000 THEN RAISE EXCEPTION 'Нечёткий прототип допускает до 2000 активных словоформ в профиле'; END IF;
    costs:=array_fill('Infinity'::double precision,ARRAY[n+1]); costs[1]:=0;
    previous:=array_fill(0,ARRAY[n+1]); forms:=array_fill(NULL::text,ARRAY[n+1]);
    distances:=array_fill(NULL::integer,ARRAY[n+1]);
    FOR i IN 0..n-1 LOOP
        candidate_cost:=costs[i+1]+ln(total_weight)+10;
        IF candidate_cost<costs[i+2] THEN
            costs[i+2]:=candidate_cost; previous[i+2]:=i; forms[i+2]:=NULL; distances[i+2]:=NULL;
        END IF;
        FOR span_len IN 1..least(max_len+p_max_distance,n-i) LOOP
            word:=substr(p_input,i+1,span_len);
            -- Conservative computational budget counts eligible pairs before fuzzy filtering.
            -- Exceeding it is an explicit error, never silent truncation of the dictionary.
            IF span_len>=p_min_length AND cyrillic_segment._is_fuzzy_word(word)
               AND NOT EXISTS (SELECT 1 FROM cyrillic_segment.dictionary d
                   WHERE d.profile=p_profile AND d.surface_form=word
                   AND d.initial_frequency::numeric+d.learned_frequency>0) THEN
                SELECT count(*) INTO k FROM cyrillic_segment.dictionary d
                WHERE d.profile=p_profile AND d.initial_frequency::numeric+d.learned_frequency>0
                AND char_length(d.surface_form) BETWEEN greatest(p_min_length,span_len-p_max_distance) AND span_len+p_max_distance;
                comparisons:=comparisons+k;
                IF comparisons>50000 THEN
                    RAISE EXCEPTION 'Превышен бюджет 50000 пар: сократите фрагмент или используйте exact-режим';
                END IF;
            END IF;
            FOR c IN SELECT * FROM cyrillic_segment.find_similar_forms(
                word,p_profile,p_max_distance,p_min_length,p_candidate_limit) LOOP
                j:=i+span_len;
                candidate_cost:=costs[i+1]+ln(total_weight)-ln(c.frequency+1)+p_edit_penalty*c.edit_distance;
                IF candidate_cost<costs[j+1] THEN
                    costs[j+1]:=candidate_cost; previous[j+1]:=i;
                    forms[j+1]:=c.dictionary_form; distances[j+1]:=c.edit_distance;
                END IF;
            END LOOP;
        END LOOP;
    END LOOP;
    j:=n;
    WHILE j>0 LOOP
        i:=previous[j+1]; starts:=array_prepend(i+1,starts); ends:=array_prepend(j,ends);
        path_forms:=array_prepend(forms[j+1],path_forms);
        path_distances:=array_prepend(distances[j+1],path_distances); j:=i;
    END LOOP;
    FOR k IN 1..cardinality(starts) LOOP
        IF path_forms[k] IS NULL THEN
            IF pending_start IS NULL THEN pending_start:=starts[k]; END IF;
            pending_end:=ends[k];
        ELSE
            IF pending_start IS NOT NULL THEN
                token:=substr(p_input,pending_start,pending_end-pending_start+1);
                start_pos:=pending_start; end_pos:=pending_end;
                match_kind:='unknown'; dictionary_form:=NULL; edit_distance:=NULL;
                RETURN NEXT; pending_start:=NULL;
            END IF;
            token:=substr(p_input,starts[k],ends[k]-starts[k]+1);
            start_pos:=starts[k]; end_pos:=ends[k]; dictionary_form:=path_forms[k];
            edit_distance:=path_distances[k]; match_kind:=CASE WHEN edit_distance=0 THEN 'exact' ELSE 'fuzzy' END;
            RETURN NEXT;
        END IF;
    END LOOP;
    IF pending_start IS NOT NULL THEN
        token:=substr(p_input,pending_start,pending_end-pending_start+1);
        start_pos:=pending_start; end_pos:=pending_end;
        match_kind:='unknown'; dictionary_form:=NULL; edit_distance:=NULL; RETURN NEXT;
    END IF;
END;
$$;

CREATE FUNCTION cyrillic_segment.segment_text_fuzzy(
    p_input text, p_profile text DEFAULT 'default', p_max_distance integer DEFAULT 1,
    p_edit_penalty double precision DEFAULT 6.0,p_min_length integer DEFAULT 4,p_candidate_limit integer DEFAULT 8)
RETURNS text[] LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT coalesce(array_agg(t.token ORDER BY t.start_pos),ARRAY[]::text[])
    FROM cyrillic_segment.segment_tokens_fuzzy(
        p_input,p_profile,p_max_distance,p_edit_penalty,p_min_length,p_candidate_limit) t;
$$;

ALTER TABLE cyrillic_segment.evaluation_runs ADD COLUMN parameters jsonb NOT NULL DEFAULT '{"mode":"exact"}'::jsonb;
-- Old exact API supplies an explicit target list (now that evaluation_results will grow).
ALTER TABLE cyrillic_segment.evaluation_results ADD COLUMN token_details jsonb NOT NULL DEFAULT '[]'::jsonb;
CREATE FUNCTION cyrillic_segment._run_evaluation_with_options(
    p_dataset text,p_profile text,p_label text,p_max_distance integer,
    p_edit_penalty double precision,p_min_length integer,p_candidate_limit integer)
RETURNS bigint LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE id bigint;
BEGIN
    PERFORM cyrillic_segment._validate_fuzzy_options(
        p_profile,p_max_distance,p_edit_penalty,p_min_length,p_candidate_limit);
    IF p_dataset IS NULL OR p_label IS NULL THEN RAISE EXCEPTION 'Нужны набор и подпись запуска'; END IF;
    LOCK TABLE cyrillic_segment.evaluation_samples IN SHARE MODE;
    LOCK TABLE cyrillic_segment.dictionary IN SHARE MODE;
    IF NOT EXISTS (SELECT 1 FROM cyrillic_segment.evaluation_samples s WHERE s.dataset=p_dataset) THEN
        RAISE EXCEPTION 'Набор % не существует или пуст',p_dataset;
    END IF;
    INSERT INTO cyrillic_segment.evaluation_runs(dataset,profile,label,algorithm_version,dictionary_snapshot,parameters)
    SELECT p_dataset,p_profile,p_label,'0.3.0',coalesce(jsonb_agg(
        jsonb_build_object('surface_form',d.surface_form,'initial_frequency',d.initial_frequency,
                          'learned_frequency',d.learned_frequency) ORDER BY d.surface_form COLLATE "C"),'[]'::jsonb),
        jsonb_build_object('mode',CASE WHEN p_max_distance=0 THEN 'exact' ELSE 'fuzzy' END,
                          'max_distance',p_max_distance,'edit_penalty',p_edit_penalty,
                          'min_length',p_min_length,'candidate_limit',p_candidate_limit)
    FROM cyrillic_segment.dictionary d WHERE d.profile=p_profile RETURNING run_id INTO id;
    INSERT INTO cyrillic_segment.evaluation_results(
        run_id,sample_key,input_text,predicted_tokens,gold_tokens,true_positive,false_positive,false_negative,
        boundary_precision,boundary_recall,boundary_f1,extra_boundaries,missing_boundaries,exact_match,token_details)
    SELECT id,s.sample_key,s.input_text,pred.tokens,s.gold_tokens,
        m.true_positive,m.false_positive,m.false_negative,m.boundary_precision,m.boundary_recall,m.boundary_f1,
        m.extra_boundaries,m.missing_boundaries,m.exact_match,pred.details
    FROM cyrillic_segment.evaluation_samples s
    CROSS JOIN LATERAL (
        SELECT coalesce(array_agg(t.token ORDER BY t.start_pos),ARRAY[]::text[]) AS tokens,
               coalesce(jsonb_agg(to_jsonb(t) ORDER BY t.start_pos),'[]'::jsonb) AS details
        FROM cyrillic_segment.segment_tokens_fuzzy(
            s.input_text,p_profile,p_max_distance,p_edit_penalty,p_min_length,p_candidate_limit) t
        OFFSET 0
    ) pred
    CROSS JOIN LATERAL cyrillic_segment.compare_tokens(s.input_text,pred.tokens,s.gold_tokens) m
    WHERE s.dataset=p_dataset;
    RETURN id;
END;
$$;

CREATE OR REPLACE FUNCTION cyrillic_segment.run_evaluation(
    p_dataset text,p_profile text DEFAULT 'default',p_label text DEFAULT '')
RETURNS bigint LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    RETURN cyrillic_segment._run_evaluation_with_options(p_dataset,p_profile,p_label,0,6.0,4,8);
END;
$$;

CREATE FUNCTION cyrillic_segment.run_evaluation_fuzzy(
    p_dataset text,p_profile text DEFAULT 'default',p_label text DEFAULT '',p_max_distance integer DEFAULT 1,
    p_edit_penalty double precision DEFAULT 6.0,p_min_length integer DEFAULT 4,p_candidate_limit integer DEFAULT 8)
RETURNS bigint LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
BEGIN
    RETURN cyrillic_segment._run_evaluation_with_options(
        p_dataset,p_profile,p_label,p_max_distance,p_edit_penalty,p_min_length,p_candidate_limit);
END;
$$;
