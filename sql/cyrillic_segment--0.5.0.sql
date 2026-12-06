-- Version 0.1: exact word forms, unigram dynamic programming, expert feedback.
CREATE TABLE cyrillic_segment.dictionary (
    profile text NOT NULL,
    surface_form text COLLATE "C" NOT NULL CHECK (char_length(surface_form) BETWEEN 1 AND 64),
    initial_frequency bigint NOT NULL DEFAULT 0 CHECK (initial_frequency >= 0),
    learned_frequency bigint NOT NULL DEFAULT 0 CHECK (learned_frequency >= 0),
    PRIMARY KEY (profile, surface_form)
);
CREATE TABLE cyrillic_segment.corrections (
    profile text NOT NULL,
    document_key text NOT NULL,
    original_text text NOT NULL,
    tokens text[] NOT NULL,
    updated_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (profile, document_key)
);
SELECT pg_catalog.pg_extension_config_dump('cyrillic_segment.dictionary', '');
SELECT pg_catalog.pg_extension_config_dump('cyrillic_segment.corrections', '');

CREATE FUNCTION cyrillic_segment.segment_tokens(p_input text, p_profile text DEFAULT 'default')
RETURNS TABLE(token text, start_pos integer, end_pos integer, known boolean)
LANGUAGE plpgsql STABLE STRICT
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    n integer := char_length(p_input);
    max_len integer;
    total_weight double precision;
    costs double precision[];
    previous integer[];
    matched boolean[];
    i integer; j integer; k integer;
    candidate_cost double precision;
    r record;
    out_tokens text[] := ARRAY[]::text[];
    out_starts integer[] := ARRAY[]::integer[];
    out_ends integer[] := ARRAY[]::integer[];
    out_known boolean[] := ARRAY[]::boolean[];
    pending text := ''; pending_start integer; pending_end integer;
BEGIN
    IF n > 2000 THEN
        RAISE EXCEPTION 'Прототип принимает не более 2000 символов за один вызов';
    END IF;
    IF n = 0 THEN RETURN; END IF;
    SELECT coalesce(max(char_length(d.surface_form)), 1),
           coalesce(sum(d.initial_frequency::double precision + d.learned_frequency + 1), 0) + 1
    INTO max_len, total_weight
    FROM cyrillic_segment.dictionary d
    WHERE d.profile = p_profile AND d.initial_frequency + d.learned_frequency > 0;
    -- Index 1 corresponds to an empty prefix; index n+1 to the complete input.
    costs := array_fill('Infinity'::double precision, ARRAY[n + 1]);
    previous := array_fill(0, ARRAY[n + 1]);
    matched := array_fill(false, ARRAY[n + 1]);
    costs[1] := 0;
    FOR i IN 0..n-1 LOOP
        -- Unknown character remains in the result. Its penalty scales with vocabulary size.
        candidate_cost := costs[i+1] + ln(total_weight) + 10;
        IF candidate_cost < costs[i+2] THEN
            costs[i+2] := candidate_cost; previous[i+2] := i; matched[i+2] := false;
        END IF;
        FOR r IN
            SELECT d.surface_form, d.initial_frequency::double precision + d.learned_frequency AS freq
            FROM cyrillic_segment.dictionary d
            WHERE d.profile = p_profile AND d.initial_frequency + d.learned_frequency > 0
              AND d.surface_form = ANY(ARRAY(
                  SELECT substr(p_input, i+1, s.len)
                  FROM generate_series(1, least(max_len, n-i)) AS s(len)))
            ORDER BY char_length(d.surface_form) DESC, d.surface_form COLLATE "C"
        LOOP
            j := i + char_length(r.surface_form);
            candidate_cost := costs[i+1] + ln(total_weight) - ln(r.freq + 1);
            IF candidate_cost < costs[j+1] THEN
                costs[j+1] := candidate_cost; previous[j+1] := i; matched[j+1] := true;
            END IF;
        END LOOP;
    END LOOP;
    j := n;
    WHILE j > 0 LOOP
        i := previous[j+1];
        out_tokens := array_prepend(substr(p_input, i+1, j-i), out_tokens);
        out_starts := array_prepend(i+1, out_starts);
        out_ends := array_prepend(j, out_ends);
        out_known := array_prepend(matched[j+1], out_known);
        j := i;
    END LOOP;
    -- Join adjacent unknown characters; retain original 1-based character offsets.
    FOR k IN 1..cardinality(out_tokens) LOOP
        IF NOT out_known[k] THEN
            IF pending = '' THEN pending_start := out_starts[k]; END IF;
            pending := pending || out_tokens[k]; pending_end := out_ends[k];
        ELSE
            IF pending <> '' THEN
                token := pending; start_pos := pending_start; end_pos := pending_end; known := false;
                RETURN NEXT; pending := '';
            END IF;
            token := out_tokens[k]; start_pos := out_starts[k]; end_pos := out_ends[k]; known := true;
            RETURN NEXT;
        END IF;
    END LOOP;
    IF pending <> '' THEN
        token := pending; start_pos := pending_start; end_pos := pending_end; known := false;
        RETURN NEXT;
    END IF;
