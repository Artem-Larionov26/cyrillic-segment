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
