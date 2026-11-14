# frozen_string_literal: true

require_relative 'client'
require_relative 'store'

module NetfileV2
  # Rebuilds the "full" store from scratch with paged REST queries, the V2
  # equivalent of the nightly bulk download. The whole pull runs in one
  # database transaction, so a failed run leaves the previous copy in place.
  class FullPull
    def initialize(client: Client.new, store: Store.new('full'), log: $stderr)
      @client = client
      @store = store
      @log = log
    end

    def run
      started = Time.now
      counts = {}
      @store.transaction do
        @store.truncate
        counts[:filers] = pull('/filer/v101/filers') { |rows| @store.upsert_filers(rows) }
        counts[:filings] = pull('/filing/v101/filings') { |rows| @store.upsert_filings(rows) }
        # Without Parts=transaction the API leaves the transaction detail out.
        counts[:transactions] = pull('/cal/v101/transaction-elements', Parts: 'transaction') do |rows|
          @store.upsert_transactions(rows)
        end
        counts[:summary_lines] = pull('/cal/v101/summaries') { |rows| @store.upsert_summary_lines(rows) }
        # Cover pages carry what the legacy sheets repeat on every row (FPPC id,
        # committee type, report period). Asking /filing-elements for them
        # agency-wide times out; the element-activity listing does not.
        counts[:cover_activities] = pull('/filing/v101/element-activities', ElementClassification: 'Cover') do |rows|
          @store.upsert_element_activities(rows)
        end
        verify(counts)
        @store.set_state('last_run', { 'at' => Time.now.utc.iso8601, 'seconds' => (Time.now - started).round,
                                       'requests' => @client.requests, 'bytes' => @client.bytes,
                                       'counts' => counts })
      end
      @log&.puts format('full pull: %<s>d s, %<r>d requests, %<mb>.1f MB',
                        s: Time.now - started, r: @client.requests, mb: @client.bytes / 1e6)
      counts
    end

    private

    def pull(path, params = {})
      started = Time.now
      seen = 0
      total = nil
      @client.each_page(path, params) do |rows, page|
        total = page['totalCount']
        yield rows
        seen += rows.length
        @log&.print "\r  #{path}: #{seen}/#{total}"
      end
      @log&.puts format('  (%.0f s)', Time.now - started)
      { 'fetched' => seen, 'total' => total }
    end

    # Offset paging over a live table can skip or repeat rows when filings
    # arrive mid-pull, so check what was stored against the totals reported.
    def verify(counts)
      stored = {
        filers: @store.count('filers'),
        filings: @store.count('filings'),
        transactions: @store.count('elements', "classification = 'Transaction'"),
        summary_lines: @store.count('summary_lines')
      }
      stored.each do |name, n|
        counts[name]['stored'] = n
        next if n == counts[name]['total']

        @log&.puts "  WARNING #{name}: stored #{n} distinct rows, API reported #{counts[name]['total']}"
      end
    end
  end
end