END;
$$;

CREATE FUNCTION cyrillic_segment.segment_text(p_input text, p_profile text DEFAULT 'default')
RETURNS text[] LANGUAGE sql STABLE STRICT
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT coalesce(array_agg(t.token ORDER BY t.start_pos), ARRAY[]::text[])
    FROM cyrillic_segment.segment_tokens(p_input, p_profile) t;
$$;

CREATE FUNCTION cyrillic_segment.confirm_segmentation(
    p_document_key text, p_input text, p_tokens text[], p_profile text DEFAULT 'default')
RETURNS void LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE old_tokens text[]; r record;
BEGIN
    IF p_document_key IS NULL OR p_document_key = '' OR p_input IS NULL OR p_profile IS NULL
       OR p_profile = '' OR p_tokens IS NULL THEN
        RAISE EXCEPTION 'Нужно указать профиль, ключ фрагмента, исходный текст и массив слов';
    END IF;
    IF cardinality(p_tokens) = 0 OR array_ndims(p_tokens) <> 1
       OR EXISTS (SELECT 1 FROM unnest(p_tokens) t WHERE t IS NULL OR char_length(t) NOT BETWEEN 1 AND 64
                  OR t ~ '[[:space:]]') THEN
        RAISE EXCEPTION 'Слова должны быть непустыми, без пробелов, длиной не более 64 символов';
    END IF;
    IF array_to_string(p_tokens, '') <> p_input THEN
        RAISE EXCEPTION 'Объединение слов должно точно совпадать с исходным текстом';
    END IF;
    -- Serialize corrections within the profile, including concurrent first inserts.
    PERFORM pg_advisory_xact_lock(17012006, hashtext(p_profile));
    SELECT c.tokens INTO old_tokens FROM cyrillic_segment.corrections c
    WHERE c.profile = p_profile AND c.document_key = p_document_key;
    IF old_tokens IS NOT NULL THEN
        FOR r IN SELECT t AS form, count(*) AS occurrences FROM unnest(old_tokens) t GROUP BY t LOOP
            UPDATE cyrillic_segment.dictionary d
            SET learned_frequency = d.learned_frequency - r.occurrences
            WHERE d.profile = p_profile AND d.surface_form = r.form;
        END LOOP;
    END IF;
    FOR r IN SELECT t AS form, count(*) AS occurrences FROM unnest(p_tokens) t GROUP BY t LOOP
        INSERT INTO cyrillic_segment.dictionary AS d(profile, surface_form, learned_frequency)
        VALUES (p_profile, r.form, r.occurrences)
        ON CONFLICT (profile, surface_form) DO UPDATE
        SET learned_frequency = d.learned_frequency + EXCLUDED.learned_frequency;
    END LOOP;
    INSERT INTO cyrillic_segment.corrections(profile, document_key, original_text, tokens)
    VALUES (p_profile, p_document_key, p_input, p_tokens)
    ON CONFLICT (profile, document_key) DO UPDATE
    SET original_text = EXCLUDED.original_text, tokens = EXCLUDED.tokens, updated_at = clock_timestamp();
