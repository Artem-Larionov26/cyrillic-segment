CREATE SCHEMA IF NOT EXISTS cyrillic_adaptive;
CREATE TABLE IF NOT EXISTS cyrillic_adaptive.batches (
    batch_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    suite_version text NOT NULL,
    source_kind text NOT NULL CHECK(source_kind='synthetic'),
    parameters jsonb NOT NULL,
    fixed_profile text UNIQUE,
    adaptive_profile text UNIQUE,
    initial_dictionary jsonb NOT NULL,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    completed_at timestamptz
);
CREATE TABLE IF NOT EXISTS cyrillic_adaptive.pages (
    batch_id bigint NOT NULL REFERENCES cyrillic_adaptive.batches(batch_id),
    page_no integer NOT NULL CHECK(page_no>0),
    page_key text NOT NULL,
    input_text text NOT NULL,
    gold_tokens text[] NOT NULL,
    PRIMARY KEY(batch_id,page_no),
    UNIQUE(batch_id,page_key),
    CHECK(cyrillic_segment.word_boundaries(input_text,gold_tokens) IS NOT NULL)
);
CREATE TABLE IF NOT EXISTS cyrillic_adaptive.steps (
    batch_id bigint NOT NULL,
    page_no integer NOT NULL,
    fixed_run_id bigint NOT NULL UNIQUE REFERENCES cyrillic_segment.evaluation_runs(run_id),
    adaptive_run_id bigint NOT NULL UNIQUE REFERENCES cyrillic_segment.evaluation_runs(run_id),
    correction_key text NOT NULL,
    after_adaptive_dictionary jsonb NOT NULL,
    PRIMARY KEY(batch_id,page_no),
    FOREIGN KEY(batch_id,page_no) REFERENCES cyrillic_adaptive.pages(batch_id,page_no)
);
CREATE TABLE IF NOT EXISTS cyrillic_adaptive.events (
    batch_id bigint NOT NULL,
    event_no integer NOT NULL,
    page_no integer NOT NULL,
    phase text NOT NULL CHECK(phase IN ('evaluate_fixed','evaluate_adaptive','confirm_adaptive')),
    run_id bigint REFERENCES cyrillic_segment.evaluation_runs(run_id),
    PRIMARY KEY(batch_id,event_no),
    UNIQUE(batch_id,page_no,phase),
    FOREIGN KEY(batch_id,page_no) REFERENCES cyrillic_adaptive.pages(batch_id,page_no)
);

CREATE OR REPLACE VIEW cyrillic_adaptive.page_summary AS
SELECT st.batch_id,st.page_no,p.page_key,arm.arm,arm.run_id,
       m.true_positive,m.false_positive,m.false_negative,m.boundary_precision,m.boundary_recall,m.boundary_f1,
       m.exact_count,m.sample_count,
       coalesce(stats.unknown_chars,0)::bigint AS unknown_chars,
       coalesce(stats.fuzzy_tokens,0)::bigint AS fuzzy_tokens
FROM cyrillic_adaptive.steps st
JOIN cyrillic_adaptive.pages p ON p.batch_id=st.batch_id AND p.page_no=st.page_no
CROSS JOIN LATERAL (VALUES('fixed',st.fixed_run_id),('adaptive',st.adaptive_run_id)) arm(arm,run_id)
CROSS JOIN LATERAL cyrillic_segment.evaluation_summary(arm.run_id) m
CROSS JOIN LATERAL (
    SELECT sum(char_length(t.value->>'token')) FILTER(WHERE t.value->>'match_kind'='unknown') AS unknown_chars,
           count(*) FILTER(WHERE t.value->>'match_kind'='fuzzy') AS fuzzy_tokens
    FROM cyrillic_segment.evaluation_results e
    CROSS JOIN LATERAL jsonb_array_elements(e.token_details) t
    WHERE e.run_id=arm.run_id
) stats;

CREATE OR REPLACE VIEW cyrillic_adaptive.cumulative_summary AS
SELECT s.*,
       CASE WHEN tp+fp=0 THEN CASE WHEN tp+fn=0 THEN 1.0 ELSE 0.0 END
            ELSE tp::double precision/(tp+fp) END AS boundary_precision,
       CASE WHEN tp+fn=0 THEN CASE WHEN tp+fp=0 THEN 1.0 ELSE 0.0 END
            ELSE tp::double precision/(tp+fn) END AS boundary_recall,
       CASE WHEN 2*tp+fp+fn=0 THEN 1.0 ELSE 2.0*tp/(2*tp+fp+fn) END AS boundary_f1
FROM (
    SELECT batch_id,page_no,arm,
           sum(true_positive) OVER w AS tp,sum(false_positive) OVER w AS fp,
           sum(false_negative) OVER w AS fn,sum(exact_count) OVER w AS exact_count,
           sum(sample_count) OVER w AS sample_count,
           sum(unknown_chars) OVER w AS unknown_chars
    FROM cyrillic_adaptive.page_summary
    WINDOW w AS (PARTITION BY batch_id,arm ORDER BY page_no ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW)
) s;
