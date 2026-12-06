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
