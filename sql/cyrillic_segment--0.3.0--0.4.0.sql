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
