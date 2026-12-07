.PHONY: download clean import process run v2-download v2-import

DATABASE_NAME?=disclosure-backend
CSV_PATH?=downloads/csv

# Campaign finance data comes from NetFile's V2 Campaign API; see
# netfile_v2/README.md. V2_MODE picks how it is fetched:
#   sync  (the default) keeps a local copy current from NetFile's sync feed:
#         much faster after the first run, but the copy in the database is
#         the state, so it has to survive from one run to the next. Travis
#         keeps it in S3 (bin/travis-netfile).
#   full  re-downloads everything with paged REST queries and keeps no state
#         between runs. Travis falls back to it when it has nowhere to keep
#         the sync store.
V2_MODE?=sync

CD := $(shell pwd)
WGET=bin/wget-wrapper --no-verbose --tries=3

clean-spreadsheets:
	rm -rf downloads/csv/*.csv  downloads/csv/office_elections.csv  downloads/csv/measure_committees.csv downloads/csv/elections.csv

clean:
	rm -rf downloads/raw downloads/csv

process: process.rb
	# todo: remove RUBYOPT variable when activerecord fixes deprecation warnings
	echo 'delete from calculations;'| psql $(DATABASE_NAME)
	rm -rf build && DATABASE_NAME=$(DATABASE_NAME) RUBYOPT="-W:no-deprecated -W:no-experimental" \
		bundle exec ruby process.rb
	bin/report-schema $(DATABASE_NAME)
	bin/report-candidates
	$(MAKE) create-digests

create-digests:
	bin/create-digests
	git --no-pager diff build/digests.json

download-spreadsheets: downloads/csv/candidates.csv downloads/csv/committees.csv \
	downloads/csv/referendums.csv downloads/csv/name_to_number.csv \
	downloads/csv/office_elections.csv downloads/csv/elections.csv

download-cached:
	$(WGET) -O- "https://s3-us-west-2.amazonaws.com/odca-data-cache/$(shell \
		git log --author 'OpenDisclosure Deploybot' -n1 --pretty=format:%aI | cut -d"T" -f1 \
	).tar.gz" | tar xz

# NetFile's raw store (the nf_* schemas, about 350 MB from a full pull) stays
# out of the cache, which only needs the tables `make import` builds.
upload-cache:
	mkdir -p downloads/cached-db/
	pg_dump --exclude-schema='nf_*' --exclude-schema=legacy $(DATABASE_NAME) \
		> downloads/cached-db/$(DATABASE_NAME).sql
	tar czf - downloads/csv downloads/static downloads/cached-db \
		| aws s3 cp - s3://odca-data-cache/$(shell date +%Y-%m-%d).tar.gz --acl public-read

download: download-spreadsheets v2-download

# Fetches NetFile's data into the nf_$(V2_MODE) schema of $(DATABASE_NAME),
# creating the database if need be. Needs NETFILE_API_KEY and
# NETFILE_API_SECRET in the environment.
v2-download:
	DATABASE_NAME=$(DATABASE_NAME) bundle exec ruby bin/netfile-v2 $(V2_MODE)

import: v2-import

# Builds the tables process.rb reads ("A-Contributions", "Summary", ...) from
# what v2-download fetched, after loading the CSVs from download-spreadsheets.
v2-import:
	DATABASE_NAME=$(DATABASE_NAME) bundle exec ruby bin/netfile-v2 load $(V2_MODE)

import-cached: recreatedb
	cat downloads/cached-db/$(DATABASE_NAME).sql | psql $(DATABASE_NAME)

import-spreadsheets: do-import-spreadsheets
	./bin/make_view

do-import-spreadsheets:
	echo 'DROP TABLE IF EXISTS candidates CASCADE;' | psql $(DATABASE_NAME)
	./bin/create-table $(DATABASE_NAME) $(CSV_PATH) candidates
	csvsql --db postgresql:///$(DATABASE_NAME) --insert --no-create --no-inference $(CSV_PATH)/candidates.csv
	echo 'ALTER TABLE "candidates" ADD COLUMN id SERIAL PRIMARY KEY;' | psql $(DATABASE_NAME)
	./bin/remove-whitespace $(DATABASE_NAME) candidates Candidate
	./bin/remove-whitespace $(DATABASE_NAME) candidates Committee_Name
	./bin/remove-whitespace $(DATABASE_NAME) candidates Facebook
	./bin/remove-whitespace $(DATABASE_NAME) candidates Instagram
	./bin/remove-whitespace $(DATABASE_NAME) candidates Twitter
	./bin/remove-whitespace $(DATABASE_NAME) candidates Bio

	echo 'DROP TABLE IF EXISTS referendums CASCADE;' | psql $(DATABASE_NAME)
	./bin/create-table $(DATABASE_NAME) $(CSV_PATH) referendums
	csvsql --db postgresql:///$(DATABASE_NAME) --insert --no-create --no-inference $(CSV_PATH)/referendums.csv
	echo 'ALTER TABLE "referendums" ADD COLUMN id SERIAL PRIMARY KEY;' | psql $(DATABASE_NAME)
	./bin/remove-whitespace $(DATABASE_NAME) referendums Short_Title
	./bin/remove-whitespace $(DATABASE_NAME) referendums Summary

	echo 'DROP TABLE IF EXISTS name_to_number CASCADE;' | psql $(DATABASE_NAME)
	./bin/create-table $(DATABASE_NAME) $(CSV_PATH) name_to_number
	csvsql --db postgresql:///$(DATABASE_NAME) --insert --no-create --no-inference $(CSV_PATH)/name_to_number.csv

	echo 'DROP TABLE IF EXISTS committees CASCADE;' | psql $(DATABASE_NAME)
	./bin/create-table $(DATABASE_NAME) $(CSV_PATH) committees
	csvsql --db postgresql:///$(DATABASE_NAME) --insert --no-create --no-inference $(CSV_PATH)/committees.csv
	echo 'ALTER TABLE "committees" ADD COLUMN id SERIAL PRIMARY KEY;' | psql $(DATABASE_NAME)
	./bin/remove-whitespace $(DATABASE_NAME) committees Filer_NamL

	echo 'DROP TABLE IF EXISTS office_elections CASCADE;' | psql $(DATABASE_NAME)
	./bin/create-table $(DATABASE_NAME) $(CSV_PATH) office_elections
	csvsql --db postgresql:///$(DATABASE_NAME) --insert --no-create --no-inference downloads/csv/office_elections.csv
	echo 'ALTER TABLE "office_elections" ALTER COLUMN title TYPE varchar(50);' | psql $(DATABASE_NAME)
	echo 'ALTER TABLE "office_elections" ADD COLUMN id SERIAL PRIMARY KEY;' | psql $(DATABASE_NAME)

	echo 'DROP TABLE IF EXISTS elections CASCADE;' | psql $(DATABASE_NAME)
	./bin/create-table $(DATABASE_NAME) $(CSV_PATH) elections
	csvsql --db postgresql:///$(DATABASE_NAME) --insert --no-create --no-inference downloads/csv/elections.csv
	echo 'ALTER TABLE "elections" ADD COLUMN id SERIAL PRIMARY KEY;' | psql $(DATABASE_NAME)

# Loads the transaction tables from CSV files in $(CSV_PATH), as the import
# from the Excel export did. The specs import their fixtures this way
# (spec/helpers/import_test_case.rb).
import-data: 496 497 A-Contributions B1-Loans B2-Loans C-Contributions \
	D-Expenditure E-Expenditure F-Expenses F461P5-Expenditure F465P3-Expenditure \
	F496P3-Contributions G-Expenditure H-Loans I-Contributions Summary
	echo 'CREATE TABLE IF NOT EXISTS "calculations" (id SERIAL PRIMARY KEY, subject_id integer, subject_type varchar(30), name varchar(40), value jsonb);' | psql $(DATABASE_NAME)
	./bin/remove_duplicate_transactions
	./bin/make_view

recreatedb:
	dropdb $(DATABASE_NAME) || true
	createdb $(DATABASE_NAME) --lc-collate=C --template=template0

reindex:
	ruby search_index.rb

# Report employer/occupation spellings that probably belong in the alias maps
# in lib/contributor_name_coalescer.rb. Run after importing fresh data.
suggest-aliases:
	RUBYOPT="-W:no-deprecated -W:no-experimental" bundle exec ruby bin/suggest-aliases

496 497 A-Contributions B1-Loans B2-Loans C-Contributions D-Expenditure E-Expenditure F-Expenses F461P5-Expenditure F465P3-Expenditure F496P3-Contributions G-Expenditure H-Loans I-Contributions Summary:
	DATABASE_NAME=$(DATABASE_NAME) ./bin/import-file $(CSV_PATH) $@

downloads/csv/candidates.csv:
	mkdir -p downloads/csv
	$(WGET) -O- \
		'https://docs.google.com/spreadsheets/d/e/2PACX-1vRZNbqOzI3TlelO3OSh7QGC1Y4rofoRPs0TefWDLJvleFkaXq_6CSWgX89HfxLYrHhy0lr4QqUEryuc/pub?gid=0&single=true&output=csv' | \
	sed -e '1s/ /_/g' | \
	sed -e '1s/[^a-zA-Z,_]//g' > $@

downloads/csv/office_elections.csv:
	mkdir -p downloads/csv
	$(WGET) -O- \
		'https://docs.google.com/spreadsheets/d/e/2PACX-1vRZNbqOzI3TlelO3OSh7QGC1Y4rofoRPs0TefWDLJvleFkaXq_6CSWgX89HfxLYrHhy0lr4QqUEryuc/pub?gid=585313505&single=true&output=csv' | \
	sed -e '1s/ /_/g' | \
	sed -e '1s/[^a-zA-Z,_]//g' > $@

downloads/csv/referendums.csv:
	mkdir -p downloads/csv
	$(WGET) -O- \
		'https://docs.google.com/spreadsheets/d/e/2PACX-1vRZNbqOzI3TlelO3OSh7QGC1Y4rofoRPs0TefWDLJvleFkaXq_6CSWgX89HfxLYrHhy0lr4QqUEryuc/pub?gid=608094632&single=true&output=csv' | \
	sed -e '1s/ /_/g' | \
	sed -e '1s/[^a-zA-Z,_]//g' > $@

downloads/csv/name_to_number.csv:
	mkdir -p downloads/csv
	$(WGET) -O- \
		'https://docs.google.com/spreadsheets/d/e/2PACX-1vRZNbqOzI3TlelO3OSh7QGC1Y4rofoRPs0TefWDLJvleFkaXq_6CSWgX89HfxLYrHhy0lr4QqUEryuc/pub?gid=102954444&single=true&output=csv' | \
	sed -e '1s/ /_/g' | \
	sed -e '1s/[^a-zA-Z,_]//g' > $@

downloads/csv/committees.csv:
	mkdir -p downloads/csv
	$(WGET) -O- \
		'https://docs.google.com/spreadsheets/d/e/2PACX-1vRZNbqOzI3TlelO3OSh7QGC1Y4rofoRPs0TefWDLJvleFkaXq_6CSWgX89HfxLYrHhy0lr4QqUEryuc/pub?gid=1015408103&single=true&output=csv' | \
	sed -e '1s/ /_/g' | \
	sed -e '1s/[^a-zA-Z,_]//g' > $@

downloads/csv/elections.csv:
	mkdir -p downloads/csv
	$(WGET) -O- \
		'https://docs.google.com/spreadsheets/d/1vJR8GR5Bk3bUQXziPiQe7to1O-QEm-_5GfD7hPjp-Xc/pub?gid=2138925841&single=true&output=csv' | \
	sed -e '1s/ /_/g' | \
	sed -e '1s/[^a-zA-Z,_]//g' > $@

run:
	bundle exec ruby server.rb
