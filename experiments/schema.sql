-- Experimental harness outside the extension. Does not upgrade or replace 0.3.0.
CREATE SCHEMA IF NOT EXISTS cyrillic_experiments;
CREATE TABLE IF NOT EXISTS cyrillic_experiments.batches (
    batch_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    suite_version text NOT NULL,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    completed_at timestamptz,
    profile text UNIQUE,
    selected_config text,
    selection_rule text NOT NULL,
    source_kind text NOT NULL CHECK (source_kind='synthetic')
);
CREATE TABLE IF NOT EXISTS cyrillic_experiments.cases (
    batch_id bigint NOT NULL REFERENCES cyrillic_experiments.batches(batch_id),
    split text NOT NULL CHECK(split IN ('dev','test')),
    sample_key text NOT NULL,
    category text NOT NULL,
    input_text text NOT NULL,
    gold_tokens text[] NOT NULL,
    PRIMARY KEY(batch_id,split,sample_key),
    UNIQUE(batch_id,input_text),
    CHECK(cyrillic_segment.word_boundaries(input_text,gold_tokens) IS NOT NULL)
);
CREATE TABLE IF NOT EXISTS cyrillic_experiments.trials (
    batch_id bigint NOT NULL REFERENCES cyrillic_experiments.batches(batch_id),
    split text NOT NULL CHECK(split IN ('dev','test')),
    config_name text NOT NULL,
    config_priority integer NOT NULL,
    run_id bigint NOT NULL UNIQUE REFERENCES cyrillic_segment.evaluation_runs(run_id),
    elapsed_ms double precision NOT NULL,
    PRIMARY KEY(batch_id,split,config_name)
);

CREATE OR REPLACE VIEW cyrillic_experiments.trial_summary AS
SELECT t.batch_id,t.split,t.config_name,t.config_priority,t.run_id,
       s.sample_count,s.exact_count,s.exact_rate,s.true_positive,s.false_positive,s.false_negative,
       s.boundary_precision,s.boundary_recall,s.boundary_f1,
       stats.fuzzy_tokens,stats.unknown_chars,stats.input_chars,
       CASE WHEN stats.input_chars=0 THEN 0.0
            ELSE stats.unknown_chars::double precision/stats.input_chars END AS unknown_char_rate,
       t.elapsed_ms,r.parameters,r.dictionary_snapshot
FROM cyrillic_experiments.trials t
JOIN cyrillic_segment.evaluation_runs r ON r.run_id=t.run_id
CROSS JOIN LATERAL cyrillic_segment.evaluation_summary(t.run_id) s
CROSS JOIN LATERAL (
    SELECT coalesce(sum(char_length(e.input_text)),0)::bigint AS input_chars,
           coalesce(sum(tokens.fuzzy_count),0)::bigint AS fuzzy_tokens,
           coalesce(sum(tokens.unknown_count),0)::bigint AS unknown_chars
    FROM cyrillic_segment.evaluation_results e
    CROSS JOIN LATERAL (
        SELECT count(*) FILTER(WHERE x.value->>'match_kind'='fuzzy') AS fuzzy_count,
               coalesce(sum(char_length(x.value->>'token'))
                        FILTER(WHERE x.value->>'match_kind'='unknown'),0) AS unknown_count
        FROM jsonb_array_elements(e.token_details) x
    ) tokens
    WHERE e.run_id=t.run_id
) stats;

CREATE OR REPLACE VIEW cyrillic_experiments.category_summary AS
SELECT t.batch_id,t.split,t.config_name,c.category,
       count(*) AS sample_count,
       count(*) FILTER(WHERE e.exact_match) AS exact_count,
       sum(e.true_positive) AS true_positive,sum(e.false_positive) AS false_positive,
       sum(e.false_negative) AS false_negative,
       CASE WHEN sum(2*e.true_positive+e.false_positive+e.false_negative)=0 THEN 1.0
            ELSE 2.0*sum(e.true_positive)/sum(2*e.true_positive+e.false_positive+e.false_negative) END AS boundary_f1
FROM cyrillic_experiments.trials t
JOIN cyrillic_segment.evaluation_results e ON e.run_id=t.run_id
JOIN cyrillic_experiments.cases c ON c.batch_id=t.batch_id AND c.split=t.split AND c.sample_key=e.sample_key
GROUP BY t.batch_id,t.split,t.config_name,c.category;