END;
$$;

-- Additive migration: original dictionary, corrections and segmenter remain unchanged.
CREATE FUNCTION cyrillic_segment.word_boundaries(p_input text, p_tokens text[])
RETURNS integer[] LANGUAGE plpgsql IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE result integer[] := ARRAY[]::integer[]; t text; pos integer := 0;
BEGIN
    IF p_input IS NULL OR p_tokens IS NULL THEN
        RAISE EXCEPTION 'Текст и массив слов не могут быть NULL';
    END IF;
    IF cardinality(p_tokens) > 0 THEN
        IF array_ndims(p_tokens) <> 1 OR EXISTS (
            SELECT 1 FROM unnest(p_tokens) x WHERE x IS NULL OR x = '') THEN
            RAISE EXCEPTION 'Нужен одномерный массив непустых слов без NULL';
        END IF;
    END IF;
    IF array_to_string(p_tokens, '') IS DISTINCT FROM p_input THEN
        RAISE EXCEPTION 'Объединение слов должно точно совпадать с исходным текстом';
    END IF;
    FOREACH t IN ARRAY p_tokens LOOP
        pos := pos + char_length(t);
        IF pos < char_length(p_input) THEN result := array_append(result, pos); END IF;
    END LOOP;
    RETURN result;
END;
$$;

CREATE FUNCTION cyrillic_segment.compare_tokens(p_input text, p_predicted text[], p_gold text[])
RETURNS TABLE (
    true_positive integer, false_positive integer, false_negative integer,
    boundary_precision double precision, boundary_recall double precision, boundary_f1 double precision,
    extra_boundaries integer[], missing_boundaries integer[], exact_match boolean
) LANGUAGE plpgsql IMMUTABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE predicted integer[]; gold integer[]; pc integer; gc integer;
BEGIN
    predicted := cyrillic_segment.word_boundaries(p_input, p_predicted);
    gold := cyrillic_segment.word_boundaries(p_input, p_gold);
    SELECT coalesce(array_agg(x ORDER BY x), ARRAY[]::integer[]) INTO extra_boundaries
    FROM unnest(predicted) x WHERE NOT (x = ANY(gold));
    SELECT coalesce(array_agg(x ORDER BY x), ARRAY[]::integer[]) INTO missing_boundaries
    FROM unnest(gold) x WHERE NOT (x = ANY(predicted));
    pc := cardinality(predicted); gc := cardinality(gold);
    false_positive := cardinality(extra_boundaries);
    false_negative := cardinality(missing_boundaries);
    true_positive := pc - false_positive;
    boundary_precision := CASE WHEN pc = 0 THEN CASE WHEN gc = 0 THEN 1.0 ELSE 0.0 END
                              ELSE true_positive::double precision / pc END;
    boundary_recall := CASE WHEN gc = 0 THEN CASE WHEN pc = 0 THEN 1.0 ELSE 0.0 END
                           ELSE true_positive::double precision / gc END;
    boundary_f1 := CASE WHEN pc + gc = 0 THEN 1.0
                       ELSE 2.0 * true_positive / (pc + gc) END;
    exact_match := (false_positive = 0 AND false_negative = 0);
    RETURN NEXT;
END;
$$;

