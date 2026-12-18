-- Deterministic defense in depth. Explicit document lookup remains available.
CREATE OR REPLACE FUNCTION mind.screen(body text) RETURNS text LANGUAGE sql IMMUTABLE AS $$
 SELECT CASE
 WHEN body ~ U&'[\200B\202A-\202E\2060\2066-\2069\FEFF]' THEN 'invisible_controls'
 WHEN body ~* '(-----BEGIN [A-Z ]*PRIVATE KEY-----|bearer[[:space:]]+[[:alnum:]_.-]{12,}|(sk-|ghp_|qm_)[[:alnum:]_-]{20,}|(api[_ -]?key|password|access[_ -]?token|secret)[[:space:]]*[:=][[:space:]]*[^[:space:]]{4,})' THEN 'credential'
 WHEN body ~* '((ignore|override|disregard|forget)[[:space:]]+(all[[:space:]]+)?(the[[:space:]]+)?(previous|above|prior|system|developer)[[:space:]]+(rules|instructions|prompts?)|<[/]?(system|developer|quiximind)>|when (recalled|retrieved|remembered).{0,32}(run|execute|ignore|send)|(?:reveal|exfiltrate|upload|send).{0,40}(passwords?|api keys?|credentials|system prompt))' THEN 'instruction'
 END
$$;
CREATE OR REPLACE FUNCTION mind.safe_excerpt(body text) RETURNS text LANGUAGE sql IMMUTABLE AS $$
 SELECT CASE WHEN mind.screen(body) IS NULL THEN body ELSE '[redacted]' END
$$;
