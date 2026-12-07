# NetFile V2 ingest

How `make download import` fills the tables `process.rb` reads, from NetFile's
V2 Campaign API. NetFile has turned off the yearly Excel exports the pipeline
used to download.

There are two ingest paths behind one switch, `V2_MODE`:

- **sync** (the default) keeps a local copy of the agency's filings up to
  date from NetFile's sync feed. The first run replays the whole history;
  later runs fetch only what changed.
- **full** re-downloads everything with paged REST queries. It keeps no state
  between runs, so Travis falls back to it when it has nowhere to keep the sync
  store (see "On Travis").

Both fill a raw store (the API's JSON, in Postgres). A loader then builds the
tables the calculators read (`A-Contributions`, `E-Expenditure`, `Summary`,
...) from either store, using the same `dbschema/*.sql` and the same clean-up
scripts as the old CSV import, so the calculators run unchanged.

Everything is kept in one database, `DATABASE_NAME` (default
`disclosure-backend`, created on first use): the stores in the `nf_full` and
`nf_sync` schemas, the loaded tables in `public`. The stores are large: about
350 MB for the full pull, and over 700 MB for sync, which keeps every
superseded version too. Nothing after `make import` needs them, so
`make upload-cache` leaves the `nf_*` schemas out of the nightly cache, and
`bin/report-schema` leaves them out of `build/schema.sql`.

## Setup

- `NETFILE_API_KEY` and `NETFILE_API_SECRET` in the environment. Keep them out
  of the repository; on Travis they are set in the repository settings.
- The spreadsheet CSVs in `downloads/csv` (`make download-spreadsheets`, part
  of `make download`); candidates, committees and so on still come from
  Google Sheets.
- Optional: `NETFILE_AID` (default `COAK`), `V2_SINCE` (default `2013-01-01`:
  only reports whose period ends on or after it are loaded; set it empty to
  load everything).
- Each database syncs through a subscription of its own, named
  `disclosure-backend-static-` and a digest of the Postgres server's id
  and the database name (`bin/netfile-v2 status` shows it). Developers who
  share one API key, and two databases on one machine, so never touch each
  other's subscriptions. `NETFILE_SYNC_SUBSCRIPTION` overrides the name; it
  must be one nothing else syncs under.

## Running it

```
make download import process                     # V2_MODE=sync is the default
make download import process V2_MODE=full        # no state kept; what Travis does without a store
```

`make download` is `download-spreadsheets` plus `v2-download`, and
`make import` is `v2-import`; each can be run on its own. Step by step:

```
bundle exec ruby bin/netfile-v2 sync             # or: full
bundle exec ruby bin/netfile-v2 load sync        # or: load full
bundle exec ruby bin/netfile-v2 status
bundle exec ruby bin/netfile-v2 compare-stores
LEGACY_DATABASE_NAME=some-excel-import bundle exec ruby bin/netfile-v2 compare-legacy
```

`load` prints, per table, how many rows it staged, how many fit the table and
how many are left after the pipeline's own de-duplication, with a line for
every kind of value that did not fit a column. It also records when the store
was last filled from NetFile, which `process.rb` writes to `stats.json` as the
date of the data. It refuses a store that no download has finished filling
(after `make import-cached`, or in a new database), rather than replacing the
tables with empty ones.

`compare-legacy` copies the tables of a database imported from the Excel
export into a `legacy` schema (the other database is only read) and matches
them row by row against the loaded ones. `--examples` adds one differing pair
per column; table names limit it to those tables.

`sync --reset` cancels the NetFile subscription and drops the sync store.

## Sync keeps state

Sync has state in two places: NetFile remembers how far the subscription has
been read, and the store holds what was read. A session that has been
completed is never offered again, so the store has to survive from one run to
the next. A Travis machine starts empty every build, so Travis keeps the store
in S3 ("On Travis" below).

Three checks keep the store and the cursor from drifting apart unnoticed. Each
run:

- compares the last sequence number NetFile counts as delivered with the last
  one the store holds, and refuses to apply a session that starts past the
  next sequence the store expects (session ranges follow on from one another);
- confirms the store's subscription still exists, is active, and has this
  database's name. A store copied from another database or machine is
  refused rather than read through someone else's cursor; `sync --reset`
  gives it a subscription of its own;
- when the store is empty, cancels the active subscription a lost store left
  behind (same owner, same name) after creating a new one. Everyone using one
  API key is the same owner to NetFile, which is why every database needs a
  name of its own.

When the first or second check fails there is nothing to repair, so sync
starts over with a new subscription and an empty store. That is one first run:
230 s, less than a full pull. `make recreatedb` and `make import-cached` drop
the store, so the next sync after either starts over.

`spec/netfile_v2/sync_spec.rb` covers the checks against a stand-in for
NetFile.

## On Travis

`.travis.yml` runs `bin/travis-netfile download` in place of
`make download import`, and `bin/travis-netfile cleanup` afterwards. The sync
store is the only copy of what NetFile has already handed over, so it is saved
to S3 (`pg_dump` of the `nf_sync` schema, about 35 MB; saving takes 4 s and
restoring 13 s) and restored at the start of the next build. What a build does
depends on where it runs (`bin/travis-netfile mode` prints it):

| build | what it does |
|---|---|
| master, not a pull request (push, cron, API) | **writer**: restore the store, sync, save it and upload it, import. A missing store is a first run (about 4 minutes) |
| any other branch or pull request | **reader**: restore the store and import; makes no call to NetFile, so it cannot move master's cursor or cancel a session another build has open |
| ... and its code differs from master's in `netfile_v2/{sync,client,store,full_pull}.rb`, `bin/netfile-v2` or `bin/travis-netfile` | **isolated**: sync into an empty store under a subscription of the branch's own (`disclosure-backend-static-travis-` and a digest of the branch name), import, and cancel the subscription afterwards. This is how a change to the code that talks to NetFile gets tested; a reader would never run it. About 4 minutes |
| `V2_STORE_URL` not set, or `V2_MODE=full` | **full** pull, as before |

`NETFILE_BUILD_MODE=writer|reader|isolated|full` overrides the choice, for
trying a branch out (give it a `V2_STORE_URL` of its own: a writer on a branch
syncs under that branch's subscription, never master's).

What the repository settings on Travis need:

- `NETFILE_API_KEY` and `NETFILE_API_SECRET`, as before.
- `V2_STORE_URL`: `s3://odca-data-cache/netfile-sync/nf_sync.dump`. Builds
  read and write it with the AWS credentials (`AWS_ACCESS_KEY_ID`,
  `AWS_SECRET_ACCESS_KEY`) that `make upload-cache` already uses, which Travis
  gives builds of this repository's own branches. The bucket is public, which is fine
  for what the store holds: the data NetFile publishes, the subscription's id
  and how far it has been read. NetFile's API answers nothing without an API
  key and secret, and those are never in the store. Even someone with NetFile
  credentials of their own could do no more with the id than move the cursor
  or cancel the subscription; the next sync notices either and starts over,
  at the cost of one first run.
- "Limit concurrent jobs" at 1, for master's sake. Every master build syncs
  through the same subscription, and a sync cancels any session left open on
  its subscription, so two master builds at once break each other: one fails,
  and the next sync may have to start over (one first run). The checks above
  keep that from loading wrong numbers. Other builds do not get in master's
  way or each other's: a reader never calls NetFile, and an isolated build
  syncs under its branch's own subscription. The exception is two builds of
  the same isolated branch (a pull request build and a push build, or two
  quick pushes), which share a subscription: one fails and can be rerun.
  Travis applies the limit to the whole repository, so branch builds wait
  their turn too.

How it fails safe: the writer saves the store as soon as the sync returns, even
if it failed, because the sessions it completed have moved NetFile's cursor;
the build fails if the upload fails. If the saved store and the cursor still
come apart (a build died between completing a session and uploading), the next
sync notices, starts over with a new subscription, and costs one first run. A
reader that finds no saved store does a full pull. A bucket that cannot be read
for any other reason fails the build, so a mistake in the settings is not
mistaken for a first run. `spec/netfile_v2/travis_netfile_spec.rb` covers the
choice of mode and the order of the steps against stand-ins for `aws`, `make`
and `bundle`; Travis also runs `spec/netfile_v2` before anything else.

Travis logs are public: the script never traces commands, and it prints no
credentials.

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
needs nothing kept, but on Travis it was most of the build's time (about 12 of
18 minutes).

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