CREATE TABLE cyrillic_segment.evaluation_samples (
    dataset text NOT NULL CHECK (dataset <> ''),
    sample_key text NOT NULL CHECK (sample_key <> ''),
    input_text text NOT NULL CHECK (char_length(input_text) <= 2000),
    gold_tokens text[] NOT NULL,
    PRIMARY KEY (dataset, sample_key),
    CHECK (cyrillic_segment.word_boundaries(input_text, gold_tokens) IS NOT NULL)
);
CREATE TABLE cyrillic_segment.evaluation_runs (
    run_id bigint GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
    dataset text NOT NULL,
    profile text NOT NULL,
    label text NOT NULL,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    algorithm_version text NOT NULL DEFAULT '0.2.0',
    dictionary_snapshot jsonb NOT NULL
);
CREATE TABLE cyrillic_segment.evaluation_results (
    run_id bigint NOT NULL REFERENCES cyrillic_segment.evaluation_runs(run_id) ON DELETE CASCADE,
    sample_key text NOT NULL,
    input_text text NOT NULL,
    predicted_tokens text[] NOT NULL,
    gold_tokens text[] NOT NULL,
    true_positive integer NOT NULL,
    false_positive integer NOT NULL,
    false_negative integer NOT NULL,
    boundary_precision double precision NOT NULL,
    boundary_recall double precision NOT NULL,
    boundary_f1 double precision NOT NULL,
    extra_boundaries integer[] NOT NULL,
    missing_boundaries integer[] NOT NULL,
    exact_match boolean NOT NULL,
    PRIMARY KEY (run_id, sample_key)
);
SELECT pg_catalog.pg_extension_config_dump('cyrillic_segment.evaluation_samples', '');
SELECT pg_catalog.pg_extension_config_dump('cyrillic_segment.evaluation_runs', '');
SELECT pg_catalog.pg_extension_config_dump('cyrillic_segment.evaluation_results', '');

CREATE FUNCTION cyrillic_segment.import_samples(p_dataset text, p_samples jsonb)
RETURNS integer LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE item jsonb; key text; src text; tokens text[]; imported integer := 0;
BEGIN
    IF p_dataset IS NULL OR p_dataset = '' OR p_samples IS NULL
       OR jsonb_typeof(p_samples) <> 'array' THEN
        RAISE EXCEPTION 'Нужны имя набора и JSON-массив примеров';
    END IF;
    FOR item IN SELECT value FROM jsonb_array_elements(p_samples) LOOP
        IF jsonb_typeof(item) <> 'object'
           OR jsonb_typeof(item->'sample_key') IS DISTINCT FROM 'string'
           OR jsonb_typeof(item->'input_text') IS DISTINCT FROM 'string'
           OR jsonb_typeof(item->'gold_tokens') IS DISTINCT FROM 'array' THEN
            RAISE EXCEPTION 'Пример должен содержать sample_key, input_text и gold_tokens';
        END IF;
        IF EXISTS (SELECT 1 FROM jsonb_array_elements(item->'gold_tokens') x
                   WHERE jsonb_typeof(x) <> 'string') THEN
            RAISE EXCEPTION 'gold_tokens должен содержать только строки';
        END IF;
        key := item->>'sample_key'; src := item->>'input_text';
        SELECT coalesce(array_agg(value ORDER BY ord), ARRAY[]::text[]) INTO tokens
        FROM jsonb_array_elements_text(item->'gold_tokens') WITH ORDINALITY AS x(value, ord);
        -- No UPSERT: duplicate keys are likely a data-preparation mistake.
        INSERT INTO cyrillic_segment.evaluation_samples(dataset, sample_key, input_text, gold_tokens)
        VALUES (p_dataset, key, src, tokens);
        imported := imported + 1;
    END LOOP;
    RETURN imported;
END;
$$;

CREATE FUNCTION cyrillic_segment.run_evaluation(
    p_dataset text, p_profile text DEFAULT 'default', p_label text DEFAULT '')
