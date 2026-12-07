# frozen_string_literal: true

require 'json'
require 'open3'
require_relative 'store'

module NetfileV2
  # Builds the tables the rest of the pipeline reads ("A-Contributions",
  # "E-Expenditure", "Summary", ...) from a store, in the public schema of the
  # store's database. This is what `make import` runs: the tables are created
  # from the dbschema/*.sql files the CSV import used, and the same clean-up
  # scripts run afterwards.
  #
  # The legacy sheets repeat the report's cover page on every row, so each row
  # is a transaction joined to a header built from the filing and its Cover
  # element. Which sheet a transaction belongs on is its `formType`, which uses
  # the same codes as the legacy Form_Type column.
  class Loader
    ROOT = File.expand_path('..', __dir__)

    # Legacy table => transaction formType values.
    TABLES = {
      'A-Contributions' => %w[A],
      'B1-Loans' => %w[B1],
      'B2-Loans' => %w[B2],
      'C-Contributions' => %w[C],
      'D-Expenditure' => %w[D],
      'E-Expenditure' => %w[E],
      'F-Expenses' => %w[F],
      'F461P5-Expenditure' => %w[F461P5],
      'F465P3-Expenditure' => %w[F465P3],
      'F496P3-Contributions' => %w[F496P3],
      'G-Expenditure' => %w[G],
      'H-Loans' => %w[H],
      'I-Contributions' => %w[I],
      '496' => %w[F496],
      '497' => %w[F497P1 F497P2]
    }.freeze
    SUMMARY = 'Summary'

    # Cover entityCode => legacy Committee_Type.
    COMMITTEE_TYPES = {
      'ControlledCommittee' => 'CTL',
      'RecipientCommittee' => 'RCP',
      'CandidateOfficeHolder' => 'CAO',
      'BallotMeasureCommittee' => 'BMC',
      'MajorDonor' => 'MDI',
      'SlateMailerOrganization' => 'SMO'
    }.freeze

    # Cover page values => the CAL codes the export uses for them.
    OFFICE_CODES = {
      'CityCouncilMember' => 'CCM', 'Mayor' => 'MAY', 'BoardOfEducation' => 'BED', 'CityAttorney' => 'CAT',
      'CountySupervisor' => 'CSU', 'DistrictAttorney' => 'DAT', 'StateSenator' => 'SEN',
      'StateAssemblyPerson' => 'ASM', 'AttorneyGeneral' => 'ATT', 'BoardOfEqualizationMember' => 'BOE',
      'CommunityCollegeBoard' => 'CCB', 'CountyCounsel' => 'COU', 'Other' => 'OTH'
    }.freeze
    JURISDICTION_CODES = {
      'City' => 'CIT', 'County' => 'CTY', 'Local' => 'LOC', 'Statewide' => 'STW', 'SenateDistrict' => 'SEN',
      'AssemblyDistrict' => 'ASM', 'Other' => 'OTH'
    }.freeze
    SUPPORT_CODES = { 'Support' => 'S', 'Oppose' => 'O' }.freeze

    def self.model(key)
      "t.model->>'#{key}'"
    end

    def self.coded(expr, codes)
      "CASE #{expr} #{codes.map { |value, code| "WHEN '#{value}' THEN '#{code}'" }.join(' ')} END"
    end

    def self.cover(key)
      "h.cover->>'#{key}'"
    end

    # The export writes flags as an X in the cell.
    def self.flag(expr)
      "CASE WHEN #{expr} = 'true' THEN 'X' END"
    end

    def self.name_parts(column_prefix, key_prefix)
      %w[L F T S].to_h { |part| ["#{column_prefix}#{part}", model("#{key_prefix}#{part}")] }
    end

    # Legacy column => SQL expression giving its value as text. The same column
    # name means the same thing on every sheet it appears on, so one map covers
    # all of them. Columns not listed here are left NULL; the export leaves
    # tblCover_Office_Cd and tblCover_Offic_Dscr empty too.
    COLUMNS = {
      'Filer_ID' => 'h.filer_id',
      'Filer_NamL' => 'h.filer_naml',
      'Report_Num' => 'h.report_num',
      'Committee_Type' => 'h.committee_type',
      'Rpt_Date' => 'h.rpt_date',
      'From_Date' => 'h.from_date',
      'Thru_Date' => 'h.thru_date',
      'Elect_Date' => 'h.elect_date',
      'Rpt_ID_Num' => cover('reportIdNumber'),

      'Rec_Type' => model('recType'),
      'Form_Type' => model('formType'),
      'Tran_ID' => model('tranId'),
      'Entity_Cd' => model('entityCd'),
      'Cmte_ID' => model('cmteId'),
      'Memo_Code' => flag(model('memoCode')),
      'Memo_RefNo' => model('memoRefNo'),
      'BakRef_TID' => model('bakRefTID'),
      'XRef_SchNm' => model('xrefSchNum'),
      'XRef_Match' => flag(model('xrefMatch')),

      # Schedules A, C, I and F496P3: the contributor.
      **name_parts('Tran_Nam', 'tranNam'),
      'Tran_Adr1' => model('tranAdr1'),
      'Tran_Adr2' => model('tranAdr2'),
      'Tran_City' => model('tranCity'),
      'Tran_State' => model('tranST'),
      'Tran_Zip4' => model('tranZip4'),
      'Tran_Emp' => model('tranEmp'),
      'Tran_Occ' => model('tranOcc'),
      'Tran_Self' => model('tranSelf'),
      'Tran_Type' => model('tranType'),
      'Tran_Date' => model('tranDate'),
      'Tran_Date1' => model('tranDate1'),
      'Tran_Amt1' => model('tranAmt1'),
      'Tran_Amt2' => model('tranAmt2'),
      'Tran_Dscr' => model('tranDscr'),
      'Loan_Rate' => model('loanRate'),
      'Int_CmteId' => model('intCmteId'),

      # Schedules D, E, F, G, F461P5 and F465P3: the payee.
      **name_parts('Payee_Nam', 'tranNam'),
      'Payee_Adr1' => model('tranAdr1'),
      'Payee_Adr2' => model('tranAdr2'),
      'Payee_City' => model('tranCity'),
      'Payee_State' => model('tranST'),
      'Payee_Zip4' => model('tranZip4'),
      'Expn_Date' => model('tranDate'),
      'Amount' => model('tranAmt1'),
      'Cum_YTD' => model('tranAmt2'),
      'Expn_ChkNo' => model('tranChkNo'),
      'Expn_Code' => model('tranCode'),
      'Expn_Dscr' => model('tranDscr'),
      **name_parts('Agent_Nam', 'intrNam'),
      'G_From_E_F' => model('gFromEF'),
      'Beg_Bal' => model('begBal'),
      'Amt_Incur' => model('amtIncur'),
      'Amt_Paid' => model('amtPaid'),
      'End_Bal' => model('endBal'),

      # Schedules B1, B2 and H: the lender.
      **name_parts('Lndr_Nam', 'tranNam'),
      'Loan_Adr1' => model('tranAdr1'),
      'Loan_Adr2' => model('tranAdr2'),
      'Loan_City' => model('tranCity'),
      'Loan_ST' => model('tranST'),
      'Loan_Zip4' => model('tranZip4'),
      'Loan_Date1' => model('loanDate1'),
      'Loan_Date2' => model('loanDate2'),
      **(1..8).to_h { |n| ["Loan_Amt#{n}", model("loanAmt#{n}")] },
      'Loan_EMP' => model('tranEmp'),
      'Loan_OCC' => model('tranOcc'),
      'Loan_Self' => model('tranSelf'),
      'B2Lender_Name-Inter_name' => model('intrNamL'),

      # Forms 496 and 497.
      'Exp_Date' => model('tranDate'),
      'Date_Thru' => model('tranDate1'),
      **name_parts('Enty_Nam', 'tranNam'),
      'Enty_Adr1' => model('tranAdr1'),
      'Enty_Adr2' => model('tranAdr2'),
      'Enty_City' => model('tranCity'),
      'Enty_ST' => model('tranST'),
      'Enty_Zip4' => model('tranZip4'),
      'Ctrib_Emp' => model('tranEmp'),
      'Ctrib_Occ' => model('tranOcc'),
      'Ctrib_Self' => flag(model('tranSelf')),
      'Ctrib_Date' => model('tranDate'),
      'Elec_Date' => model('elecDate'),

      # Treasurer and intermediary; the sheets disagree on the column names.
      **name_parts('Tres_Nam', 'tresNam'),
      'Tres_Adr1' => model('tresAdr1'),
      'Tres_Adr2' => model('tresAdr2'),
      'Tres_City' => model('tresCity'),
      'Tres_State' => model('tresST'),
      'Tres_ST' => model('tresST'),
      'Tres_Zip' => model('tresZip4'),
      'Tres_ZIP4' => model('tresZip4'),
      **name_parts('Intr_Nam', 'intrNam'),
      'Intr_Adr1' => model('intrAdr1'),
      'Intr_Adr2' => model('intrAdr2'),
      'Intr_City' => model('intrCity'),
      'Intr_State' => model('intrST'),
      'Intr_ST' => model('intrST'),
      'Intr_Zip4' => model('intrZip4'),
      'Intr_ZIP4' => model('intrZip4'),
      'Intr_Emp' => model('intrEmp'),
      'Intr_Occ' => model('intrOcc'),
      'Intr_Self' => model('intrSelf'),

      # Candidate or measure a transaction is about.
      **name_parts('Cand_Nam', 'candNam'),
      'Office_Cd' => model('officeCd'),
      'tblDetlTran_Office_Cd' => model('officeCd'),
      'Offic_Dscr' => model('officeDscr'),
      'tblDetlTran_Offic_Dscr' => model('officeDscr'),
      'Juris_Cd' => model('jurisCd'),
      'Juris_Dscr' => model('jurisDscr'),
      'Dist_No' => model('distNo'),
      'Off_S_H_Cd' => model('offSHCd'),
      'Bal_Name' => model('balName'),
      'Bal_Num' => model('balNum'),
      'Bal_Juris' => model('balJuris'),
      'Sup_Opp_Cd' => model('supOppCd'),

      # Form 461 part 5 repeats these cover page answers on each row.
      'EmplBus_CB' => flag(cover('employerBusinessIncludedCheckbox')),
      'Bus_Name' => cover('employerBusinessName'),
      'Bus_Inter' => cover('employerBusinessInterests'),
      'BusAct_CB' => flag(cover('businessActivityIncludedCheckbox')),
      'BusActvity' => cover('businessActivityDescription'),
      'Assoc_CB' => flag(cover('associationInterestsIncludedCheckbox')),
      'Assoc_Int' => cover('associationInterestsDescription'),
      'Other_CB' => flag(cover('otherIncludedCheckbox')),
      'Other_Int' => cover('otherDescription'),

      # Summary sheet.
      'Line_Item' => 't.line_item',
      'Amount_A' => 't.amount_a::text',
      'Amount_B' => 't.amount_b::text',
      'Amount_C' => 'NULL'
    }.freeze

    # On Schedules E and G the export fills these columns from the cover page
    # (the candidate a committee is controlled by, the measure it was formed
    # for) when the row does not name a candidate or measure of its own.
    COVER_FALLBACK_TABLES = %w[E-Expenditure G-Expenditure].freeze
    COVER_FALLBACKS = {
      'Cand_NamL' => "h.cover->'candidate'->>'lastName'",
      'Cand_NamF' => "h.cover->'candidate'->>'firstName'",
      'Cand_NamT' => "h.cover->'candidate'->>'prefix'",
      'Cand_NamS' => "h.cover->'candidate'->>'suffix'",
      'Office_Cd' => coded("h.cover->'candidateSeat'->>'officeSought'", OFFICE_CODES),
      'Offic_Dscr' => "h.cover->'candidateSeat'->>'officeSoughtDescription'",
      'Juris_Cd' => coded("h.cover->'candidateSeat'->>'jurisdiction'", JURISDICTION_CODES),
      'Juris_Dscr' => "h.cover->'candidateSeat'->>'jurisdictionDescription'",
      'Dist_No' => "h.cover->'candidateSeat'->>'districtNumber'",
      'Bal_Name' => cover('ballotMeasureName'),
      'Bal_Num' => cover('ballotMeasureNumber'),
      'Bal_Juris' => cover('ballotMeasureJurisdiction'),
      'Sup_Opp_Cd' => coded(cover('ballotMeasureSupportOrOppose'), SUPPORT_CODES)
    }.to_h { |column, from_cover| [column, "COALESCE(nf_text(#{COLUMNS.fetch(column)}), #{from_cover})"] }.freeze

    CASTS = { 'date' => 'nf_date', 'integer' => 'nf_int', 'double precision' => 'nf_float',
              'boolean' => 'nf_bool' }.freeze
    # A blank amount or checkbox is exported as 0 or False, never as an empty cell.
    DEFAULTS = { 'double precision' => '0', 'boolean' => 'false' }.freeze

    # Filings the sync feed delivers that NetFile's REST listing does not, and
    # whose transactions repeat those of a filing that is listed (committee
    # 1410943, September 23 to October 20, 2018; "Questions for NetFile", 1 in
    # the README). Loading both counts that money twice, so this one is left
    # out. The full pull never sees it, so for that store this changes nothing.
    IGNORED_FILINGS = %w[a382f875-6571-4f55-b1ab-4476922ed6b6].freeze

    Column = Struct.new(:name, :type, :required, :max_length)

    # Raised for a store no download has finished filling.
    class EmptyStore < StandardError; end

    # `since` limits the load to reports whose period ends (or, for reports
    # without a period, that were filed) on or after that date. The Makefile's
    # download target starts at 2013; pass nil to load everything NetFile has.
    def initialize(mode, store: Store.new(mode), since: ENV.fetch('V2_SINCE', '2013-01-01'), log: $stderr)
      @store = store
      @conn = store.conn
      @since = since.to_s.empty? ? nil : since
      @log = log
      @report = {}
    end

    def run
      started = Time.now
      check_store
      import_spreadsheets
      @conn.transaction do
        create_functions
        build_headers
        (TABLES.keys + [SUMMARY]).each { |table| recreate(table) }
        TABLES.each do |table, form_types|
          list = form_types.map { |f| @conn.escape_literal(f) }.join(', ')
          load(table, 'current_transactions', where: "t.model->>'formType' IN (#{list})",
                                              overrides: COVER_FALLBACK_TABLES.include?(table) ? COVER_FALLBACKS : {})
        end
        # The export has no summary lines for Form 450.
        load(SUMMARY, 'current_summary_lines', where: "t.form_type <> 'F450'",
                                               overrides: { 'Rec_Type' => "'SMRY'", 'Form_Type' => 't.form_type' })
      end
      finish_import
      record_load(started)
      print_report
      @report
    end

    private

    # Loading a store that no download has finished filling (the database was
    # just created or recreated, as `make import-cached` does, or the first
    # sync was interrupted) would replace the tables with empty or partial
    # ones without any error, and `make process` would build a site with no
    # money in it. A download records its last run only when it finishes.
    def check_store
      return if @store.state('last_run')

      raise EmptyStore, "the #{@store.mode} store in #{@store.database} has no finished download from NetFile, " \
                        'so there is nothing to import: run `make download` first, with the same V2_MODE'
    end

    # candidates, committees, referendums, ... come from Google Sheets, not
    # NetFile. Reuse the Makefile target against the same database; it reads the
    # CSVs `make download-spreadsheets` already put in downloads/csv.
    def import_spreadsheets
      shell('make', 'do-import-spreadsheets', "DATABASE_NAME=#{@store.database}")
    end

    # The steps `make import-data` runs after the sheets are loaded.
    def finish_import
      (TABLES.keys + [SUMMARY]).each do |table|
        shell('./bin/clean', @store.database, table)
        shell('./bin/fix-pending', @store.database, table)
      end
      @conn.exec(<<~SQL)
        CREATE TABLE IF NOT EXISTS public.calculations (
          id SERIAL PRIMARY KEY, subject_id integer, subject_type varchar(30), name varchar(40), value jsonb
        )
      SQL
      shell('./bin/remove_duplicate_transactions')
      shell('./bin/make_view')
      (TABLES.keys + [SUMMARY]).each do |table|
        @report[table]['final'] = @store.count("public.#{@conn.quote_ident(table)}")
      end
    end

    def shell(*command)
      env = { 'DATABASE_NAME' => @store.database, 'PATH' => "#{ROOT}/.venv/bin:#{ENV.fetch('PATH')}" }
      output, status = Open3.capture2e(env, *command, chdir: ROOT)
      return if status.success?

      raise "#{command.join(' ')} failed:\n#{output}"
    end

    # Casts that give NULL rather than abort the load. The dbschema types were
    # inferred from past exports (a zip code column that is an integer, a
    # Form_Type that is a boolean because every value was "F"), so one
    # unexpected value should cost a cell, not the night's import.
    def create_functions
      CASTS.each do |type, name|
        @conn.exec(<<~SQL)
          CREATE OR REPLACE FUNCTION public.#{name}(text) RETURNS #{type} LANGUAGE plpgsql IMMUTABLE AS $$
          BEGIN
            RETURN $1::#{type};
          EXCEPTION WHEN others THEN
            RETURN NULL;
          END $$
        SQL
      end
      # Cells reach the legacy tables trimmed, and csvsql turns blank cells and
      # its other "null values" into NULL, so an employer of "N/A" or "None" is
      # NULL in the tables the calculators read.
      @conn.exec(<<~SQL)
        CREATE OR REPLACE FUNCTION public.nf_text(text) RETURNS text LANGUAGE sql IMMUTABLE AS $$
          SELECT CASE WHEN lower(btrim($1, E' \\t\\r\\n')) IN ('', 'na', 'n/a', 'none', 'null', '.') THEN NULL
                      ELSE btrim($1, E' \\t\\r\\n') END
        $$
      SQL
    end

    # One row per filing: what the legacy sheets repeat in their first columns.
    # The export takes these from the cover page as the filer typed it (so a
    # committee that filed before it had an FPPC number shows the id it used
    # then); filings that have no Cover element fall back to NetFile's own
    # record of the filing.
    def build_headers
      committee_type = COMMITTEE_TYPES.map { |code, type| "WHEN '#{code}' THEN '#{type}'" }.join(' ')
      @conn.exec(<<~SQL)
        CREATE TEMP TABLE nf_headers ON COMMIT DROP AS
        SELECT f.filing_nid,
               COALESCE(nf_text(c.model->>'filerId'),
                        f.data->'filerMeta'->'strings'->>'Registration_CA SOS') AS filer_id,
               COALESCE(nf_text(c.model->'filer'->>'fullName'), f.data->'filerMeta'->>'commonName') AS filer_naml,
               lpad(COALESCE(c.model->>'amendmentSequenceNumber',
                             f.data->'filingMeta'->>'amendmentSequence', '0'), 3, '0') AS report_num,
               -- Form 461 is the major donor report; its cover has no entity code.
               COALESCE(CASE c.model->>'entityCode' #{committee_type} END,
                        CASE WHEN f.data->'filingMeta'->>'specificationKey' LIKE 'CAL:FPPC461:%'
                             THEN 'MDI' END) AS committee_type,
               COALESCE(c.model->>'filingDate', f.data->'filingMeta'->>'legalFilingDate') AS rpt_date,
               COALESCE(c.model->>'startDate', f.data->'filingMeta'->>'startDate') AS from_date,
               COALESCE(c.model->>'endDate', f.data->'filingMeta'->>'endDate') AS thru_date,
               c.model->>'electionDate' AS elect_date,
               c.model AS cover
        FROM filings f
        LEFT JOIN covers c USING (filing_nid)
        WHERE f.activity_type IS DISTINCT FROM 'Deleted'
          AND f.filing_nid <> ALL (ARRAY[#{IGNORED_FILINGS.map { |nid| @conn.escape_literal(nid) }.join(', ')}]::text[]);
        CREATE INDEX ON nf_headers (filing_nid);
      SQL
      if @since
        @conn.exec_params(<<~SQL, [@since])
          DELETE FROM nf_headers WHERE COALESCE(nf_date(thru_date), nf_date(rpt_date)) < $1::date
        SQL
      end
      @conn.exec('ANALYZE nf_headers')
    end

    def recreate(table)
      @conn.exec("DROP TABLE IF EXISTS public.#{@conn.quote_ident(table)} CASCADE")
      @conn.exec("SET search_path = public; #{File.read(File.join(ROOT, 'dbschema', "#{table}.sql"))}; " \
                 "SET search_path = #{@store.schema}, public")
    end

    def columns(table)
      @conn.exec_params(<<~SQL, [table]).map do |r|
        SELECT column_name, data_type, is_nullable, character_maximum_length
        FROM information_schema.columns
        WHERE table_schema = 'public' AND table_name = $1
        ORDER BY ordinal_position
      SQL
        Column.new(r['column_name'], r['data_type'], r['is_nullable'] == 'NO', r['character_maximum_length']&.to_i)
      end
    end

    # Stages the rows as text, then inserts those that satisfy the table's
    # NOT NULL constraints, keeping count of what did not fit.
    def load(table, relation, where: nil, overrides: {})
      cols = columns(table)
      staged = cols.map do |c|
        "nf_text(#{overrides[c.name] || COLUMNS[c.name] || 'NULL'}) AS #{@conn.quote_ident(c.name)}"
      end
      @conn.exec('DROP TABLE IF EXISTS nf_stage')
      @conn.exec(<<~SQL)
        CREATE TEMP TABLE nf_stage ON COMMIT DROP AS
        SELECT #{staged.join(', ')}
        FROM #{relation} t
        JOIN nf_headers h USING (filing_nid)
        #{"WHERE #{where}" if where}
      SQL

      typed = cols.to_h { |c| [c, typed_expression(c)] }
      required = cols.select { |c| c.required && !DEFAULTS.key?(c.type) }
      checks = { 'staged' => 'count(*)' }
      required.each { |c| checks["missing #{c.name}"] = "count(*) FILTER (WHERE #{typed[c]} IS NULL)" }
      cols.each do |c|
        q = @conn.quote_ident(c.name)
        if CASTS.key?(c.type)
          checks["not #{c.type} #{c.name}"] = "count(*) FILTER (WHERE #{q} IS NOT NULL AND #{CASTS[c.type]}(#{q}) IS NULL)"
        elsif c.max_length
          checks["truncated #{c.name}"] = "count(*) FILTER (WHERE length(#{q}) > #{c.max_length})"
        end
      end
      counts = @conn.exec("SELECT #{checks.values.join(', ')} FROM nf_stage").values.first.map(&:to_i)
      problems = checks.keys.zip(counts).to_h.reject { |_, n| n.zero? }
      staged_rows = problems.delete('staged') || 0

      loaded = @conn.exec(<<~SQL).cmd_tuples
        INSERT INTO public.#{@conn.quote_ident(table)} (#{cols.map { |c| @conn.quote_ident(c.name) }.join(', ')})
        SELECT #{typed.values.join(', ')}
        FROM nf_stage
        #{"WHERE #{required.map { |c| "#{typed[c]} IS NOT NULL" }.join(' AND ')}" unless required.empty?}
      SQL
      @report[table] = { 'staged' => staged_rows, 'loaded' => loaded, 'problems' => problems }
    end

    def typed_expression(column)
      q = @conn.quote_ident(column.name)
      if (cast = CASTS[column.type])
        default = DEFAULTS[column.type] if column.required
        default ? "COALESCE(#{cast}(#{q}), #{default})" : "#{cast}(#{q})"
      elsif column.max_length
        "left(#{q}, #{column.max_length})"
      else
        q
      end
    end

    def record_load(started)
      @conn.exec(<<~SQL)
        DROP TABLE IF EXISTS public.nf_load;
        CREATE TABLE public.nf_load (mode text, pulled_at timestamptz, loaded_at timestamptz, since date,
                                     seconds integer, report jsonb);
      SQL
      # pulled_at is when the store was last filled from NetFile; process.rb
      # reports it as the date of the data.
      @conn.exec_params('INSERT INTO public.nf_load VALUES ($1, $2, now(), $3, $4, $5::jsonb)',
                        [@store.mode, @store.state('last_run')&.fetch('at', nil), @since,
                         (Time.now - started).round, JSON.generate(@report)])
    end

    # "loaded" is what fit the tables; "final" is what is left once the
    # pipeline's own clean-up has removed undated and duplicate rows.
    def print_report
      return unless @log

      @log.puts format('%-22s %8s %8s %8s', "from #{@store.mode} store", 'staged', 'loaded', 'final')
      @report.each do |table, r|
        @log.puts format('%-22s %8d %8d %8d', table, r['staged'], r['loaded'], r['final'])
        r['problems'].each { |what, n| @log.puts format('%-22s   %d %s', '', n, what) }
      end
    end
  end
end
