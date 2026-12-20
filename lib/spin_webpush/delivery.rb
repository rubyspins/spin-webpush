# frozen_string_literal: true

require "net/http"

module SpinWebPush
  TTL = 2_419_200 # four weeks: how long a service keeps a message for a device that is off
  TIMEOUT = 7

  # The push service's answer. retry_after is in seconds, 0 when it names none.
  Result = Struct.new(:status, :retry_after) do
    def success?
      status >= 200 && status < 300
    end

    # The subscription no longer exists: delete it.
    def gone?
      status == 404 || status == 410
    end

    # Busy or broken: try again after retry_after.
    def retry?
      status == 429 || status >= 500
    end
  end

  # Encrypts payload for subscription and posts it to its endpoint. Network errors and
  # timeouts raise. Check the endpoint with permitted_endpoint? before storing it.
  def self.deliver(subscription, payload, vapid:, subject:, ttl: TTL, urgency: "high", timeout: TIMEOUT)
    uri = URI(subscription.endpoint)
    request = Delivery.request(uri, ttl, urgency)
    request["authorization"] = vapid.authorization(subscription.endpoint, subject: subject)
    request.body = encrypt(payload, subscription)
    Delivery.post(Delivery.connection(uri, timeout), request)
  end

  module Delivery
    def self.request(uri, ttl, urgency)
      request = Net::HTTP::Post.new(uri.request_uri)
      request["content-type"] = "application/octet-stream"
      request["content-encoding"] = "aes128gcm"
      request["ttl"] = ttl.to_s
      request["urgency"] = urgency
      request
    end

    def self.connection(uri, timeout)
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = uri.scheme == "https"
      http.open_timeout = timeout
      http.read_timeout = timeout
      http.write_timeout = timeout
      http
    end

    def self.post(http, request)
      result = Result.new(0, 0)
      http.start do |connection|
        connection.request(request) { |response| result = answer(response) }
      end
      result
    end

    # The body is read in chunks and dropped.
    def self.answer(response)
      response.read_body { |_chunk| nil }
      Result.new(response.code.to_i, response["retry-after"].to_s.to_i.clamp(0, 3600))
    end
  end
end
