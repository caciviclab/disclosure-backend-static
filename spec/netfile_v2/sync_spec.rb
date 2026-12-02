# frozen_string_literal: true

require_relative '../../netfile_v2/sync'

# Stands in for NetFile: a feed of numbered activities, subscriptions that
# each remember how far they have been read, and sessions over the next range.
class FakeNetfile
  SESSION_SIZE = 4

  attr_reader :aid, :requests, :bytes, :subscriptions, :sessions
  attr_accessor :head

  def initialize
    @aid = 'COAK'
    @requests = 0
    @bytes = 0
    @head = -1
    @subscriptions = []
    @sessions = []
  end

  def publish(count)
    @head += count
  end

  # The listing can include subscriptions that are not the caller's.
  def subscribe(name, owner: 'us')
    subscription = { 'id' => "sub-#{@subscriptions.length + 1}", 'owner' => owner, 'subscriptionName' => name,
                     'subscriptionStatus' => 'Active' }
    @subscriptions << subscription
    subscription
  end

  def active(name, owner: 'us')
    @subscriptions.select do |s|
      s['owner'] == owner && s['subscriptionName'] == name && s['subscriptionStatus'] == 'Active'
    end
  end

  # A reader that completed a session and then lost what it read.
  def read_and_forget(subscription_id)
    session = open_session(subscription_id)['session']
    session['status'] = 'Completed'
  end

  def get(path, params = {})
    @requests += 1
    case path
    when '/sync/v101/subscriptions' then { 'results' => @subscriptions }
    when '/sync/v101/sessions'
      { 'results' => @sessions.select do |s|
        s['subscriptionId'] == params[:SubscriptionId] && s['status'] == params[:Status]
      end }
    when %r{\A/filing/v101/sync/sessions/(.+)/(filing|element)-activities\z}
      { 'results' => activities(@sessions.find { |s| s['id'] == Regexp.last_match(1) }, Regexp.last_match(2)) }
    when '/filer/v101/filers' then { 'results' => [] }
    else raise "unexpected GET #{path}"
    end
  end

  # Same signature as Client#each_page, so a call that would not reach the
  # real one fails here too.
  def each_page(path, params = {}, page_size: 1000)
    page = get(path, params.merge(limit: page_size, offset: 0))
    yield page['results'], page
  end

  def post(path, body = {}, _params = {})
    @requests += 1
    case path
    when '/filing/v101/sync/subscribe' then subscribe(body[:name])
    when '/sync/v101/sessions' then open_session(body[:subscriptionId])
    when %r{\A/sync/v101/sessions/(.+)/commands/(complete|cancel)\z}
      session = @sessions.find { |s| s['id'] == Regexp.last_match(1) }
      session['status'] = Regexp.last_match(2) == 'complete' ? 'Completed' : 'Canceled'
      {}
    when %r{\A/sync/v101/subscriptions/(.+)/commands/cancel\z}
      @subscriptions.find { |s| s['id'] == Regexp.last_match(1) }['subscriptionStatus'] = 'Canceled'
      {}
    else raise "unexpected POST #{path}"
    end
  end

  private

  def open_session(subscription_id)
    raise NetfileV2::Client::Error, 'subscription is not active' unless
      @subscriptions.any? { |s| s['id'] == subscription_id && s['subscriptionStatus'] == 'Active' }

    done = @sessions.select { |s| s['subscriptionId'] == subscription_id && s['status'] == 'Completed' }
    first = (done.map { |s| s['sequenceRangeEnd'] }.max || -1) + 1
    return { 'syncDataAvailable' => false } if first > @head

    session = { 'id' => "session-#{@sessions.length + 1}", 'subscriptionId' => subscription_id, 'status' => 'Active',
                'sequenceRangeBegin' => first, 'sequenceRangeEnd' => [first + SESSION_SIZE - 1, @head].min }
    @sessions << session
    { 'syncDataAvailable' => true, 'session' => session }
  end

  # One filing and one transaction per sequence number.
  def activities(session, kind)
    (session['sequenceRangeBegin']..session['sequenceRangeEnd']).map do |n|
      if kind == 'filing'
        { 'filingNid' => "filing-#{n}", 'filingActivityType' => 'FiledOriginal', 'publishSequence' => n,
          'filingSnapshot' => { 'filingNid' => "filing-#{n}", 'filerMeta' => { 'filerId' => 'filer-1' } } }
      else
        { 'elementActivityType' => 'Filed', 'publishSequence' => n,
          'element' => { 'elementNid' => "element-#{n}", 'filingNid' => "filing-#{n}", 'filerNid' => 'filer-1',
                         'elementClassification' => 'Transaction', 'elementType' => 'F460A',
                         'elementModel' => { 'tranId' => "INC#{n}" } } }
      end
    end
  end
end

