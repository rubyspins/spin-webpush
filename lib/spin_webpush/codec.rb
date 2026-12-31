# strict: true

module SpinWebPush
  # base64url and the P-256 arithmetic, spelled as CRuby and Spinel both understand it.
  module Codec
    CURVE = "prime256v1"

    def self.base64url(bytes) = [bytes].pack("m0").tr("+/", "-_").delete("=")

    # "" when text is not base64.
    def self.from_base64url(text)
      padded = text.to_s.tr("-_", "+/").delete("=")
      padded += "=" * ((4 - (padded.length % 4)) % 4)
      padded.unpack1("m0").to_s.b
    rescue ArgumentError
      "".b
    end

    # strict: allow it answers an OpenSSL type, which sig/ doesn't load
    def self.group = OpenSSL::PKey::EC::Group.new(CURVE)

    # strict: allow as group
    def self.point(bytes) = OpenSSL::PKey::EC::Point.new(group, bytes)

    def self.on_curve?(bytes)
      point(bytes)
      true
    rescue OpenSSL::PKey::EC::Point::Error, OpenSSL::PKey::PKeyError, ArgumentError
      false
    end

    # 32 big-endian bytes as an Integer. Through OpenSSL::BN, since String#to_i(16) stops at
    # 64 bits when compiled.
    def self.number(bytes) = OpenSSL::BN.new(bytes, 2).to_i

    # The uncompressed public point of a private scalar.
    def self.public_point(scalar) = group.generator.mul(number(scalar)).to_octet_string(:uncompressed)

    def self.random_scalar
      order = group.order.to_i
      loop do
        bytes = OpenSSL::Random.random_bytes(32)
        value = number(bytes)
        # strict: allow 256 bits don't fit a compiled Integer
        return bytes if value > 0 && value < order
      end
    end
  end
end