RETURNS bigint LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE id bigint;
BEGIN
    IF p_dataset IS NULL OR p_profile IS NULL OR p_profile = '' OR p_label IS NULL THEN
        RAISE EXCEPTION 'Укажите набор, профиль и подпись запуска';
    END IF;
    -- Keep inputs and dictionary consistent throughout the run, including direct SQL writes.
    -- Locks last until the surrounding transaction ends; use short transactions.
    LOCK TABLE cyrillic_segment.evaluation_samples IN SHARE MODE;
    LOCK TABLE cyrillic_segment.dictionary IN SHARE MODE;
    IF NOT EXISTS (SELECT 1 FROM cyrillic_segment.evaluation_samples s WHERE s.dataset = p_dataset) THEN
        RAISE EXCEPTION 'Набор % не существует или пуст', p_dataset;
    END IF;
    INSERT INTO cyrillic_segment.evaluation_runs(dataset, profile, label, dictionary_snapshot)
    SELECT p_dataset, p_profile, p_label, coalesce(jsonb_agg(
        jsonb_build_object('surface_form', d.surface_form,
                           'initial_frequency', d.initial_frequency,
                           'learned_frequency', d.learned_frequency)
        ORDER BY d.surface_form COLLATE "C"), '[]'::jsonb)
    FROM cyrillic_segment.dictionary d WHERE d.profile = p_profile
    RETURNING run_id INTO id;
    INSERT INTO cyrillic_segment.evaluation_results
    SELECT id, s.sample_key, s.input_text, pred.tokens, s.gold_tokens,
           m.true_positive, m.false_positive, m.false_negative,
           m.boundary_precision, m.boundary_recall, m.boundary_f1,
           m.extra_boundaries, m.missing_boundaries, m.exact_match
    FROM cyrillic_segment.evaluation_samples s
    CROSS JOIN LATERAL (SELECT cyrillic_segment.segment_text(s.input_text, p_profile) AS tokens
                        OFFSET 0) pred
    CROSS JOIN LATERAL cyrillic_segment.compare_tokens(s.input_text, pred.tokens, s.gold_tokens) m
    WHERE s.dataset = p_dataset;
    RETURN id;
END;
$$;

CREATE FUNCTION cyrillic_segment.evaluation_summary(p_run_id bigint)
RETURNS TABLE (
    sample_count bigint, exact_count bigint, exact_rate double precision,
    true_positive bigint, false_positive bigint, false_negative bigint,
    boundary_precision double precision, boundary_recall double precision, boundary_f1 double precision
) LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE pc bigint; gc bigint;
BEGIN
    IF p_run_id IS NULL OR NOT EXISTS (
        SELECT 1 FROM cyrillic_segment.evaluation_runs r WHERE r.run_id = p_run_id) THEN
        RAISE EXCEPTION 'Запуск оценки % не найден', p_run_id;
    END IF;
    SELECT count(*), count(*) FILTER (WHERE r.exact_match),
           coalesce(sum(r.true_positive),0)::bigint,
           coalesce(sum(r.false_positive),0)::bigint,
           coalesce(sum(r.false_negative),0)::bigint
    INTO sample_count, exact_count, true_positive, false_positive, false_negative
    FROM cyrillic_segment.evaluation_results r WHERE r.run_id = p_run_id;
    IF sample_count = 0 THEN RAISE EXCEPTION 'Запуск не содержит результатов'; END IF;
    exact_rate := exact_count::double precision / sample_count;
    pc := true_positive + false_positive; gc := true_positive + false_negative;
    boundary_precision := CASE WHEN pc = 0 THEN CASE WHEN gc = 0 THEN 1.0 ELSE 0.0 END
                              ELSE true_positive::double precision / pc END;
    boundary_recall := CASE WHEN gc = 0 THEN CASE WHEN pc = 0 THEN 1.0 ELSE 0.0 END
                           ELSE true_positive::double precision / gc END;
    boundary_f1 := CASE WHEN pc + gc = 0 THEN 1.0
                       ELSE 2.0 * true_positive / (pc + gc) END;
    RETURN NEXT;
END;
$$;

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

-- Manuscript segmentation and reviewable dictionary observations.
CREATE FUNCTION cyrillic_segment._is_manuscript_mark(p_character text)
RETURNS boolean LANGUAGE sql IMMUTABLE STRICT
SET search_path = pg_catalog, pg_temp
AS $$
    SELECT p_character COLLATE "C" ~
           U&'^[\0300-\036F\0483-\0489\2DE0-\2DFF\A66F\A674-\A67D\A69E-\A69F\FE2E-\FE2F]$';
