-- Each page is one constructed continuous string, not a manuscript transcription.
CREATE OR REPLACE FUNCTION cyrillic_adaptive.training_words_v1()
RETURNS TABLE(surface_form text,frequency bigint) LANGUAGE sql IMMUTABLE AS $$
    VALUES('он',10::bigint),('и',30),('видѣ',5);
$$;
CREATE OR REPLACE FUNCTION cyrillic_adaptive.pages_v1()
RETURNS TABLE(page_no integer,page_key text,input_text text,gold_tokens text[]) LANGUAGE sql IMMUTABLE AS $$
    VALUES
    (1,'page-1','мостърѣка',ARRAY['мостъ','рѣка']),
    (2,'page-2','рѣкамостъ',ARRAY['рѣка','мостъ']),
    (3,'page-3','путьбродъ',ARRAY['путь','бродъ']),
    (4,'page-4','бродъпутьмостъ',ARRAY['бродъ','путь','мостъ']),
    (5,'page-5','онвидѣмостъирѣка',ARRAY['он','видѣ','мостъ','и','рѣка']),
    (6,'page-6','звѣрьполе',ARRAY['звѣрь','поле']),
    (7,'page-7','полезвѣрьбродъ',ARRAY['поле','звѣрь','бродъ']);
$$;
