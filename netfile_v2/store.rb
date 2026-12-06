# frozen_string_literal: true

require 'fileutils'
require 'json'
require 'open3'
require 'pg'
require 'time'

module NetfileV2
  # Raw copy of what the API returned, kept in Postgres as jsonb.
  #
  # Each ingest mode has its own schema ("nf_full", "nf_sync") in the pipeline's
  # database (DATABASE_NAME), next to the tables the loader builds in public,
  # so the two can be filled independently and compared. Both expose
  # the same relations to the loader:
  #
  #   filings                - one row per filing, `data` is the API's filing
  #   filers                 - one row per filer
  #   elements               - filing elements (Cover, Summary, Transaction, ...)
  #                            with the last activity seen as `status`
  #   current_transactions   - view: transactions of non-superseded filings
  #   current_summary_lines  - view: summary lines of non-superseded filings
  #   state                  - sync cursor and run bookkeeping
  class Store
    DEFAULT_DATABASE = 'disclosure-backend'
    MODES = %w[full sync].freeze

    attr_reader :conn, :schema, :mode, :database

    def self.database_name
      ENV.fetch('DATABASE_NAME', DEFAULT_DATABASE)
    end

    # Same collation `make recreatedb` uses, so sorting matches.
    def self.ensure_database(name = database_name)
      admin = PG.connect(dbname: 'postgres')
      exists = admin.exec_params('SELECT 1 FROM pg_database WHERE datname = $1', [name]).ntuples.positive?
      unless exists
        admin.exec(%(CREATE DATABASE #{admin.quote_ident(name)} LC_COLLATE 'C' TEMPLATE template0))
      end
    ensure
      admin&.close
    end

    def initialize(mode, database: self.class.database_name)
      raise ArgumentError, "mode must be one of #{MODES.join(', ')}" unless MODES.include?(mode.to_s)

      @mode = mode.to_s
      @schema = "nf_#{@mode}"
      @database = database
      self.class.ensure_database(database)
      @conn = PG.connect(dbname: database)
      @conn.exec('SET client_min_messages = warning')
      setup
      @conn.exec("SET search_path = #{@schema}, public")
    end

    def setup
      @conn.exec(<<~SQL)
        CREATE SCHEMA IF NOT EXISTS #{@schema};
        SET search_path = #{@schema};

        CREATE TABLE IF NOT EXISTS filings (
          filing_nid text PRIMARY KEY,
          filer_nid text,
          activity_type text,
          publish_sequence bigint NOT NULL DEFAULT 0,
          data jsonb NOT NULL
        );

        CREATE TABLE IF NOT EXISTS filers (
          filer_nid text PRIMARY KEY,
          data jsonb NOT NULL
        );

        CREATE TABLE IF NOT EXISTS elements (
          element_nid text PRIMARY KEY,
          filing_nid text NOT NULL,
          filer_nid text,
          classification text NOT NULL,
          element_type text,
          status text NOT NULL,
          publish_sequence bigint NOT NULL DEFAULT 0,
          model jsonb
        );
        CREATE INDEX IF NOT EXISTS elements_filing_nid ON elements (filing_nid);
        CREATE INDEX IF NOT EXISTS elements_class_status ON elements (classification, status);

        -- /cal/v101/summaries returns one row per summary line rather than the
        -- Summary element, so the full pull keeps the lines as delivered.
        CREATE TABLE IF NOT EXISTS summary_lines (
          element_nid text NOT NULL,
          filing_nid text NOT NULL,
          record_type text NOT NULL,
          line_item text NOT NULL,
          amount_a double precision,
          amount_b double precision,
          PRIMARY KEY (element_nid, record_type, line_item)
        );

        CREATE TABLE IF NOT EXISTS state (
          key text PRIMARY KEY,
          value jsonb NOT NULL
        );
      SQL
      @conn.exec(File.read(File.expand_path("sql/views_#{@mode}.sql", __dir__)))
    end

    def drop
      @conn.exec("DROP SCHEMA IF EXISTS #{@schema} CASCADE")
    end

    def truncate
      @conn.exec('TRUNCATE filings, filers, elements, summary_lines')
    end

    # Empties the store, sync cursor and subscription id included.
    def clear
      @conn.exec('TRUNCATE filings, filers, elements, summary_lines, state')
    end

    # Writes the whole store to one pg_dump archive (about 36 MB for Oakland),
    # so that a build starting on an empty machine can pick up where the last
    # one stopped. The archive holds only this store's schema, never the
    # tables the loader builds in public.
    def save(path)
      FileUtils.mkdir_p(File.dirname(File.expand_path(path)))
      self.class.shell('pg_dump', '--format=custom', "--schema=#{@schema}", "--file=#{path}", @database)
    end

    # Replaces a store with a saved one and returns it.
    def self.restore(mode, path, database: database_name)
      raise ArgumentError, "mode must be one of #{MODES.join(', ')}" unless MODES.include?(mode.to_s)

      ensure_database(database)
      conn = PG.connect(dbname: database)
      conn.exec('SET client_min_messages = warning')
      conn.exec("DROP SCHEMA IF EXISTS nf_#{mode} CASCADE")
      conn.close
      shell('pg_restore', '--no-owner', '--no-privileges', "--dbname=#{database}", path)
      new(mode, database: database)
    end

    def self.shell(*command)
      output, status = Open3.capture2e(*command)
      raise "#{command.first} failed:\n#{output}" unless status.success?
    end

    def transaction(&block)
      @conn.transaction(&block)
    end

    def state(key)
      row = @conn.exec_params('SELECT value FROM state WHERE key = $1', [key]).first
      row && JSON.parse(row['value'])
    end

    def set_state(key, value)
      @conn.exec_params(<<~SQL, [key, JSON.generate(value)])
        INSERT INTO state (key, value) VALUES ($1, $2::jsonb)
        ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value
      SQL
    end

    def count(relation, where = nil)
      @conn.exec("SELECT count(*) FROM #{relation}#{" WHERE #{where}" if where}").getvalue(0, 0).to_i
    end

    # Results of /filing/v101/filings.
    def upsert_filings(filings)
      exec_json(<<~SQL, filings)
        INSERT INTO filings (filing_nid, filer_nid, activity_type, data)
        SELECT f->>'filingNid', f->'filerMeta'->>'filerId', f->>'filingActivityType', f
        FROM jsonb_array_elements($1::jsonb) f
        ON CONFLICT (filing_nid) DO UPDATE
          SET filer_nid = EXCLUDED.filer_nid, activity_type = EXCLUDED.activity_type, data = EXCLUDED.data
      SQL
    end

    # Filing activities from a sync session; each carries a snapshot of the
    # filing as of that activity. The newest activity per filing wins.
    def upsert_filing_activities(activities)
      exec_json(<<~SQL, activities)
        INSERT INTO filings (filing_nid, filer_nid, activity_type, publish_sequence, data)
        SELECT DISTINCT ON (a->>'filingNid')
               a->>'filingNid', a->'filingSnapshot'->'filerMeta'->>'filerId',
               a->>'filingActivityType', (a->>'publishSequence')::bigint, a->'filingSnapshot'
        FROM jsonb_array_elements($1::jsonb) WITH ORDINALITY AS t(a, ord)
        ORDER BY a->>'filingNid', (a->>'publishSequence')::bigint DESC, ord DESC
        ON CONFLICT (filing_nid) DO UPDATE
          SET filer_nid = EXCLUDED.filer_nid, activity_type = EXCLUDED.activity_type,
              publish_sequence = EXCLUDED.publish_sequence, data = EXCLUDED.data
          WHERE EXCLUDED.publish_sequence >= filings.publish_sequence
      SQL
    end

    # Results of /filer/v101/filers.
    def upsert_filers(filers)
      exec_json(<<~SQL, filers)
        INSERT INTO filers (filer_nid, data)
        SELECT f->>'filerNid', f FROM jsonb_array_elements($1::jsonb) f
        ON CONFLICT (filer_nid) DO UPDATE SET data = EXCLUDED.data
      SQL
    end

    # Element activities, from a sync session or /filing/v101/element-activities.
    # An element is Filed and may later be Superseded or Deleted; the activity
    # with the highest publish sequence decides its status.
    def upsert_element_activities(activities)
      exec_json(<<~SQL, activities)
        INSERT INTO elements (element_nid, filing_nid, filer_nid, classification, element_type,
                              status, publish_sequence, model)
        SELECT DISTINCT ON (e->>'elementNid')
               e->>'elementNid', e->>'filingNid', e->>'filerNid', e->>'elementClassification',
               e->>'elementType', a->>'elementActivityType', (a->>'publishSequence')::bigint,
               e->'elementModel'
        FROM jsonb_array_elements($1::jsonb) WITH ORDINALITY AS t(a, ord),
             LATERAL (SELECT a->'element' AS e) el
        ORDER BY e->>'elementNid', (a->>'publishSequence')::bigint DESC, ord DESC
        ON CONFLICT (element_nid) DO UPDATE
          SET status = EXCLUDED.status, publish_sequence = EXCLUDED.publish_sequence,
              model = COALESCE(EXCLUDED.model, elements.model)
          WHERE EXCLUDED.publish_sequence >= elements.publish_sequence
      SQL
    end

    # Results of /cal/v101/transaction-elements?Parts=transaction. The
    # `transaction` part has the same shape as a Transaction element's model.
    def upsert_transactions(transactions)
      exec_json(<<~SQL, transactions)
        INSERT INTO elements (element_nid, filing_nid, filer_nid, classification, element_type,
                              status, publish_sequence, model)
        SELECT r->>'elementNid', r->>'filingNid', r->>'filerNid', 'Transaction', r->>'elementType',
               CASE r->>'elementStatus' WHEN 'Active' THEN 'Filed' ELSE r->>'elementStatus' END,
               COALESCE((r->>'publishSequence')::bigint, 0), r->'transaction'
        FROM jsonb_array_elements($1::jsonb) r
        ON CONFLICT (element_nid) DO UPDATE
          SET status = EXCLUDED.status, publish_sequence = EXCLUDED.publish_sequence,
              model = EXCLUDED.model
      SQL
    end

    # Results of /cal/v101/summaries.
    def upsert_summary_lines(lines)
      exec_json(<<~SQL, lines)
        INSERT INTO summary_lines (element_nid, filing_nid, record_type, line_item, amount_a, amount_b)
        SELECT r->>'elementNid', r->>'filingNid', r->>'recordType', r->>'lineItem',
               (r->>'amountA')::double precision, (r->>'amountB')::double precision
        FROM jsonb_array_elements($1::jsonb) r
        ON CONFLICT (element_nid, record_type, line_item) DO UPDATE
          SET amount_a = EXCLUDED.amount_a, amount_b = EXCLUDED.amount_b
      SQL
    end

    private

    # Hands a page of API results to Postgres as one jsonb parameter.
    # jsonb cannot hold NUL characters, so they are dropped.
    def exec_json(sql, records)
      return 0 if records.empty?

      @conn.exec_params(sql, [JSON.generate(records).gsub('\u0000', '')]).cmd_tuples
    end
  end
end
