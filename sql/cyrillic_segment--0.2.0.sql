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
