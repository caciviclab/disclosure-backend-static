-- Relations the loader reads from the full-pull store (schema nf_full).
-- The cal endpoints already return only elements of current filings.

-- The endpoint also returns the non-zero "unitemized" totals of each schedule
-- (the sync feed classifies those as UnItemizedTransaction); they are not rows
-- of the legacy sheets.
CREATE OR REPLACE VIEW current_transactions AS
SELECT element_nid, filing_nid, filer_nid, element_type, model
FROM elements
WHERE classification = 'Transaction' AND status = 'Filed'
  AND model ->> 'isItemized' IS DISTINCT FROM 'false';

-- /cal/v101/summaries names lines by recordType where the legacy Summary sheet
-- uses Form_Type: ColumnAB and ColumnA are the Form 460 summary page (F460),
-- ScheduleX is schedule X, and Summary is the summary of a Form 450, 461 or
-- 465, told apart by the filing's form. Line22 is Form 460 line 22; the
-- endpoint does not say which sub-line, and every one seen so far is 22A.
CREATE OR REPLACE VIEW current_summary_lines AS
SELECT s.filing_nid,
       CASE WHEN s.record_type IN ('ColumnAB', 'ColumnA', 'Line22') THEN 'F460'
            WHEN s.record_type = 'Summary'
              THEN 'F' || substring(f.data -> 'filingMeta' ->> 'specificationKey' FROM 'FPPC(\d+)')
            ELSE regexp_replace(s.record_type, '^Schedule', '') END AS form_type,
       CASE WHEN s.record_type = 'Line22' THEN '22A' ELSE s.line_item END AS line_item,
       s.amount_a,
       s.amount_b
FROM summary_lines s
JOIN filings f USING (filing_nid);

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
