# frozen_string_literal: true

require 'json'
require 'net/http'
require 'openssl'
require 'uri'

module NetfileV2
  # Thin client for NetFile's V2 Campaign API.
  #
  # Credentials come from the environment (NETFILE_API_KEY / NETFILE_API_SECRET)
  # and are sent as HTTP Basic auth. Every request carries the agency id (`aid`)
  # because the API rejects requests that do not name an agency.
  class Client
    BASE_URL = 'https://netfile.com/api/campaign'
    PAGE_SIZE = 1000
    MAX_ATTEMPTS = 5
    # Agency-wide element queries can take well over a minute.
    READ_TIMEOUT = 300

    class Error < StandardError; end

    attr_reader :aid, :requests, :bytes

    def initialize(key: ENV['NETFILE_API_KEY'], secret: ENV['NETFILE_API_SECRET'],
                   aid: ENV.fetch('NETFILE_AID', 'COAK'), log: $stderr)
      if key.to_s.empty? || secret.to_s.empty?
        raise Error, 'Set NETFILE_API_KEY and NETFILE_API_SECRET in the environment.'
      end

      @key = key
      @secret = secret
      @aid = aid
      @log = log
      @base = URI(BASE_URL)
      @requests = 0
      @bytes = 0
    end

    def get(path, params = {})
      request(Net::HTTP::Get, path, params)
    end

    def post(path, body = {}, params = {})
      request(Net::HTTP::Post, path, params, body)
    end

    # Yields each page's `results` array along with the page envelope (which
    # carries totalCount). The sync topic endpoints page the same way.
    def each_page(path, params = {}, page_size: PAGE_SIZE)
      offset = 0
      loop do
        page = get(path, params.merge(limit: page_size, offset: offset))
        results = page['results'] || []
        yield results, page
        break unless page['hasNextPage'] && !results.empty?

        offset += results.length
      end
    end

    private

    def request(klass, path, params, body = nil)
      uri = URI("#{BASE_URL}#{path}")
      uri.query = URI.encode_www_form({ aid: @aid }.merge(params))

      attempt = 0
      begin
        attempt += 1
        req = klass.new(uri)
        req.basic_auth(@key, @secret)
        req['Accept'] = 'application/json'
        if body
          req['Content-Type'] = 'application/json'
          req.body = JSON.generate(body)
        end

        res = http.request(req)
        @requests += 1
        @bytes += res.body.to_s.bytesize
        raise Retryable, "HTTP #{res.code}" if res.code.to_i >= 500
        raise Error, "#{klass::METHOD} #{path}: HTTP #{res.code} #{error_message(res)}" unless res.code.to_i == 200

        # Large pages occasionally arrive truncated; an unparseable body is
        # treated like any other transient failure.
        begin
          JSON.parse(res.body)
        rescue JSON::ParserError
          raise Retryable, "truncated or invalid JSON (#{res.body.to_s.bytesize} bytes)"
        end
      rescue Retryable, Timeout::Error, EOFError, IOError, SystemCallError,
             OpenSSL::SSL::SSLError, Net::HTTPBadResponse => e
        reset_connection
        if attempt >= MAX_ATTEMPTS
          raise Error, "#{klass::METHOD} #{path} failed after #{attempt} attempts: #{e.class}: #{e.message}"
        end

        wait = 2**attempt
        @log&.puts "  #{klass::METHOD} #{path}: #{e.message}; retry #{attempt} in #{wait}s"
        sleep wait
        retry
      end
    end

    class Retryable < StandardError; end
    private_constant :Retryable

    def http
      @http ||= Net::HTTP.start(@base.host, @base.port, use_ssl: true,
                                open_timeout: 30, read_timeout: READ_TIMEOUT)
    end

    def reset_connection
      @http&.finish
    rescue IOError
      nil
    ensure
      @http = nil
    end

    def error_message(res)
      JSON.parse(res.body)['message']
    rescue StandardError
      res.body.to_s[0, 200]
    end
  end
end