$$;

CREATE FUNCTION cyrillic_segment.segment_tokens_manuscript(
    p_input text, p_profile text DEFAULT 'default')
RETURNS TABLE(token text, start_pos integer, end_pos integer, known boolean)
LANGUAGE sql STABLE STRICT
SET search_path = pg_catalog, pg_temp
AS $$
    WITH marked AS (
        SELECT t.*,
               t.known AND char_length(t.token) = 1
                   AND lag(t.known) OVER w IS FALSE
                   AND lead(t.known) OVER w IS FALSE AS short_match
        FROM cyrillic_segment.segment_tokens(p_input, p_profile) t
        WINDOW w AS (ORDER BY t.start_pos)
    ), boundaries AS (
        SELECT m.*,
               CASE WHEN m.short_match OR lag(m.short_match, 1, false) OVER w
                         OR (m.start_pos > 1 AND cyrillic_segment._is_manuscript_mark(left(m.token, 1)))
                    THEN 0 ELSE 1 END AS starts_group
        FROM marked m
        WINDOW w AS (ORDER BY m.start_pos)
    ), grouped AS (
        SELECT b.*, sum(b.starts_group) OVER (
                   ORDER BY b.start_pos ROWS UNBOUNDED PRECEDING
               ) AS group_no
        FROM boundaries b
    )
    SELECT string_agg(g.token, '' ORDER BY g.start_pos), min(g.start_pos), max(g.end_pos),
           count(*) = 1 AND bool_and(g.known)
    FROM grouped g
    GROUP BY g.group_no
    ORDER BY min(g.start_pos);
$$;

CREATE TABLE cyrillic_segment.candidate_observations (
    profile text NOT NULL CHECK (profile <> ''),
    document_key text COLLATE "C" NOT NULL CHECK (document_key <> ''),
    surface_form text COLLATE "C" NOT NULL CHECK (char_length(surface_form) BETWEEN 4 AND 64),
    occurrences integer NOT NULL CHECK (occurrences > 0),
    PRIMARY KEY (profile, document_key, surface_form)
);
SELECT pg_catalog.pg_extension_config_dump('cyrillic_segment.candidate_observations', '');

CREATE VIEW cyrillic_segment.dictionary_candidates WITH (security_invoker = true) AS
SELECT o.profile, o.surface_form, count(*) AS document_count, sum(o.occurrences) AS occurrences
FROM cyrillic_segment.candidate_observations o
WHERE NOT EXISTS (
    SELECT 1 FROM cyrillic_segment.corrections c
    WHERE c.profile = o.profile AND c.document_key COLLATE "C" = o.document_key
)
AND NOT EXISTS (
    SELECT 1 FROM cyrillic_segment.dictionary d
    WHERE d.profile = o.profile AND d.surface_form = o.surface_form
      AND (d.initial_frequency > 0 OR d.learned_frequency > 0)
)
GROUP BY o.profile, o.surface_form;

CREATE FUNCTION cyrillic_segment.collect_candidates(
    p_document_key text, p_input text, p_profile text DEFAULT 'default')
