# frozen_string_literal: true

module SpinWebPush
  RECORD_SIZE = "\x00\x00\x10\x00".b # 4096: one record holds any message
  MAX_MESSAGE = 3993 # 4096 less the header, the padding byte and the tag

  # RFC 8291: the aes128gcm request body of message for subscription. salt (16 bytes) and
  # sender_key (a 32-byte P-256 scalar) are random; pass them only to reproduce a body.
  def self.encrypt(message, subscription, salt: OpenSSL::Random.random_bytes(16), sender_key: Codec.random_scalar)
    raise ArgumentError, "message is over #{MAX_MESSAGE} bytes" if message.bytesize > MAX_MESSAGE

    server = Codec.public_point(sender_key)
    ikm = Encryption.input_key(subscription, server, sender_key)
    key = Encryption.hkdf(ikm, salt, "Content-Encoding: aes128gcm\x00".b, 16)
    nonce = Encryption.hkdf(ikm, salt, "Content-Encoding: nonce\x00".b, 12)
    salt + RECORD_SIZE + "\x41".b + server + Encryption.seal(message, key, nonce)
  end

  module Encryption
    # The keying material both sides derive from their shared point and the auth secret.
    def self.input_key(subscription, server, sender_key)
      client = Codec.from_base64url(subscription.p256dh)
      shared = Codec.point(client).mul(Codec.number(sender_key)).to_octet_string(:uncompressed).byteslice(1, 32)
      hkdf(shared, Codec.from_base64url(subscription.auth), "WebPush: info\x00".b + client + server, 32)
    end

    def self.hkdf(ikm, salt, info, length)
      OpenSSL::KDF.hkdf(ikm, salt: salt, info: info, length: length, hash: "SHA256")
    end

    # One padded record, then its tag.
    def self.seal(message, key, nonce)
      cipher = OpenSSL::Cipher.new("aes-128-gcm")
      cipher.encrypt
      cipher.key = key
      cipher.iv = nonce
      cipher.auth_data = ""
      sealed = cipher.update(message.b + "\x02".b) + cipher.final
      sealed + cipher.auth_tag
    end
  end
end