describe NetfileV2::Sync do
  database = 'disclosure-backend-v2-spec'
  other_database = 'disclosure-backend-v2-spec-other'
  name = 'odca-spec'

  let(:netfile) { FakeNetfile.new }
  let(:store) { NetfileV2::Store.new('sync', database: database) }
  let(:sync) { described_class.new(client: netfile, store: store, log: nil, name: name) }

  before { store.clear }
  after { store.conn.close }

  after(:all) do
    admin = PG.connect(dbname: 'postgres')
    [database, other_database].each { |db| admin.exec(%(DROP DATABASE IF EXISTS "#{db}")) }
    admin.close
  end

  def stored_sequences
    store.conn.exec('SELECT publish_sequence FROM elements ORDER BY 1').column_values(0).map(&:to_i)
  end

  it 'reads the whole feed into an empty store through a subscription with the configured name' do
    netfile.publish(10)
    totals = sync.run

    expect(netfile.active(name).length).to eq(1)
    expect(store.state('subscription_id')).to eq(netfile.active(name).first['id'])
    expect(stored_sequences).to eq((0..9).to_a)
    expect(store.count('filings')).to eq(10)
    expect(store.state('sequence')).to eq(9)
    expect(totals['sessions']).to eq(3)
  end

  it 'reads only what is new on a later run' do
    netfile.publish(10)
    sync.run
    netfile.publish(3)
    totals = sync.run

    expect(totals['sessions']).to eq(1)
    expect(totals['element-activities']).to eq(3)
    expect(totals['rebuilds']).to eq(0)
    expect(stored_sequences).to eq((0..12).to_a)
    expect(netfile.subscriptions.length).to eq(1)
  end

  it 'starts over when sessions were completed that the store never saved' do
    netfile.publish(10)
    sync.run
    first = store.state('subscription_id')
    netfile.publish(3)
    netfile.read_and_forget(first)
    netfile.publish(2)
    totals = sync.run

    expect(totals['rebuilds']).to eq(1)
    expect(stored_sequences).to eq((0..14).to_a)
    expect(store.state('sequence')).to eq(14)
    expect(store.state('subscription_id')).not_to eq(first)
    expect(netfile.active(name).map { |s| s['id'] }).to eq([store.state('subscription_id')])
  end

  it 'notices the missing sessions even when nothing new has been filed since' do
    netfile.publish(10)
    sync.run
    netfile.publish(3)
    netfile.read_and_forget(store.state('subscription_id'))

    expect(sync.run['rebuilds']).to eq(1)
    expect(stored_sequences).to eq((0..12).to_a)
  end

  it 'starts over when a session begins past the next sequence the store expects' do
    netfile.publish(10)
    sync.run
    netfile.publish(3)
    # The store is from an older run than NetFile's cursor, but the listing of
    # completed sessions does not show it.
    store.set_state('sequence', 5)
    allow(sync).to receive(:delivered_through).and_return(nil)

    expect(sync.run['rebuilds']).to eq(1)
    expect(stored_sequences).to eq((0..12).to_a)
  end

  it 'replays a session that was stored but not completed, without starting over' do
    netfile.publish(10)
    sync.run
    netfile.publish(3)
    # A run that died after committing the session and before completing it.
    netfile.post('/sync/v101/sessions', { subscriptionId: store.state('subscription_id') })
    store.set_state('sequence', 12)
    totals = sync.run

    expect(totals['rebuilds']).to eq(0)
    expect(netfile.sessions.map { |s| s['status'] }.last(2)).to eq(%w[Canceled Completed])
    expect(netfile.subscriptions.length).to eq(1)
    expect(stored_sequences).to eq((0..12).to_a)
  end

  it 'cancels the subscription a lost store left behind, and no one else\'s' do
    ours_elsewhere = netfile.subscribe('odca-travis')
    theirs = netfile.subscribe(name, owner: 'someone else')
    netfile.publish(10)
    sync.run
    abandoned = store.state('subscription_id')
    store.clear
    sync.run

    expect(netfile.subscriptions.find { |s| s['id'] == abandoned }['subscriptionStatus']).to eq('Canceled')
    expect(ours_elsewhere['subscriptionStatus']).to eq('Active')
    expect(theirs['subscriptionStatus']).to eq('Active')
    expect(netfile.active(name).map { |s| s['id'] }).to eq([store.state('subscription_id')])
    expect(stored_sequences).to eq((0..9).to_a)
  end

  it 'starts over when its subscription has been canceled' do
    netfile.publish(10)
    sync.run
    canceled = store.state('subscription_id')
    netfile.post("/sync/v101/subscriptions/#{canceled}/commands/cancel")
    netfile.publish(2)
    sync.run

    expect(store.state('subscription_id')).not_to eq(canceled)
    expect(stored_sequences).to eq((0..11).to_a)
  end

  it 'refuses a store that belongs to a subscription with another name' do
    netfile.publish(10)
    sync.run
    elsewhere = described_class.new(client: netfile, store: store, log: nil, name: 'odca-travis')

    expect { elsewhere.run }.to raise_error(NetfileV2::Client::Error, /belongs to subscription "odca-spec"/)
    expect(netfile.active(name).length).to eq(1)
    expect(stored_sequences).to eq((0..9).to_a)
  end

  context 'without a configured name' do
    let(:other_store) { NetfileV2::Store.new('sync', database: other_database).tap(&:clear) }

    after { other_store.conn.close }

    it 'names the subscription after the Postgres server and the database, without revealing either' do
      again = NetfileV2::Store.new('sync', database: database)
      own = described_class.default_name(store.conn)

      expect(own).to match(/\Adisclosure-backend-static-\h{12}\z/)
      expect(described_class.default_name(again.conn)).to eq(own)
      expect(described_class.default_name(other_store.conn)).not_to eq(own)
    ensure
      again&.conn&.close
    end

    # Two developers with the same API key are the same owner to NetFile, as
    # are two databases on one machine.
    it 'keeps two stores that share an owner from canceling each other\'s subscriptions' do
      one = described_class.new(client: netfile, store: store, log: nil, name: nil)
      two = described_class.new(client: netfile, store: other_store, log: nil, name: nil)
      netfile.publish(10)
      one.run
      two.run
      netfile.publish(3)
      totals = one.run

      expect(totals['rebuilds']).to eq(0)
      expect(netfile.subscriptions.map { |s| s['subscriptionStatus'] }).to eq(%w[Active Active])
      expect(store.state('subscription_id')).not_to eq(other_store.state('subscription_id'))
      expect(stored_sequences).to eq((0..12).to_a)
    end
  end
end
