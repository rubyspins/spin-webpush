# strict: true

require "json"

module SpinWebPush
  # The application server's P-256 key pair, base64url, and its RFC 8292 signature.
  class Vapid
    attr_reader :public_key, :private_key

    # nil when neither VAPID_PUBLIC_KEY nor VAPID_PRIVATE_KEY is set.
    # Raises ArgumentError when they are not a key pair.
    def self.from_env
      public_key = ENV.fetch("VAPID_PUBLIC_KEY", "").strip
      private_key = ENV.fetch("VAPID_PRIVATE_KEY", "").strip
      return nil if public_key.empty? && private_key.empty?

      new(public_key:, private_key:)
    end

    def initialize(public_key:, private_key:)
      @public_key = public_key
      @private_key = private_key
      raise ArgumentError, "VAPID keys are not a P-256 key pair" unless pair?
    end

    # The Authorization header for endpoint's push service, valid for 12 hours.
    # subject is a mailto: or https: URL the service can write to about trouble.
    def authorization(endpoint, subject:, now: Time.now.to_i)
      claims = JSON.generate({ "aud" => origin(endpoint), "exp" => now + (12 * 3600), "sub" => subject })
      input = "#{Codec.base64url('{"typ":"JWT","alg":"ES256"}')}.#{Codec.base64url(claims)}"
      "vapid t=#{input}.#{Codec.base64url(sign(input))}, k=#{@public_key}"
    end

    private

    def pair?
      point = Codec.from_base64url(@public_key)
      scalar = Codec.from_base64url(@private_key)
      return false unless point.bytesize == 65 && scalar.bytesize == 32

      Codec.public_point(scalar) == point
    rescue OpenSSL::OpenSSLError
      false
    end

    def origin(endpoint)
      uri = URI(endpoint)
      base = "#{uri.scheme}://#{uri.host}"
      # strict: allow a URI has a nil port when its scheme has none
      uri.port == uri.default_port ? base : "#{base}:#{uri.port}"
    end

    # ES256: the r and s of the DER signature, 32 bytes each.
    def sign(input)
      der = signing_key.sign("SHA256", input)
      r_size = der.getbyte(3)
      r = der.byteslice(4, r_size)
      s = der.byteslice(6 + r_size, der.getbyte(5 + r_size))
      field(r) + field(s)
    end

    # The key pair as SEC1 DER, which OpenSSL::PKey::EC.new reads on both rubies.
    def signing_key
      der = "\x30\x77\x02\x01\x01\x04\x20".b + Codec.from_base64url(@private_key) +
            "\xa0\x0a\x06\x08\x2a\x86\x48\xce\x3d\x03\x01\x07\xa1\x44\x03\x42\x00".b + Codec.from_base64url(@public_key)
      OpenSSL::PKey::EC.new(der)
    end

    # A DER integer as 32 bytes: without its sign byte, padded on the left.
    def field(bytes)
      bytes = bytes.byteslice(1, bytes.bytesize - 1) while bytes.bytesize > 32 && bytes.getbyte(0) == 0
      ("\x00".b * (32 - bytes.bytesize)) + bytes
    end
  end
end
