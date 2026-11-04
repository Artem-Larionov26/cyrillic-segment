-- Versioned constructed data. Not transcriptions, historical claims or corpus measurements.
CREATE OR REPLACE FUNCTION cyrillic_experiments.training_words_v1()
RETURNS TABLE(surface_form text, frequency bigint) LANGUAGE sql IMMUTABLE
AS $$
    VALUES ('он',10::bigint),('и',30),('въ',20),('градъ',10),('храмъ',10),
           ('лесъ',10),('домъ',10),('видѣ',8),('князь',6),('миръ',5),
           ('наво',4),('лѣсие',4),('словѣньскъ',6),('не',10),('мой',10),('немой',1);
$$;

CREATE OR REPLACE FUNCTION cyrillic_experiments.configs_v1()
RETURNS TABLE(config_name text, priority integer, max_distance integer, edit_penalty double precision,
              min_length integer, candidate_limit integer) LANGUAGE sql IMMUTABLE
AS $$
    VALUES ('exact',1,0,6.0::double precision,4,8),
           ('fuzzy_d1_p6',2,1,6.0,4,8),
           ('fuzzy_d1_p3',3,1,3.0,4,8),
           ('fuzzy_d1_p24',4,1,24.0,4,8),
           ('fuzzy_d1_p72',5,1,72.0,4,8),
           ('fuzzy_d1_min6',6,1,6.0,6,8),
           ('fuzzy_d2_p6',7,2,6.0,4,8);
$$;

CREATE OR REPLACE FUNCTION cyrillic_experiments.cases_v1()
RETURNS TABLE(split text,sample_key text,category text,input_text text,gold_tokens text[])
LANGUAGE sql IMMUTABLE
AS $$
    VALUES
    ('dev','d01','known_chain','градъхрамъ',ARRAY['градъ','храмъ']),
    ('dev','d02','short_known','онвъградъ',ARRAY['он','въ','градъ']),
    ('dev','d03','substitution','гратъхрамь',ARRAY['гратъ','храмь']),
    ('dev','d04','deletion','граъхраъ',ARRAY['граъ','храъ']),
    ('dev','d05','insertion','граадъхраамъ',ARRAY['граадъ','храамъ']),
    ('dev','d06','short_variants','оньвградъ',ARRAY['онь','в','градъ']),
    ('dev','d07','unseen_words','зѣлозело',ARRAY['зѣло','зело']),
    ('dev','d08','single_name','новолѣсье',ARRAY['новолѣсье']),
    ('dev','d09','ambiguity','немой',ARRAY['не','мой']),
    ('dev','d10','two_edits','славеньскъгратъ',ARRAY['славеньскъ','гратъ']),
    ('dev','d11','punctuation','градъ,храмъ',ARRAY['градъ',',','храмъ']),
    ('dev','d12','combining_mark','гра'||chr(769)||'тъхрамь',ARRAY['гра'||chr(769)||'тъ','храмь']),
    ('dev','d13','case_sensitive','ГРАТЪХРАМЬ',ARRAY['ГРАТЪ','ХРАМЬ']),
    ('test','t01','known_chain','лесъдомъ',ARRAY['лесъ','домъ']),
    ('test','t02','short_known','ивъдомъ',ARRAY['и','въ','домъ']),
    ('test','t03','substitution','лесьдома',ARRAY['лесь','дома']),
    ('test','t04','deletion','гадъхамъ',ARRAY['гадъ','хамъ']),
    ('test','t05','insertion','леесъдоммъ',ARRAY['леесъ','доммъ']),
    ('test','t06','short_variants','ивьдомъ',ARRAY['и','вь','домъ']),
    ('test','t07','unseen_words','рѣкарека',ARRAY['рѣка','река']),
    ('test','t08','single_name','новолесие',ARRAY['новолесие']),
    ('test','t09','ambiguity','немойон',ARRAY['немой','он']),
    ('test','t10','two_edits','славѣнъскъхрамь',ARRAY['славѣнъскъ','храмь']),
    ('test','t11','punctuation','лесъ;домъ',ARRAY['лесъ',';','домъ']),
    ('test','t12','combining_mark','ле'||chr(769)||'сьдома',ARRAY['ле'||chr(769)||'сь','дома']),
    ('test','t13','case_sensitive','ГратъХрамь',ARRAY['Гратъ','Храмь']);
$$;
