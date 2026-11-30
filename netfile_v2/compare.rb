# frozen_string_literal: true

require 'json'
require 'pg'
require_relative 'store'
require_relative 'loader'
require_relative 'sync'

module NetfileV2
  # Checks on the V2 data: what each store holds, whether the two ingest
  # paths delivered the same data, and whether the tables built from it match
  # the ones the old pipeline built from NetFile's Excel export.
  class Compare
    TABLES = (Loader::TABLES.keys + [Loader::SUMMARY]).freeze

    # Columns that identify a row within a legacy table.
    KEYS = Hash.new(%w[Filer_ID From_Date Thru_Date Report_Num Tran_ID]).merge(
      '496' => %w[Filer_ID Rpt_ID_Num Report_Num Tran_ID],
      '497' => %w[Filer_ID Rpt_ID_Num Report_Num Tran_ID],
      # Form 496 has no reporting period and reuses Tran_IDs from report to report.
      'F496P3-Contributions' => %w[Filer_ID Rpt_Date Report_Num Tran_ID Tran_Date Tran_Amt1],
      'Summary' => %w[Filer_ID From_Date Thru_Date Report_Num Form_Type Line_Item]
    ).freeze
    # The parts of a key that say which report a row came from.
    REPORT = %w[Report_Num From_Date Thru_Date Rpt_ID_Num Rpt_Date].freeze
    AMOUNTS = %w[Tran_Amt1 Amount Loan_Amt1 Amount_A].freeze
    # Amounts are floats on both sides; anything under half a cent is noise.
    TOLERANCE = 0.005

    def initialize(out: $stdout)
      @out = out
      Store.ensure_database
      @conn = PG.connect(dbname: Store.database_name)
      @conn.exec('SET client_min_messages = warning')
    end

    # What each store holds and when it was last filled.
    def status
      Store::MODES.each do |mode|
        store = Store.new(mode)
        @out.puts "#{mode} store (#{store.schema})"
        if (run = store.state('last_run'))
          @out.puts format('  last run %s: %d s, %d requests, %.1f MB',
                           run['at'], run['seconds'], run['requests'], run['bytes'] / 1e6)
        else
          @out.puts '  never run'
        end
        if mode == 'sync'
          name = ENV.fetch('NETFILE_SYNC_SUBSCRIPTION', '')
          name = Sync.default_name(store.conn) if name.empty?
          @out.puts "  subscription #{store.state('subscription_id') || '(none yet)'}, syncs as #{name}"
        end
        @out.puts format('  %-34s %8d', 'filings', store.count('filings'))
        @out.puts format('  %-34s %8d', 'filers', store.count('filers'))
        @out.puts format('  %-34s %8d', 'summary lines', store.count('current_summary_lines'))
        store.conn.exec(<<~SQL).each_row { |c, s, n| @out.puts format('  %-34s %8d', "#{c} #{s}", n) }
          SELECT classification, status, count(*) FROM elements GROUP BY 1, 2 ORDER BY 1, 2
        SQL
        store.conn.close
      end
      load = last_load
      return @out.puts('legacy-shaped tables: not loaded') unless load

      @out.puts "legacy-shaped tables (public), loaded #{load['loaded_at']} from the #{load['mode']} store " \
                "in #{load['seconds']} s, reports since #{load['since'] || 'the beginning'}"
      report = JSON.parse(load['report'])
      TABLES.each { |table| @out.puts format('  %-34s %8d', table, report.dig(table, 'final') || 0) }
    end

    # Did the full pull and the sync feed deliver the same data?
    def stores
      Store::MODES.each { |mode| Store.new(mode).conn.close } # make sure the views exist
      live = "WHERE activity_type IS DISTINCT FROM 'Deleted'"
      sides('filings', 'filing_nid', full: "(SELECT * FROM nf_full.filings #{live}) x",
                                     sync: "(SELECT * FROM nf_sync.filings #{live}) x")
      sides('transactions', 'element_nid', differs: 'f.model IS DISTINCT FROM s.model', model: true)
      breakdown('  only in full, by what sync has for the element', <<~SQL)
        SELECT COALESCE(e.status, 'never delivered'), count(*)
        FROM nf_full.current_transactions f
        LEFT JOIN nf_sync.elements e USING (element_nid)
        WHERE NOT EXISTS (SELECT 1 FROM nf_sync.current_transactions s WHERE s.element_nid = f.element_nid)
        GROUP BY 1 ORDER BY 2 DESC
      SQL
      breakdown('  only in sync, by form of the filing', <<~SQL)
        SELECT COALESCE(g.data->'filingMeta'->>'specificationKey', 'filing not in sync store') ||
               CASE WHEN h.filing_nid IS NULL THEN ', filing not in full store' ELSE '' END, count(*)
        FROM nf_sync.current_transactions s
        LEFT JOIN nf_sync.filings g USING (filing_nid)
        LEFT JOIN nf_full.filings h USING (filing_nid)
        WHERE NOT EXISTS (SELECT 1 FROM nf_full.current_transactions f WHERE f.element_nid = s.element_nid)
        GROUP BY 1 ORDER BY 2 DESC
      SQL
      sides('covers', 'filing_nid', full: 'nf_full.covers', sync: 'nf_sync.covers',
                                    differs: 'f.model IS DISTINCT FROM s.model', model: true)
      sides('summary lines', 'filing_nid, form_type, line_item',
            full: 'nf_full.current_summary_lines', sync: 'nf_sync.current_summary_lines',
            differs: "abs(COALESCE(f.amount_a, 0) - COALESCE(s.amount_a, 0)) > #{TOLERANCE} OR " \
                     "abs(COALESCE(f.amount_b, 0) - COALESCE(s.amount_b, 0)) > #{TOLERANCE}")
      %w[full sync].each do |mode|
        other = mode == 'full' ? 'sync' : 'full'
        breakdown("  only in #{mode}, by form", <<~SQL)
          SELECT a.form_type, count(*)
          FROM nf_#{mode}.current_summary_lines a
          WHERE NOT EXISTS (SELECT 1 FROM nf_#{other}.current_summary_lines b
                            WHERE (b.filing_nid, b.form_type, b.line_item) = (a.filing_nid, a.form_type, a.line_item))
          GROUP BY 1 ORDER BY 2 DESC
        SQL
      end
    end

    # Are the tables the loader built the same as the old pipeline's? The
    # tables of a database imported from the Excel export are copied into a
    # `legacy` schema of this one (the other database is only read) and
    # matched row by row.
    def legacy(tables: TABLES, examples: false)
      load = last_load or raise 'nothing loaded yet: run `bin/netfile-v2 load MODE` first'
      source = ENV.fetch('LEGACY_DATABASE_NAME') do
        raise 'set LEGACY_DATABASE_NAME to a database imported from the Excel export'
      end
      raise 'LEGACY_DATABASE_NAME is the database being checked' if source == Store.database_name

      copy_legacy(source, tables)
      @out.puts "legacy = #{source}; v2 = #{Store.database_name}, loaded #{load['loaded_at']} " \
                "from the #{load['mode']} store"
      tables.to_h { |table| [table, compare_table(table, examples)] }
    end

    private

    def last_load
      return unless @conn.exec("SELECT to_regclass('public.nf_load')").getvalue(0, 0)

      @conn.exec('SELECT * FROM public.nf_load').first
    end

    # Counts rows on each side of a full-store/sync-store pair matched on `key`.
    def sides(label, key, full: 'nf_full.current_transactions', sync: 'nf_sync.current_transactions',
              differs: nil, model: false)
      both, only_full, only_sync, different = @conn.exec(<<~SQL).values.first.map(&:to_i)
        SELECT count(*) FILTER (WHERE f.present AND s.present),
               count(*) FILTER (WHERE s.present IS NULL),
               count(*) FILTER (WHERE f.present IS NULL),
               count(*) FILTER (WHERE f.present AND s.present AND (#{differs || 'false'}))
        FROM (SELECT true AS present, * FROM #{full}) f
        FULL JOIN (SELECT true AS present, * FROM #{sync}) s USING (#{key})
      SQL
      @out.puts format('%-14s %7d in both, %d only in full, %d only in sync%s', label, both, only_full, only_sync,
                       differs ? ", #{different} differ" : '')
      return unless model && different.positive?

      # Which fields differ, never their values: covers hold contact details.
      breakdown('  fields that differ', <<~SQL)
        SELECT k.key, count(*)
        FROM #{full} f
        JOIN #{sync} s USING (#{key}),
             LATERAL jsonb_object_keys(COALESCE(f.model, '{}') || COALESCE(s.model, '{}')) AS k(key)
        WHERE f.model IS DISTINCT FROM s.model AND f.model->k.key IS DISTINCT FROM s.model->k.key
        GROUP BY 1 ORDER BY 2 DESC LIMIT 12
      SQL
    end

    def breakdown(label, sql)
      rows = @conn.exec(sql).values
      return if rows.empty?

      @out.puts "#{label}: #{rows.map { |what, n| "#{n} #{what}" }.join(', ')}"
    end

    def copy_legacy(source, tables)
      src = PG.connect(dbname: source)
      @conn.exec('DROP SCHEMA IF EXISTS legacy CASCADE; CREATE SCHEMA legacy')
      tables.each do |table|
        q = @conn.quote_ident(table)
        columns = src.exec_params(<<~SQL, ["public.#{q}"]).values
          SELECT quote_ident(a.attname), format_type(a.atttypid, a.atttypmod)
          FROM pg_attribute a
          WHERE a.attrelid = to_regclass($1) AND a.attnum > 0 AND NOT a.attisdropped
          ORDER BY a.attnum
        SQL
        next if columns.empty?

        @conn.exec("CREATE TABLE legacy.#{q} (#{columns.map { |c| c.join(' ') }.join(', ')})")
        list = columns.map(&:first).join(', ')
        src.copy_data("COPY public.#{q} (#{list}) TO STDOUT") do
          @conn.copy_data("COPY legacy.#{q} (#{list}) FROM STDIN") do
            while (row = src.get_copy_data)
              @conn.put_copy_data(row)
            end
          end
        end
      end
    ensure
      src&.close
    end

    def column_types(schema, table)
      @conn.exec_params(<<~SQL, [schema, table]).values.to_h
        SELECT column_name, data_type FROM information_schema.columns
        WHERE table_schema = $1 AND table_name = $2 ORDER BY ordinal_position
      SQL
    end

    # Report_Num is "000" in some exports and "0" in others.
    def key_part(column, side = nil)
      q = [side, @conn.quote_ident(column)].compact.join('.')
      column == 'Report_Num' ? "NULLIF(regexp_replace(#{q}::text, '\\D', '', 'g'), '')::int::text" : "#{q}::text"
    end

    def key_array(columns)
      "ARRAY[#{columns.map { |c| key_part(c) }.join(', ')}]"
    end

    def compare_table(table, examples)
      q = @conn.quote_ident(table)
      types = column_types('legacy', table)
      return @out.puts("\n#{table}: not in the legacy database") if types.empty?

      key = KEYS[table]
      { 'legacy' => 'cmp_legacy', 'public' => 'cmp_v2' }.each do |schema, name|
        @conn.exec(<<~SQL)
          DROP TABLE IF EXISTS #{name};
          CREATE TEMP TABLE #{name} AS
          SELECT #{key_array(key)} AS k, #{key_array(key - %w[Report_Num])} AS k1,
                 #{key_array(key - REPORT)} AS k2, "Filer_ID"::text AS k3,
                 count(*) OVER (PARTITION BY #{key_array(key)}) AS copies, t.*
          FROM #{schema}.#{q} t;
          CREATE INDEX ON #{name} (k); CREATE INDEX ON #{name} (k1);
          CREATE INDEX ON #{name} (k2); CREATE INDEX ON #{name} (k3);
          ANALYZE #{name}
        SQL
      end

      amount = AMOUNTS.find { |c| types[c] == 'double precision' }
      total = amount ? "sum(#{@conn.quote_ident(amount)})" : 'NULL'
      result = { 'legacy' => side('cmp_legacy', 'cmp_v2', total), 'v2' => side('cmp_v2', 'cmp_legacy', total) }
      common = types.keys & column_types('public', table).keys
      result['matched'], result['columns'] = column_differences(common, types, examples)
      print_table(table, amount, result, common.size)
      result
    end

    # Row counts for one side and, for rows the other side lacks, how close
    # the nearest thing over there is.
    def side(name, other, total)
      rows, sum, shared = @conn.exec(<<~SQL).values.first
        SELECT count(*), #{total}, count(*) FILTER (WHERE copies > 1) FROM #{name}
      SQL
      unmatched = @conn.exec(<<~SQL).values.to_h { |why, n| [why, n.to_i] }
        SELECT CASE WHEN EXISTS (SELECT 1 FROM #{other} o WHERE o.k1 = r.k1) THEN 'under another report number'
                    WHEN EXISTS (SELECT 1 FROM #{other} o WHERE o.k2 = r.k2) THEN 'on another report'
                    WHEN EXISTS (SELECT 1 FROM #{other} o WHERE o.k3 = r.k3) THEN 'filer present, row absent'
                    ELSE 'filer absent' END, count(*)
        FROM #{name} r
        WHERE NOT EXISTS (SELECT 1 FROM #{other} o WHERE o.k = r.k)
        GROUP BY 1 ORDER BY 2 DESC
      SQL
      { 'rows' => rows.to_i, 'total' => sum&.to_f, 'shared_key' => shared.to_i, 'unmatched' => unmatched }
    end

    # Compares every column on the rows whose key is unique on both sides.
    # Text is compared twice: exactly, and ignoring case and spacing.
    def column_differences(columns, types, examples)
      loose = ->(e) { "NULLIF(upper(regexp_replace(btrim(#{e}::text), '\\s+', ' ', 'g')), '')" }
      checks = columns.flat_map do |c|
        q = @conn.quote_ident(c)
        if types[c] == 'double precision'
          exact = "abs(COALESCE(l.#{q}, 0) - COALESCE(v.#{q}, 0)) > #{TOLERANCE}"
          relaxed = exact
        else
          exact = "#{key_part(c, 'l')} IS DISTINCT FROM #{key_part(c, 'v')}"
          relaxed = "#{loose.call("l.#{q}")} IS DISTINCT FROM #{loose.call("v.#{q}")}"
        end
        ["count(*) FILTER (WHERE #{exact})", "count(*) FILTER (WHERE #{relaxed})",
         examples ? "min(format('%s | %s', l.#{q}, v.#{q})) FILTER (WHERE #{relaxed})" : 'NULL']
      end
      matched, *values = @conn.exec(<<~SQL).values.first
        SELECT count(*), #{checks.join(', ')}
        FROM cmp_legacy l JOIN cmp_v2 v USING (k)
        WHERE l.copies = 1 AND v.copies = 1
      SQL
      differing = columns.zip(values.each_slice(3)).filter_map do |column, (exact, relaxed, example)|
        [column, { 'exact' => exact.to_i, 'relaxed' => relaxed.to_i, 'example' => example }] if exact.to_i.positive?
      end
      [matched.to_i, differing.to_h]
    end

    def print_table(table, amount, result, compared)
      legacy, v2 = result.values_at('legacy', 'v2')
      @out.puts format("\n%-24s %14s %14s", table, 'legacy', 'v2')
      @out.puts format('  %-22s %14d %14d', 'rows', legacy['rows'], v2['rows'])
      if amount
        @out.puts format('  %-22s %14.2f %14.2f', "#{amount} total", legacy['total'] || 0, v2['total'] || 0)
      end
      @out.puts format('  %-22s %14d %14d', 'rows sharing a key', legacy['shared_key'], v2['shared_key'])
      @out.puts format('  %-22s %14d %14d', 'rows with no match',
                       legacy['unmatched'].values.sum, v2['unmatched'].values.sum)
      { 'legacy' => legacy, 'v2' => v2 }.each do |name, s|
        next if s['unmatched'].empty?

        @out.puts "    #{name}: #{s['unmatched'].map { |why, n| "#{n} #{why}" }.join(', ')}"
      end
      columns = result['columns']
      @out.puts format('  %d rows matched one to one; %d of %d columns differ%s', result['matched'], columns.size,
                       compared, columns.empty? ? '' : ' (rows: exact / ignoring case and spacing)')
      columns.each do |column, d|
        @out.puts format('    %-24s %7d %7d  %s', column, d['exact'], d['relaxed'], d['example'].to_s[0, 70])
      end
    end
  end
end
