-- Relations the loader reads from the sync store (schema nf_sync).
-- The feed delivers every element activity, so "current" means the last
-- activity seen for the element is Filed (not Superseded or Deleted).

CREATE OR REPLACE VIEW current_transactions AS
SELECT element_nid, filing_nid, filer_nid, element_type, model
FROM elements
WHERE classification = 'Transaction' AND status = 'Filed';

-- A Summary element holds the whole summary page. Unpivot it into the legacy
-- one-row-per-line shape. A 460Summary has columnA/columnB for the Form 460
-- lines, one object per schedule, and line 22 as a list; the summaries of
-- Forms 450, 461 and 465 are flat lists of lines.
CREATE OR REPLACE VIEW current_summary_lines AS
SELECT e.filing_nid,
       'F460' AS form_type,
       substr(l.key, 5) AS line_item,
       (l.value #>> '{}')::double precision AS amount_a,
       (e.model -> 'columnB' ->> l.key)::double precision AS amount_b
FROM elements e,
     LATERAL jsonb_each(e.model -> 'columnA') AS l(key, value)
WHERE e.classification = 'Summary' AND e.status = 'Filed'
  AND jsonb_typeof(e.model -> 'columnA') = 'object'
  AND l.key LIKE 'line%'
UNION ALL
SELECT e.filing_nid,
       s.value ->> 'formType' AS form_type,
       substr(l.key, 5) AS line_item,
       (l.value #>> '{}')::double precision AS amount_a,
       NULL::double precision AS amount_b
FROM elements e,
     LATERAL jsonb_each(e.model) AS s(key, value),
     LATERAL jsonb_each(s.value) AS l(key, value)
WHERE e.classification = 'Summary' AND e.status = 'Filed'
  AND s.key LIKE 'schedule%' AND jsonb_typeof(s.value) = 'object'
  AND l.key LIKE 'line%'
UNION ALL
SELECT e.filing_nid,
       'F460' AS form_type,
       '22' || COALESCE(l.value ->> 'lineDesignation', '') AS line_item,
       (l.value ->> 'amount')::double precision AS amount_a,
       NULL::double precision AS amount_b
FROM elements e,
     LATERAL jsonb_array_elements(e.model -> 'line22') AS l(value)
WHERE e.classification = 'Summary' AND e.status = 'Filed'
  AND jsonb_typeof(e.model -> 'line22') = 'array'
UNION ALL
SELECT e.filing_nid,
       'F' || left(e.element_type, 3) AS form_type,
       substr(l.key, 5) AS line_item,
       (l.value #>> '{}')::double precision AS amount_a,
       NULL::double precision AS amount_b
FROM elements e,
     LATERAL jsonb_each(e.model) AS l(key, value)
WHERE e.classification = 'Summary' AND e.status = 'Filed'
  AND e.element_type IN ('450Summary', '461Summary', '465Summary')
  AND l.key ~ '^line\d+$' AND jsonb_typeof(l.value) = 'number';

-- One cover page per filing: the current one. A few filings have none (their
-- latest version came without a cover page); those get the newest superseded
-- one, with ties broken so the choice is the same on every run.
CREATE OR REPLACE VIEW covers AS
SELECT DISTINCT ON (filing_nid) filing_nid, element_type, status, model
FROM elements
WHERE classification = 'Cover'
ORDER BY filing_nid, (status = 'Filed') DESC, publish_sequence DESC,
         CASE WHEN model ->> 'amendmentSequenceNumber' ~ '^\d+$'
              THEN (model ->> 'amendmentSequenceNumber')::int END DESC NULLS LAST,
         model ->> 'filingDate' DESC NULLS LAST, element_nid DESC;
