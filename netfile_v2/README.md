# NetFile V2 ingest (prototype)

A second way to fill the tables `process.rb` reads, using NetFile's V2 Campaign
API instead of the yearly Excel exports. Nothing in the existing pipeline uses
it: it has its own database, its own output directory, and three extra make
targets.

There are two ingest paths behind one switch:

- **sync** keeps a local copy of the agency's filings up to date from NetFile's
  sync feed. The first run replays the whole history; later runs fetch only
  what changed.
- **full** re-downloads everything with paged REST queries, like the current
  nightly download does.

Both fill a raw store (the API's JSON, in Postgres). A loader then builds the
legacy tables (`A-Contributions`, `E-Expenditure`, `Summary`, ...) from either
store, using the same `dbschema/*.sql` and the same clean-up scripts as
`make import`, so the calculators run unchanged.

## Setup

- `NETFILE_API_KEY` and `NETFILE_API_SECRET` in the environment. Keep them out
  of the repository.
- The spreadsheet CSVs in `downloads/csv` (`make download-spreadsheets`);
  candidates, committees and so on still come from Google Sheets.
- Optional: `NETFILE_AID` (default `COAK`), `V2_DATABASE_NAME` (default
  `disclosure-backend-v2`, created on first use), `V2_SINCE` (default
  `2013-01-01`: only reports whose period ends on or after it are loaded; set
  it empty to load everything).
- `NETFILE_SYNC_SUBSCRIPTION` names the sync subscription (default
  `odca-disclosure-backend-static`). A subscription has one cursor, so every
  place that syncs on its own (the nightly build, each developer's machine)
  needs a different name.

## Running it

```
make download-v2 import-v2 process-v2            # V2_MODE=sync is the default
make download-v2 import-v2 process-v2 V2_MODE=full
```

or step by step:

```
bundle exec ruby bin/netfile-v2 sync             # or: full
bundle exec ruby bin/netfile-v2 load sync        # or: load full
bundle exec ruby bin/netfile-v2 process          # writes .local/netfile-v2/build
bundle exec ruby bin/netfile-v2 status
bundle exec ruby bin/netfile-v2 compare-stores
LEGACY_DATABASE_NAME=disclosure-backend bundle exec ruby bin/netfile-v2 compare-legacy
```

`load` prints, per table, how many rows it staged, how many fit the table and
how many are left after the pipeline's own de-duplication, with a line for
every kind of value that did not fit a column.

`compare-legacy` copies the current pipeline's tables into a `legacy` schema of
the V2 database (the legacy database is only read) and matches them row by row
against the loaded ones. `--examples` adds one differing pair per column; table
names limit it to those tables.

`sync --reset` cancels the NetFile subscription and drops the sync store.

## Sync on a build machine that starts empty (Travis)

Sync has state in two places: NetFile remembers how far the subscription has
been read, and the store holds what was read. A session that has been
completed is never offered again. A nightly build on a fresh machine therefore
has to bring the store with it and put it back afterwards:

```
make nightly-v2 V2_STORE_URL=s3://a-private-bucket/netfile-v2/nf_sync.dump
```

which runs, in this order:

1. `restore-v2-store`: fetch the saved store (a 33 MB `pg_dump` archive) and
   load it. If there is none, carry on with an empty store.
2. `sync --save`: bring the store up to date, then write it out again
   whether or not the sync succeeded, and upload it. This happens before
   anything else can fail, because sessions completed before a failure have
   already moved NetFile's cursor.
3. `import-v2 process-v2`.

The build needs `NETFILE_API_KEY`, `NETFILE_API_SECRET`, a
`NETFILE_SYNC_SUBSCRIPTION` of its own (say `odca-travis-nightly`) and
`V2_STORE_URL`. The upload sets no ACL, so the copy is as private as the
bucket: the store holds filers' contact details from cover pages, so do not
point it at a bucket or prefix that is publicly readable.

Three checks keep the store and the cursor from drifting apart unnoticed. Each
run:

- compares the last sequence number NetFile counts as delivered with the last
  one the store holds, and refuses to apply a session that starts past the
  next sequence the store expects (session ranges follow on from one another);
- confirms the store's subscription still exists, is active, and has the
  configured name. A store restored under the wrong name is refused rather
  than read through someone else's cursor;
- when the store is empty, cancels the active subscription a lost store left
  behind (same owner, same name) after creating a new one.

When the first or second check fails there is nothing to repair, so sync
starts over with a new subscription and an empty store. That is one first run:
230 s, less than a full pull.

Only one build may sync through a subscription. Run `nightly-v2` on the
scheduled master build only. Other builds can read last night's store without
syncing or saving (`make restore-v2-store import-v2 process-v2`), or use
`V2_MODE=full`, which keeps no state.

`.travis.yml` is not changed by any of this, and the upload to S3 has not been
exercised; everything up to it has (`spec/netfile_v2/sync_spec.rb` covers the
checks against a stand-in for NetFile).

## The two paths, measured (Oakland, 2026-11-13)

| | requests | downloaded | time |
|---|---|---|---|
| full pull | 285 | 527 MB | 686 s |
| sync, first run (71 sessions, whole history) | 684 | 1,037 MB | 230 s |
| sync, five hours later (nothing new filed) | 8 | 1.1 MB | 4 s |
| load into legacy tables (either store) | | | about 30 s |

The later sync run is almost entirely the filer list, which is not a sync
topic and is refetched each time.

The sync store must persist between runs: it holds the subscription id and the
cursor, and it *is* the data. Losing it means another first run. The full pull
needs nothing kept.

The two stores were compared after both had run: every transaction, cover page
and summary line they share is identical. The differences are four filings the
sync feed delivered that the REST endpoints do not list (see "Questions for
NetFile").

## Files

| | |
|---|---|
| `client.rb` | HTTP: basic auth, paging, retries on 429/5xx and truncated JSON |
| `store.rb`, `sql/views_*.sql` | raw store, one schema per mode (`nf_full`, `nf_sync`), and the views that give both the same shape |
| `full_pull.rb` | filers, filings, transactions, summaries and cover pages by REST |
| `sync.rb` | subscription, sessions, cursor, and the checks that the store still matches it |
| `loader.rb` | store -> legacy tables |
| `compare.rb` | `status`, `compare-stores`, `compare-legacy` |
| `processor.rb` | runs `process.rb` against the V2 database |

## What the loader had to learn

These are the non-obvious rules, each found by comparing against the export:

- V2 has one filing per amendment chain. An amendment is a new version of the
  same filing; the elements of earlier versions are marked `Superseded`. The
  current report is the elements still `Filed`.
- The export's leading columns come from the **cover page as the filer typed
  it**, not from NetFile's record of the filing: `Filer_ID` is the cover's
  `filerId` (so a committee that filed before it had an FPPC number shows the
  id it used then), `Rpt_Date` is the cover's `filingDate`, `Report_Num` the
  cover's `amendmentSequenceNumber`. Filings with no cover page fall back to
  the filing's own metadata.
- A transaction's `formType` and `recType` are the export's `Form_Type` and
  `Rec_Type`, which decides the sheet a row belongs on.
- On Schedules E and G the export fills the candidate, office, jurisdiction and
  ballot measure columns from the cover page when the row has none of its own.
  The cover page spells these out (`CityCouncilMember`, `Support`); the loader
  turns them back into CAL codes (`CCM`, `S`).
- Form 461 cover pages have no entity code; the export says `MDI`.
- Values are trimmed, and `N/A`, `NA`, `None`, `null` and `.` become NULL,
  because that is what csvsql does to the export on the way in. Without this
  the employer and occupation groupings change.
- The cal transaction endpoint also returns each schedule's non-zero
  "unitemized" total. Those are not rows of the export and are left out.
- Summary lines: the sync feed delivers one Summary element per report, the
  REST endpoint one row per line. Line 22 and the flat summaries of Forms 461
  and 465 need their own handling in each.
- `dbschema` types were inferred from past exports (a zip code that is an
  integer, a `Form_Type` that is a boolean). The loader casts leniently: a value
  that does not fit costs a cell, or a row if the column is NOT NULL, and is
  counted in the load report rather than aborting the import.

## How close it gets

Measured against a legacy import made from a download taken the same day.
These are the sync store's figures; the full store's differ only by the four
extra filings (for example 75,544 Schedule A rows, 75,088 of them matched, and
no row loaded twice):

| table | legacy rows | V2 rows | matched one to one |
|---|---|---|---|
| A-Contributions | 75,556 | 75,586 | 75,056 |
| B1-Loans | 1,388 | 1,400 | 1,373 |
| C-Contributions | 934 | 937 | 928 |
| D-Expenditure | 2,944 | 2,943 | 2,936 |
| E-Expenditure | 29,421 | 29,445 | 29,179 |
| F-Expenses | 7,357 | 7,355 | 7,296 |
| F461P5-Expenditure | 539 | 541 | 531 |
| F465P3-Expenditure | 100 | 439 | 88 |
| F496P3-Contributions | 9,003 | 8,599 | 6,058 (most of the rest share a key) |
| G-Expenditure | 4,572 | 4,585 | 4,534 |
| H-Loans | 13 | 13 | 13 |
| I-Contributions | 516 | 589 | 516 |
| 496 | 368 | 365 | 365 |
| 497 | 63 | 63 | 63 |
| Summary | 107,826 | 116,638 | 105,269 |

`process.rb` run on both databases writes the same 2,354 files. Against the
legacy output, 2,252 of the sync path's files are byte-identical, 19 differ
only in the order of a list, 29 only by less than a dollar, and 54 differ in
substance, for the reasons below. The full path's output differs from the sync
path's in 3 files.

### Where V2 and the export disagree

- **Form 496 amounts.** The export rounds them to whole dollars; V2 has the
  cents. That accounts for the sub-dollar differences, and for the largest
  one: `candidate_expenditures_by_type` drops a Form 496 expenditure when
  Schedule D has the same amount, which never matches a rounded amount. Loren
  Taylor's 2025 supporting total by type is 401,830 from the export and
  310,082 from V2, because the export's figure counts those expenditures
  twice.
- **A report amended to change its period.** The export has both the original
  and the amendment, and `remove_duplicate_transactions` cannot tell they are
  the same report because it matches on the period. V2 knows they are one
  filing. Two candidates' expenditures by type are exactly double in the
  legacy output for this reason (committee 1406241 in 2018 is one).
- **Report versions.** About 20 reports are a later amendment in V2 than in
  the export (the export's stuck-version problem). For 8 filings it looks like
  the other way round: the filing's metadata says amendment 3, the cover page
  and transactions NetFile serves are those of amendment 1 (see "Questions").
- **Rows only V2 has.** Late-2014 Form 465 reports, 73 Schedule I rows of one
  committee, memo flags on Schedules E and F465P3, and every summary line of
  every Form 460 (the export leaves out some lines that are zero).
- **Columns V2 does not deliver.** `Int_CmteId` (the intermediary's committee
  id, 2,894 Schedule A rows, mostly ActBlue), `Cmte_ID` on Schedule D (667
  rows), the `XRef_Match` flag, agent names on Form 465, and street addresses
  (redacted). No calculator or view reads any of these.
- **Rows the loader rejects.** 100 Form 465 rows without a zip code
  (`Payee_Zip4` is `INTEGER NOT NULL` in `dbschema`).
- **Export quirks not reproduced.** A few sheets have shifted columns in the
  export (B1 `Memo_Code` holds the memo reference, F461P5 `Assoc_CB` holds the
  description); V2 has the values in the right place.

## Questions for NetFile

1. Four filings arrive through the sync feed with no `Deleted` activity but are
   not listed by `/filing/v101/filings`. One is an exact copy of a filing that
   is listed, so the sync path loads its rows twice. For another the export has
   a later amendment that neither interface returns.
2. For 8 filings (activity `MetaReplaced` or `ContentsChanged`) the filing's
   `amendmentSequence` is ahead of the cover page's, and the newest element
   activity is older than the newest filing activity. For two of them
   (committees 1490303 and 1491564, period ending 2026-09-19) the export has
   different employer and occupation values, as if V2 were serving an earlier
   amendment's transactions.
3. `intCmteId` is always empty, and Schedule D transactions carry no recipient
   committee id.
4. 36 filings the sync feed reports as `Deleted` are still listed by REST (with
   the same `Deleted` activity type), so both paths have to filter them.
5. How long does an idle subscription stay usable, and how far back does a new
   one replay?

## If this replaces the Excel download

- Use sync nightly (`make nightly-v2`, above) and keep the full pull for a
  periodic check (`full`, then `compare-stores`); until question 1 is answered,
  drop sync-store filings the REST listing does not have.
- Give `environment.rb` and `process.rb` a `DATABASE_NAME` override and delete
  `processor.rb`, which exists only so the prototype could leave them alone.
- `process.rb` takes the "date processed" from the newest zip in
  `downloads/raw`; it should come from the store's last run instead.
- Loosen the `dbschema` columns the load report flags (`Payee_Zip4` first).
