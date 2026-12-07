# frozen_string_literal: true

require 'open3'
require 'tmpdir'
require_relative '../../netfile_v2/store'

# Saving and restoring is how the sync store gets from one Travis build to the
# next (bin/travis-netfile), so a restored store has to be the one that was saved.
describe NetfileV2::Store do
  source_database = 'disclosure-backend-store-spec'
  target_database = 'disclosure-backend-store-spec-target'

  let(:bin) { File.expand_path('../../bin/netfile-v2', __dir__) }
  let(:dir) { Dir.mktmpdir('store-spec') }
  let(:file) { File.join(dir, 'nested', 'nf_sync.dump') }
  let(:source) { described_class.new('sync', database: source_database).tap(&:clear) }

  after do
    source.conn.close
    FileUtils.remove_entry(dir)
  end

  after(:all) do
    admin = PG.connect(dbname: 'postgres')
    [source_database, target_database].each { |db| admin.exec(%(DROP DATABASE IF EXISTS "#{db}")) }
    admin.close
  end

  def fill(store)
    store.set_state('subscription_id', 'sub-1')
    store.set_state('sequence', 41)
    store.upsert_filers([{ 'filerNid' => 'filer-1', 'name' => 'Committee to Re-elect' }])
  end

  def run_bin(database, *args)
    Open3.capture2e({ 'DATABASE_NAME' => database }, RbConfig.ruby, bin, *args)
  end

  it 'restores what it saved into a database that has no store yet' do
    fill(source)
    source.save(file)
    restored = described_class.restore('sync', file, database: target_database)

    expect(restored.state('subscription_id')).to eq('sub-1')
    expect(restored.state('sequence')).to eq(41)
    expect(restored.conn.exec('SELECT data->>$1 FROM filers', ['name']).column_values(0)).to eq(['Committee to Re-elect'])
    # The loader's views came with it, and the store can be written to again.
    expect { restored.conn.exec('SELECT count(*) FROM current_transactions') }.not_to raise_error
    restored.set_state('sequence', 42)
    expect(restored.state('sequence')).to eq(42)
    restored.conn.close
  end

  it 'replaces a store that already holds something else' do
    fill(source)
    source.save(file)
    other = described_class.new('sync', database: target_database).tap(&:clear)
    other.set_state('subscription_id', 'sub-other')
    other.upsert_filers([{ 'filerNid' => 'filer-other' }])
    other.conn.close

    restored = described_class.restore('sync', file, database: target_database)
    expect(restored.state('subscription_id')).to eq('sub-1')
    expect(restored.conn.exec('SELECT filer_nid FROM filers').column_values(0)).to eq(['filer-1'])
    restored.conn.close
  end

  it 'leaves the other store and the loaded tables out of the archive' do
    fill(source)
    source.conn.exec('CREATE TABLE IF NOT EXISTS public.store_spec_loaded (x integer)')
    source.save(file)
    listing, = Open3.capture2e('pg_restore', '--list', file)

    expect(listing).to include('nf_sync')
    expect(listing).not_to include('store_spec_loaded')
    expect(listing).not_to include('nf_full')
  ensure
    source.conn.exec('DROP TABLE IF EXISTS public.store_spec_loaded')
  end

  describe 'bin/netfile-v2' do
    it 'saves a store that has a subscription and restores it elsewhere' do
      fill(source)
      output, status = run_bin(source_database, 'save-store', file)
      expect(status).to be_success, output
      expect(File.size?(file)).to be_truthy

      output, status = run_bin(target_database, 'restore-store', file)
      expect(status).to be_success, output
      expect(output).to include('through sequence 41')
    end

    it 'does not save a store that never subscribed, so it cannot replace a good one' do
      source
      output, status = run_bin(source_database, 'save-store', file)

      expect(status).to be_success, output
      expect(output).to include('nothing saved')
      expect(File.exist?(file)).to be(false)
    end

    it 'leaves the store alone when there is no saved file' do
      fill(source)
      output, status = run_bin(source_database, 'restore-store', File.join(dir, 'missing.dump'))

      expect(status).to be_success, output
      expect(output).to include('leaving the sync store as it is')
      expect(source.state('subscription_id')).to eq('sub-1')
    end
  end
end
