# frozen_string_literal: true

require 'json'
require 'net/http'
require 'time'
require 'timeout'
require 'uri'

class SupervisorJudge
  # One Noul question to TypeSafe's System One API. Returns a validated Answer
  # or raises CannotJudge; nothing is coerced or guessed. Error bodies are
  # never read, since they may quote the request.
  class Typesafe
    # Pinned: aliases move. The response must name this exact id.
    MODEL = 'jev-1.16.0'
    HOSTS = { nil => 'api.typesafe.ai', 'auto' => 'api.typesafe.ai', 'us' => 'api.us.typesafe.ai' }.freeze
    PATH = '/v1/systemone'
    MAX_BODY = 64 * 1024
    # The first step of the supervisor backoff schedule.
    BACKOFF_S = 300
    RETRIED = [ 429, 529 ].freeze

    Answer = Data.define(:noul, :model, :usage)
    Response = Data.define(:status, :retry_after, :body)

    # The model id of the last response, even one that was rejected.
    attr_reader :seen_model, :usage

    # `http` is called with (request, uri, timeout_s) and returns a Response.
    def initialize(key:, region: nil, http: nil, sleeper: nil, max_wait_s: BACKOFF_S)
      host = HOSTS.fetch(region) { raise CannotJudge.new('unconfigured', detail: 'judge_region must be auto or us') }
      @key = key
      @uri = URI("https://#{host}#{PATH}")
      @http = http || self.class.method(:perform)
      @sleeper = sleeper || ->(seconds) { sleep(seconds) }
      @max_wait_s = max_wait_s
    end

    def inspect = "#<#{self.class.name} #{@uri.host}>"

    def noul(question, state, timeout_s:)
      parse(post(body(question, state), timeout_s), question.id)
    end

    # Reads at most MAX_BODY of a 200 and nothing of any other status. `throw`
    # leaves the session before Net::HTTP drains the rest. The outer timeout
    # bounds the attempt as a whole; the read timeout alone allows a slow drip.
    def self.perform(request, uri, timeout_s)
      Timeout.timeout(timeout_s) do
        catch(:done) do
          Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == 'https', open_timeout: timeout_s,
                                              read_timeout: timeout_s, write_timeout: timeout_s, max_retries: 0) do |http|
            http.request(request) { |response| throw :done, read(response) }
          end
        end
      end
    end

    def self.read(response)
      status = response.code.to_i
      text = +''
      if status == 200
        response.read_body do |chunk|
          text << chunk
          raise CannotJudge.new('invalid_output', detail: 'response too large') if text.bytesize > MAX_BODY
        end
      end
      Response.new(status: status, retry_after: response['retry-after'], body: text)
    end

    private

    def body(question, state)
      JSON.generate(model: MODEL, state: state,
                    questions: { question.id => { type: 'noul', instructions: question.instructions,
                                                  criteria: { true: question.yes, false: question.no } } })
    end

    # One retry each for 429 and 529.
    def post(payload, timeout_s)
      retried = []
      loop do
        response = attempt(payload, timeout_s)
        status = response.status
        return response.body if status == 200

        wait = wait_for(response)
        raise CannotJudge, "http_#{status}" if !RETRIED.include?(status) || retried.include?(status) || wait > @max_wait_s

        retried << status
        @sleeper.call(wait)
      end
    end

    def attempt(payload, timeout_s)
      request = Net::HTTP::Post.new(@uri)
      request['Authorization'] = "Bearer #{@key}"
      request['Content-Type'] = 'application/json'
      request['Accept'] = 'application/json'
      request['Accept-Encoding'] = 'identity'
      request.body = payload
      @http.call(request, @uri, timeout_s)
    rescue CannotJudge
      raise
    rescue Timeout::Error, Errno::ETIMEDOUT
      raise CannotJudge.new('timeout'), cause: nil
    rescue SystemCallError, IOError, SocketError, OpenSSL::SSL::SSLError, Net::ProtocolError, Net::HTTPBadResponse => e
      raise CannotJudge.new('unreachable', detail: e.class.name), cause: nil
    end

    # 429 follows retry-after (seconds or an HTTP date); 529, and a 429 that
    # names no wait, take the backoff step.
    def wait_for(response)
      value = response.retry_after.to_s.strip
      return BACKOFF_S if response.status != 429 || value.empty?

      seconds = Float(value, exception: false) || (Time.httpdate(value) - Time.now)
      seconds.clamp(0, Float::INFINITY)
    rescue ArgumentError
      BACKOFF_S
    end

    def parse(text, id)
      text = text.to_s.dup.force_encoding('UTF-8')
      invalid!('not UTF-8') unless text.valid_encoding?
      data = JSON.parse(text, allow_duplicate_key: false)
      invalid!('not an object') unless data.is_a?(Hash)
      @seen_model = readable_model(data['model'])
      @usage = checked_usage(data['usage'])
      invalid!('another model answered') unless data['model'] == MODEL
      invalid!('usage is missing or malformed') unless @usage
      Answer.new(noul: checked_noul(data['answers'], id), model: MODEL, usage: @usage)
    rescue JSON::ParserError
      raise CannotJudge.new('invalid_output', detail: 'not JSON'), cause: nil
    end

    def checked_noul(answers, id)
      invalid!('answers do not match the question') unless answers.is_a?(Hash) && answers.keys == [ id ]
      answer = answers[id]
      invalid!('not a noul answer') unless answer.is_a?(Hash) && answer['type'] == 'noul'
      value = answer['noul']
      number = value.is_a?(Integer) || (value.is_a?(Float) && value.finite?)
      invalid!('noul is not a number from 0 to 1') unless number && value.between?(0, 1)
      value
    end

    def checked_usage(usage)
      return nil unless usage.is_a?(Hash)

      counts = usage.values_at('input_tokens', 'output_tokens')
      return nil unless counts.all? { |n| n.is_a?(Integer) && !n.negative? }

      { input_tokens: counts[0], output_tokens: counts[1] }
    end

    # Logged and printed, so anything but a plain id is named, not repeated.
    def readable_model(value) = value.is_a?(String) && value.match?(/\A[\w.:-]{1,64}\z/) ? value : 'unreadable'

    def invalid!(detail) = raise(CannotJudge.new('invalid_output', detail: detail))
  end
end