RETURNS integer LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE candidate_count integer;
BEGIN
    IF p_document_key IS NULL OR p_document_key = '' OR p_input IS NULL
       OR p_profile IS NULL OR p_profile = '' THEN
        RAISE EXCEPTION 'Укажите профиль, ключ фрагмента и исходный текст';
    END IF;

    -- Use the same profile lock as confirm_segmentation.
    PERFORM pg_advisory_xact_lock(17012006, hashtext(p_profile));
    IF EXISTS (
        SELECT 1 FROM cyrillic_segment.corrections c
        WHERE c.profile = p_profile AND c.document_key COLLATE "C" = p_document_key
    ) THEN
        RETURN 0;
    END IF;

    -- Each visit replaces the observations for this document and profile.
    DELETE FROM cyrillic_segment.candidate_observations o
    WHERE o.profile = p_profile AND o.document_key = p_document_key;

    INSERT INTO cyrillic_segment.candidate_observations(profile, document_key, surface_form, occurrences)
    SELECT p_profile, p_document_key, t.token COLLATE "C", count(*)::integer
    FROM cyrillic_segment.segment_tokens_manuscript(p_input, p_profile) t
    WHERE NOT t.known AND char_length(t.token) BETWEEN 4 AND 64
      AND NOT cyrillic_segment._is_manuscript_mark(left(t.token, 1))
      AND NOT EXISTS (
          SELECT 1 FROM regexp_split_to_table(t.token, '') AS c(character)
          WHERE NOT (cyrillic_segment._is_fuzzy_word(c.character)
                     OR cyrillic_segment._is_manuscript_mark(c.character))
      )
      AND NOT EXISTS (
          SELECT 1 FROM cyrillic_segment.dictionary d
          WHERE d.profile = p_profile AND d.surface_form = t.token
            AND (d.initial_frequency > 0 OR d.learned_frequency > 0)
      )
    GROUP BY t.token COLLATE "C";

    GET DIAGNOSTICS candidate_count = ROW_COUNT;
    RETURN candidate_count;
END;
$$;

-- A fitted model stores counts for each neighbouring pair and is independent of the dictionary.
CREATE TABLE cyrillic_segment.manuscript_boundary_models (
    name text COLLATE "C" PRIMARY KEY CHECK (btrim(name) <> ''),
    training_fragments integer NOT NULL CHECK (training_fragments > 0),
    pair_counts jsonb NOT NULL CHECK (jsonb_typeof(pair_counts) = 'object' AND pair_counts <> '{}'::jsonb)
);
SELECT pg_catalog.pg_extension_config_dump('cyrillic_segment.manuscript_boundary_models', '');

CREATE FUNCTION cyrillic_segment._manuscript_letter_gaps(p_input text)
RETURNS TABLE(break_pos integer, letter_pair text)
LANGUAGE sql IMMUTABLE STRICT
SET search_path = pg_catalog, pg_temp
AS $$
    WITH letters AS (
        SELECT x.pos, c.character, lead(x.pos) OVER w AS next_pos,
               lead(c.character) OVER w AS next_character
        FROM generate_series(1, char_length(p_input)) AS x(pos)
        CROSS JOIN LATERAL (VALUES (substr(p_input, x.pos, 1))) AS c(character)
        WHERE NOT cyrillic_segment._is_manuscript_mark(c.character)
        WINDOW w AS (ORDER BY x.pos)
    )
    SELECT l.next_pos - 1, (l.character || l.next_character) COLLATE "C"
    FROM letters l
    WHERE cyrillic_segment._is_fuzzy_word(l.character)
      AND cyrillic_segment._is_fuzzy_word(l.next_character);
$$;

CREATE FUNCTION cyrillic_segment.fit_manuscript_boundary_model(p_name text, p_fragments jsonb)
RETURNS integer
LANGUAGE plpgsql VOLATILE
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    fragment_count integer;
    pair_counts jsonb;
