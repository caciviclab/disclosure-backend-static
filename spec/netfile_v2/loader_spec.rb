# frozen_string_literal: true

require_relative '../../netfile_v2/loader'

describe NetfileV2::Loader do
  database = 'disclosure-backend-loader-spec'

  let(:store) { NetfileV2::Store.new('sync', database: database).tap(&:clear) }

  after { store.conn.close }

  after(:all) do
    admin = PG.connect(dbname: 'postgres')
    admin.exec(%(DROP DATABASE IF EXISTS "#{database}"))
    admin.close
  end

  # What `make import-cached` leaves: tables from the cache, no store.
  it 'refuses a store no download has filled, and leaves the tables as they are' do
    store.conn.exec('DROP TABLE IF EXISTS public."A-Contributions"')
    store.conn.exec('CREATE TABLE public."A-Contributions" ("Tran_ID" text)')
    store.conn.exec(%(INSERT INTO public."A-Contributions" VALUES ('INC1')))

    expect { described_class.new('sync', store: store, log: nil).run }
      .to raise_error(NetfileV2::Loader::EmptyStore, /no finished download.*make download/)
    expect(store.conn.exec('SELECT count(*) FROM public."A-Contributions"').getvalue(0, 0)).to eq('1')
  end

  # The sync feed delivers a filing that repeats another filing's transactions
  # (README, "Questions for NetFile", 1); loading both counts the money twice.
  it 'leaves the filings it is told to ignore out of the headers every table is built from' do
    ignored = described_class::IGNORED_FILINGS.first
    activities = [ignored, 'listed-filing'].each_with_index.map do |nid, n|
      { 'filingNid' => nid, 'filingActivityType' => 'FiledAmendment', 'publishSequence' => n,
        'filingSnapshot' => { 'filingNid' => nid, 'filerMeta' => { 'filerId' => 'filer-1' } } }
    end
    store.upsert_filing_activities(activities)
    loader = described_class.new('sync', store: store, log: nil)

    headers = store.conn.transaction do
      loader.send(:create_functions)
      loader.send(:build_headers)
      store.conn.exec('SELECT filing_nid FROM nf_headers').column_values(0)
    end

    expect(store.count('filings')).to eq(2)
    expect(headers).to eq(['listed-filing'])
  end
end
