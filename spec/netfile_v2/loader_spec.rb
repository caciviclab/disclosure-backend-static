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
end