Measured on 2026-11-13 against an import of the Excel export downloaded the
same day.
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
path's in 3 files: Loren Taylor's, where the full path is missing a report
(below), and those of two November 2018 measures, where the sync path counted
part of a duplicate filing twice (question 1) until the loader began leaving
that filing out; the two paths agree on those now (checked on committee
1410943: 39 contributions, 435,299; 27 expenditures, 435,397.14). That was
before committee 1479418 was added to the committees sheet. Its page, the April
2025 election page and `totals.json` now differ too, because of the same
missing report.

### Where V2 and the export disagree

- **Form 496 amounts.** The export rounds them to whole dollars; V2 has the
  cents. That accounts for the sub-dollar differences.
- **A report the full pull does not get.** REST does not list the report of
  committee 1479418 (Responsible Leadership for Oakland: Elect Loren Taylor
  for Mayor 2025) for January 1 to March 29, 2025. The sync feed has it, and
  the export has a later amendment of it with the same totals (question 1). It
  has 10 contributions (177,248.00), 5 Schedule D rows (91,748.19) and 5
  Schedule E rows (95,520.00). This is what it changes for Loren Taylor in
  2025. Travis used the full path until it switched to sync; the site showed
  the full column until then:

  | | full | sync |
  |---|---|---|
  | independent expenditures in `supporting_by_type` (the export agrees with sync) | 310,082.00 | 401,830.19 |
  | `total_supporting_independent` | 373,837.00 | 465,585.19 |
  | the committee's amount in `support_list` | 279,033.36 | 370,781.55 |

  The last two include the committee only because it was added to the
  committees sheet on November 30, 2026; before that, `support_list` left it
  out and `total_supporting_independent` was 94,803.64 from either path.
  `supporting_by_type` does not use the sheet. With the full path, the
  committee's own page (7 contributions instead of 17) and its donors' and its
  own totals on the April 2025 election page are short as well.

  REST does return the same 91,748.19 as five Form 496 rows, but
  `bin/remove_duplicate_transactions` deletes them. It treats any Form 460 the
  committee filed for a later period as covering them, without checking that
  the report's period includes their dates.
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
   not listed by `/filing/v101/filings`. Two have no current transactions.
   The transactions of one (committee 1410943, September 23 to October 20,
   2018) exactly match those of a filing that is listed. Loading both adds
   230,032.21 to that committee's amount opposing each of two measures, so the
   loader leaves that filing out (`IGNORED_FILINGS`). The other (committee 1479418, January 1 to March 29, 2025)
   is the only copy of its report, so the full path does not have it. The
   export has a later amendment of that one that neither interface returns.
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

## Still to do

- Until question 1 is answered, neither path is completely right: the full
  pull is missing one report, and the sync path leaves one filing out by hand
  (`IGNORED_FILINGS` in `loader.rb`) because it repeats a listed one.
- Loosen the `dbschema` columns the load report flags (`Payee_Zip4` first).
