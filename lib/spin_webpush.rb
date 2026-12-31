# strict: true

require "openssl"
require "uri"
require_relative "spin_webpush/codec"
require_relative "spin_webpush/vapid"
require_relative "spin_webpush/encryption"
require_relative "spin_webpush/delivery"

# Web Push: RFC 8291 message encryption, RFC 8292 VAPID and delivery over Net::HTTP.
module SpinWebPush
  VERSION = "0.1.3"

  @init_count = (@init_count || 0) + 1

  def self.init_count = @init_count

  # The push services browsers use; their subdomains count too.
  HOSTS = %w[jmt17.google.com fcm.googleapis.com updates.push.services.mozilla.com web.push.apple.com notify.windows.com].freeze

  # What a browser's PushSubscription holds; p256dh and auth are base64url.
  class Subscription
    attr_reader :endpoint, :p256dh, :auth

    def initialize(endpoint:, p256dh:, auth:)
      @endpoint = endpoint
      @p256dh = p256dh
      @auth = auth
    end
  end

  # An https URL on the usual port, on one of hosts.
  def self.permitted_endpoint?(url, hosts: HOSTS)
    return false if url.bytesize > 2000 || !url.start_with?("https://")

    uri = URI(url)
    # strict: allow a URI has a nil port or user when it names none
    uri.port == 443 && uri.userinfo.nil? && push_host?(uri.host.to_s.downcase, hosts)
  rescue URI::InvalidURIError
    false
  end

  def self.push_host?(host, hosts) = hosts.any? { |allowed| host == allowed || host.end_with?(".#{allowed}") }

  # p256dh is a point on the curve, auth is 16 bytes.
  def self.valid_keys?(p256dh, auth)
    return false unless Codec.from_base64url(auth).bytesize == 16

    point = Codec.from_base64url(p256dh)
    point.bytesize == 65 && point.getbyte(0) == 4 && Codec.on_curve?(point)
  end
end
