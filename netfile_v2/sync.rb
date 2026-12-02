# frozen_string_literal: true

require 'digest'
require_relative 'client'
require_relative 'store'

module NetfileV2
  # Keeps the "sync" store current from NetFile's filing sync feed.
  #
  # A subscription is created once and its id kept in the store. Each run
  # opens sessions until the feed reports nothing new; a session exposes the
  # filing and element activities for one range of publish sequence numbers.
  # A session's activities are written in a single database transaction and
  # only then is the session completed, so an interrupted run resumes at the
  # same range. Replaying a range is harmless: writes are upserts keyed on
  # the element or filing and ordered by publish sequence.
  #
  # The first run replays the agency's whole history (about 70 sessions).
  #
  # NetFile keeps the subscription's cursor and the store keeps the data, and
  # a completed session is never offered again. If the two come apart (the
  # database was recreated after sessions were completed, or restored from an
  # older copy) the missing activities cannot be fetched. Each run checks
  # for that and, when it finds it, starts over with a new subscription, which
  # costs one first run.
  class Sync
    NAME_PREFIX = 'disclosure-backend-static'
    TOPICS = {
      'filing-activities' => :upsert_filing_activities,
      'element-activities' => :upsert_element_activities
    }.freeze

    # The subscription name for a store in this database on this Postgres
    # server. A new store cancels the subscriptions a lost store left behind
    # by their name, and everyone sharing an API key is the same owner to
    # NetFile, so each store needs a name no other store has: one machine's
    # databases, and different machines, all get different names. The name
    # stays the same when the database is dropped and recreated, which is
    # what lets the next first run find the old subscription and cancel it.
    # The name is a digest, so it says nothing about the machine or the person
    # running it.
    def self.default_name(conn)
      system_id, database = conn.exec('SELECT system_identifier, current_database() FROM pg_control_system()')
                                .values.first
      "#{NAME_PREFIX}-#{Digest::SHA256.hexdigest("#{system_id}/#{database}")[0, 12]}"
    end

    # NETFILE_SYNC_SUBSCRIPTION overrides the name; it has to be one no other
    # store uses.
    def initialize(client: Client.new, store: Store.new('sync'), log: $stderr,
                   name: ENV.fetch('NETFILE_SYNC_SUBSCRIPTION', nil))
      @client = client
      @store = store
      @log = log
      @name = name unless name.to_s.empty?
    end

    def name
      @name ||= self.class.default_name(@store.conn)
    end

    def run
      started = Time.now
      totals = Hash.new(0)
      subscription_id = ensure_subscription
      cancel_open_sessions(subscription_id)

      delivered = delivered_through(subscription_id)
      held = @store.state('sequence')
      if delivered && (held.nil? || delivered > held)
        subscription_id = rebuild(subscription_id, totals, "NetFile has delivered through #{delivered}, " \
                                                           "the store holds through #{held || 'nothing'}")
      end

      loop do
        opened = @client.post('/sync/v101/sessions', { subscriptionId: subscription_id })
        session = opened['session']
        break unless opened['syncDataAvailable'] && session

        # Ranges follow on from one another, so a session that starts past
        # the next sequence means something in between was never stored.
        expected = (@store.state('sequence') || -1) + 1
        if session['sequenceRangeBegin'] > expected
          @client.post("/sync/v101/sessions/#{session['id']}/commands/cancel", {})
          subscription_id = rebuild(subscription_id, totals, "the next session starts at " \
                                                             "#{session['sequenceRangeBegin']}, expected #{expected}")
          next
        end

        read_session(session).each { |topic, n| totals[topic] += n }
        totals['sessions'] += 1
      end

      # Filers are not a sync topic; the list is small enough to refetch.
      filers = 0
      @store.transaction do
        @client.each_page('/filer/v101/filers') { |rows, _| filers += @store.upsert_filers(rows) }
      end

      @store.set_state('last_run', { 'at' => Time.now.utc.iso8601, 'seconds' => (Time.now - started).round,
                                     'requests' => @client.requests, 'bytes' => @client.bytes,
                                     'counts' => totals.merge('filers' => filers) })
      @log&.puts format('sync: %<n>d sessions, %<f>d filing activities, %<e>d element activities, ' \
                        '%<s>d s, %<r>d requests, %<mb>.1f MB',
                        n: totals['sessions'], f: totals['filing-activities'], e: totals['element-activities'],
                        s: Time.now - started, r: @client.requests, mb: @client.bytes / 1e6)
      totals
    end

    # Cancels the subscription and forgets everything pulled through it.
    def reset
      if (id = @store.state('subscription_id'))
        cancel_open_sessions(id)
        cancel_subscription(id)
      end
      @store.drop
    end

    private

    # The subscription this store belongs to, creating one for an empty store.
    def ensure_subscription
      if (id = @store.state('subscription_id'))
        mine = subscriptions.find { |s| s['id'] == id }
        if mine && mine['subscriptionStatus'] == 'Active'
          return id if mine['subscriptionName'] == name

          raise Client::Error, "the sync store belongs to subscription #{mine['subscriptionName'].inspect}, but " \
                               "this database syncs as #{name.inspect}: the store was copied from another " \
                               'database, or NETFILE_SYNC_SUBSCRIPTION changed. Run `sync --reset` to start over ' \
                               'with a subscription of its own, or, if nothing else syncs through that ' \
                               "subscription, set NETFILE_SYNC_SUBSCRIPTION=#{mine['subscriptionName']}"
        end
        @log&.puts "subscription #{id} is #{mine ? mine['subscriptionStatus'].to_s.downcase : 'gone'}; starting over"
        @store.clear
      end

      id = create_subscription
      cancel_abandoned(id)
      id
    end

    # A store that was lost leaves its subscription behind, still active.
    # The listing can include subscriptions that are not ours, and other
    # stores share our owner when they use the same API key, so only those
    # with our owner and this store's name are canceled.
    def cancel_abandoned(current_id)
      known = subscriptions
      owner = known.find { |s| s['id'] == current_id }&.dig('owner')
      return unless owner

      known.each do |s|
        next if s['id'] == current_id
        next unless s['owner'] == owner && s['subscriptionName'] == name && s['subscriptionStatus'] == 'Active'

        @log&.puts "canceling abandoned subscription #{s['id']} (#{name})"
        cancel_subscription(s['id'])
      end
    end

    def create_subscription
      created = @client.post('/filing/v101/sync/subscribe',
                             { name: name, filter: { aid: @client.aid, topics: TOPICS.keys } })
      @store.set_state('subscription_id', created.fetch('id'))
      @log&.puts "created sync subscription #{created['id']} (#{name})"
      created['id']
    end

    def subscriptions
      rows = []
      @client.each_page('/sync/v101/subscriptions') { |page, _| rows.concat(page) }
      rows
    end

    def cancel_subscription(id)
      @client.post("/sync/v101/subscriptions/#{id}/commands/cancel", {})
    rescue Client::Error => e
      @log&.puts "  could not cancel subscription #{id}: #{e.message}"
    end

    # The last sequence number NetFile counts as handed over to us.
    def delivered_through(subscription_id)
      ends = []
      @client.each_page('/sync/v101/sessions', { SubscriptionId: subscription_id, Status: 'Completed' }) do |rows, _|
        rows.each do |s|
          ends << s['sequenceRangeEnd'] if s['subscriptionId'] == subscription_id && s['status'] == 'Completed'
        end
      end
      ends.compact.max
    end

    # Starts over: new subscription, empty store. Once per run, so a feed that
    # never lines up fails instead of looping.
    def rebuild(subscription_id, totals, why)
      raise Client::Error, "sync store still out of step after rebuilding: #{why}" if totals['rebuilds'].positive?

      @log&.puts "sync store is out of step with its subscription (#{why}); rebuilding from the start"
      totals['rebuilds'] += 1
      cancel_subscription(subscription_id)
      @store.clear
      create_subscription
    end

    # A run that died between opening and completing a session leaves it
    # Active. Nothing from it was committed, so cancel it and read it again.
    def cancel_open_sessions(subscription_id)
      open = @client.get('/sync/v101/sessions', SubscriptionId: subscription_id, Status: 'Active')
      (open['results'] || []).each do |session|
        next unless session['subscriptionId'] == subscription_id

        @log&.puts "canceling leftover session #{session['id']}"
        @client.post("/sync/v101/sessions/#{session['id']}/commands/cancel", {})
      end
    end

    def read_session(session)
      id = session['id']
      counts = {}
      @store.transaction do
        TOPICS.each do |topic, writer|
          counts[topic] = 0
          @client.each_page("/filing/v101/sync/sessions/#{id}/#{topic}") do |rows, _|
            @store.public_send(writer, rows)
            counts[topic] += rows.length
          end
        end
        @store.set_state('sequence', session['sequenceRangeEnd'])
      end
      @client.post("/sync/v101/sessions/#{id}/commands/complete", {})
      @log&.puts "  session #{session['sequenceRangeBegin']}-#{session['sequenceRangeEnd']}: " \
                 "#{counts['filing-activities']} filing, #{counts['element-activities']} element activities"
      counts
    rescue StandardError
      begin
        @client.post("/sync/v101/sessions/#{id}/commands/cancel", {})
      rescue Client::Error
        nil
      end
      raise
    end
  end
end
