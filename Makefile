.PHONY: download clean import run

DATABASE_NAME?=disclosure-backend
CSV_PATH?=downloads/csv

CD := $(shell pwd)
WGET=bin/wget-wrapper --no-verbose --tries=3

clean-spreadsheets:
	rm -rf downloads/csv/*.csv  downloads/csv/office_elections.csv  downloads/csv/measure_committees.csv downloads/csv/elections.csv

clean:
	rm -rf downloads/raw downloads/csv

process: process.rb
	# todo: remove RUBYOPT variable when activerecord fixes deprecation warnings
	echo 'delete from calculations;'| psql $(DATABASE_NAME)
	rm -rf build && RUBYOPT="-W:no-deprecated -W:no-experimental" bundle exec ruby process.rb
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

upload-cache:
	mkdir -p downloads/cached-db/
	pg_dump $(DATABASE_NAME) > downloads/cached-db/$(DATABASE_NAME).sql
	tar czf - downloads/csv downloads/static downloads/cached-db \
		| aws s3 cp - s3://odca-data-cache/$(shell date +%Y-%m-%d).tar.gz --acl public-read

download: download-spreadsheets \
	download-COAK-2013 \
	download-COAK-2014 download-COAK-2015 download-COAK-2016 \
	download-COAK-2017 download-COAK-2018 \
	download-COAK-2019 download-COAK-2020 \
	download-COAK-2021 download-COAK-2022 \
	download-COAK-2023 download-COAK-2024 \
	download-COAK-2025 download-COAK-2026

download-SFO-%:
	mkdir -p downloads/raw
	$(WGET) http://public.netfile.com/pub2/excel/SFOBrowsable/efile_SFO_$(subst download-SFO-,,$@).zip -O \
		downloads/raw/efile_SFO_$(subst download-SFO-,,$@).zip
	unzip -p downloads/raw/efile_SFO_$(subst download-SFO-,,$@).zip > downloads/raw/efile_SFO_$(subst download-SFO-,,$@).xlsx
	ruby ssconvert.rb downloads/raw/efile_SFO_$(subst download-SFO-,,$@).xlsx 'downloads/csv/efile_SFO_$(subst download-SFO-,,$@)_%{sheet}.csv'

download-COAK-%:
	mkdir -p downloads/raw
	$(WGET) http://public.netfile.com/pub2/excel/COAKBrowsable/efile_newest_COAK_$(subst download-COAK-,,$@).zip -O \
		downloads/raw/efile_COAK_$(subst download-COAK-,,$@).zip
	unzip -p downloads/raw/efile_COAK_$(subst download-COAK-,,$@).zip > downloads/raw/efile_COAK_$(subst download-COAK-,,$@).xlsx
	ruby ssconvert.rb downloads/raw/efile_COAK_$(subst download-COAK-,,$@).xlsx 'downloads/csv/efile_COAK_$(subst download-COAK-,,$@)_%{sheet}.csv'

download-BRK-%:
	ruby ssconvert.rb downloads/static/efile_BRK_$(subst download-BRK-,,$@).xlsx 'downloads/csv/efile_BRK_$(subst download-BRK-,,$@)_%{sheet}.csv'

import: recreatedb
	$(MAKE) do-import-spreadsheets
	$(MAKE) import-data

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
	mkdir -p downloads/csv downloads/raw
	$(WGET) -O- \
		'https://docs.google.com/spreadsheets/d/e/2PACX-1vRZNbqOzI3TlelO3OSh7QGC1Y4rofoRPs0TefWDLJvleFkaXq_6CSWgX89HfxLYrHhy0lr4QqUEryuc/pub?gid=0&single=true&output=csv' | \
	sed -e '1s/ /_/g' | \
	sed -e '1s/[^a-zA-Z,_]//g' > $@

downloads/csv/office_elections.csv:
	mkdir -p downloads/csv downloads/raw
	$(WGET) -O- \
		'https://docs.google.com/spreadsheets/d/e/2PACX-1vRZNbqOzI3TlelO3OSh7QGC1Y4rofoRPs0TefWDLJvleFkaXq_6CSWgX89HfxLYrHhy0lr4QqUEryuc/pub?gid=585313505&single=true&output=csv' | \
	sed -e '1s/ /_/g' | \
	sed -e '1s/[^a-zA-Z,_]//g' > $@

downloads/csv/referendums.csv:
	mkdir -p downloads/csv downloads/raw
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

# Prototype ingest from NetFile's V2 Campaign API; see netfile_v2/README.md.
# V2_MODE picks the path: "sync" (incremental feed) or "full" (REST re-pull).
# Everything lands in its own database and leaves $(DATABASE_NAME) alone.
.PHONY: download-v2 import-v2 process-v2 restore-v2-store save-v2-store nightly-v2

V2_MODE?=sync
V2_DATABASE_NAME?=disclosure-backend-v2
# Where the sync store is kept between builds on machines that start empty,
# e.g. s3://a-private-bucket/netfile-v2/nf_sync.dump. It has no default: the
# store holds filers' contact details and must not go to a public location.
V2_STORE_URL?=
V2_STORE_FILE?=.local/netfile-v2/nf_sync.dump

download-v2: download-spreadsheets
	V2_DATABASE_NAME=$(V2_DATABASE_NAME) bundle exec ruby bin/netfile-v2 $(V2_MODE)

import-v2:
	V2_DATABASE_NAME=$(V2_DATABASE_NAME) bundle exec ruby bin/netfile-v2 load $(V2_MODE)

process-v2:
	V2_DATABASE_NAME=$(V2_DATABASE_NAME) RUBYOPT="-W:no-deprecated -W:no-experimental" \
		bundle exec ruby bin/netfile-v2 process

# A missing copy is not an error: the store stays as it is, and on an empty
# machine sync then starts from the beginning.
restore-v2-store:
	@test -n "$(V2_STORE_URL)" || { echo "Set V2_STORE_URL to where the sync store is kept"; exit 1; }
	mkdir -p $(dir $(V2_STORE_FILE))
	rm -f $(V2_STORE_FILE)
	-aws s3 cp $(V2_STORE_URL) $(V2_STORE_FILE)
	V2_DATABASE_NAME=$(V2_DATABASE_NAME) bundle exec ruby bin/netfile-v2 restore-store $(V2_STORE_FILE)

save-v2-store:
	@test -n "$(V2_STORE_URL)" || { echo "Set V2_STORE_URL to where the sync store is kept"; exit 1; }
	rm -f $(V2_STORE_FILE)
	V2_DATABASE_NAME=$(V2_DATABASE_NAME) bundle exec ruby bin/netfile-v2 save-store $(V2_STORE_FILE)
	test ! -f $(V2_STORE_FILE) || aws s3 cp $(V2_STORE_FILE) $(V2_STORE_URL)

# What a nightly build on an empty machine runs. The store is saved and
# uploaded as soon as sync returns, whether or not it succeeded, so that what
# is kept always matches how far NetFile's cursor has moved.
nightly-v2: restore-v2-store download-spreadsheets
	rm -f $(V2_STORE_FILE)
	V2_DATABASE_NAME=$(V2_DATABASE_NAME) bundle exec ruby bin/netfile-v2 sync --save $(V2_STORE_FILE); status=$$?; \
		test ! -f $(V2_STORE_FILE) || aws s3 cp $(V2_STORE_FILE) $(V2_STORE_URL) || status=1; \
		exit $$status
	$(MAKE) import-v2 process-v2