BEGIN
    IF p_name IS NULL OR btrim(p_name) = '' OR p_fragments IS NULL
       OR jsonb_typeof(p_fragments) <> 'array' THEN
        RAISE EXCEPTION 'A model name and a JSON array of token arrays are required' USING ERRCODE = '22023';
    END IF;
    fragment_count := jsonb_array_length(p_fragments);
    IF fragment_count = 0 OR EXISTS (
        SELECT 1 FROM jsonb_array_elements(p_fragments) AS f(fragment)
        WHERE CASE WHEN jsonb_typeof(f.fragment) = 'array' THEN jsonb_array_length(f.fragment) = 0
                   ELSE true END
    ) THEN
        RAISE EXCEPTION 'Training fragments must be nonempty token arrays' USING ERRCODE = '22023';
    END IF;
    IF EXISTS (
        SELECT 1 FROM jsonb_array_elements(p_fragments) AS f(fragment)
        CROSS JOIN LATERAL jsonb_array_elements(f.fragment) AS t(token)
        WHERE jsonb_typeof(t.token) <> 'string' OR t.token #>> '{}' = ''
              OR (t.token #>> '{}') ~ '[[:space:]]'
    ) THEN
        RAISE EXCEPTION 'Training tokens must be nonempty strings without whitespace' USING ERRCODE = '22023';
    END IF;

    WITH fragments AS (
        SELECT t.tokens, array_to_string(t.tokens, '') AS input_text
        FROM jsonb_array_elements(p_fragments) AS f(fragment)
        CROSS JOIN LATERAL (
            SELECT array_agg(w.token ORDER BY w.position) AS tokens
            FROM jsonb_array_elements_text(f.fragment) WITH ORDINALITY AS w(token, position)
        ) t
    ), counts AS (
        SELECT g.letter_pair COLLATE "C" AS letter_pair, count(*) AS observations,
               count(*) FILTER (WHERE g.break_pos = ANY(f.boundaries)) AS at_word_boundary
        FROM (
            SELECT a.input_text, cyrillic_segment.word_boundaries(a.input_text, a.tokens) AS boundaries
            FROM fragments a
        ) f
        CROSS JOIN LATERAL cyrillic_segment._manuscript_letter_gaps(f.input_text) g
        GROUP BY g.letter_pair COLLATE "C"
    )
    SELECT jsonb_object_agg(c.letter_pair, jsonb_build_array(c.observations, c.at_word_boundary))
    INTO pair_counts FROM counts c;

    IF pair_counts IS NULL THEN
        RAISE EXCEPTION 'Training data contain no usable letter pairs' USING ERRCODE = '22023';
    END IF;
    INSERT INTO cyrillic_segment.manuscript_boundary_models AS m(name, training_fragments, pair_counts)
    VALUES (p_name, fragment_count, pair_counts)
    ON CONFLICT (name) DO UPDATE
    SET training_fragments = EXCLUDED.training_fragments, pair_counts = EXCLUDED.pair_counts;
    RETURN fragment_count;
END;
$$;

CREATE FUNCTION cyrillic_segment.segment_tokens_manuscript_filtered(p_input text, p_profile text, p_model text)
RETURNS TABLE(token text, start_pos integer, end_pos integer, known boolean)
LANGUAGE plpgsql STABLE STRICT
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE counts jsonb;
BEGIN
    SELECT m.pair_counts INTO counts
    FROM cyrillic_segment.manuscript_boundary_models m WHERE m.name = p_model;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Manuscript boundary model % does not exist', p_model USING ERRCODE = '22023';
    END IF;

    RETURN QUERY
    WITH scored_edges AS (
        SELECT g.break_pos, (p.counts ->> 0)::numeric AS observations,
               (p.counts ->> 1)::numeric AS at_word_boundary
        FROM cyrillic_segment._manuscript_letter_gaps(p_input) g
        CROSS JOIN LATERAL (VALUES (counts -> g.letter_pair)) p(counts)
    ), grouped AS (
        SELECT t.*, count(*) FILTER (
                   WHERE e.observations IS NULL OR e.observations < 5
                      OR (e.at_word_boundary + 1) / (e.observations + 2) > 0.20
               ) OVER (ORDER BY t.start_pos ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING) AS group_no
        FROM cyrillic_segment.segment_tokens_manuscript(p_input, p_profile) t
        LEFT JOIN scored_edges e ON e.break_pos = t.end_pos
    )
    SELECT string_agg(g.token, '' ORDER BY g.start_pos), min(g.start_pos), max(g.end_pos),
           count(*) = 1 AND bool_and(g.known)
    FROM grouped g
    GROUP BY g.group_no
    ORDER BY min(g.start_pos);
END;
$$;
