# frozen_string_literal: true

require "json"
require "openssl"
require "socket"
require "spin_webpush"

def check(name, passed)
  puts "#{name}=#{passed ? "ok" : "FAIL"}"
end

def decode(text) = SpinWebPush::Codec.from_base64url(text)
def encode(bytes) = SpinWebPush::Codec.base64url(bytes)

# The receiving end of RFC 8291, with the RFC's browser keys.
BROWSER_PRIVATE = decode("q1dXpw3UpT5VOmu_cf_v6ih07Aems3njxI-JWgLcM94")
BROWSER_PUBLIC = "BCVxsr7N_eNgVRqvHtD0zTZsEc6-VV-JvLexhqUzORcxaOzi6-AYWXvTBHm4bjyPjs7Vd8pZGH6SRpkNtoIAiw4"
AUTH = "BTBZMqHH6r4Tts7J_aSIgg"
PLAIN = "When I grow up, I want to be a watermelon"

def subscription(endpoint)
  SpinWebPush::Subscription.new(endpoint: endpoint, p256dh: BROWSER_PUBLIC, auth: AUTH)
end

def hkdf(ikm, salt, info, length) = SpinWebPush::Encryption.hkdf(ikm, salt, info, length)

def decrypt(body)
  salt = body.byteslice(0, 16)
  server = body.byteslice(21, 65)
  sealed = body.byteslice(86, body.bytesize - 86)
  shared = SpinWebPush::Codec.point(server).mul(SpinWebPush::Codec.number(BROWSER_PRIVATE)).to_octet_string(:uncompressed).byteslice(1, 32)
  ikm = hkdf(shared, decode(AUTH), "WebPush: info\x00".b + decode(BROWSER_PUBLIC) + server, 32)
  open_record(sealed, hkdf(ikm, salt, "Content-Encoding: aes128gcm\x00".b, 16), hkdf(ikm, salt, "Content-Encoding: nonce\x00".b, 12))
end

def open_record(sealed, key, nonce)
  cipher = OpenSSL::Cipher.new("aes-128-gcm")
  cipher.decrypt
  cipher.key = key
  cipher.iv = nonce
  cipher.auth_tag = sealed.byteslice(sealed.bytesize - 16, 16)
  cipher.auth_data = ""
  plain = cipher.update(sealed.byteslice(0, sealed.bytesize - 16)) + cipher.final
  plain.byteslice(0, plain.bytesize - 1)
end

# RFC 8291, appendix A.
RFC_BODY = "DGv6ra1nlYgDCS1FRnbzlwAAEABBBP4z9KsN6nGRTbVYI_c7VJSPQTBtkgcy27mlmlMoZIIg" \
           "Dll6e3vCYLocInmYWAmS6TlzAC8wEqKK6PBru3jl7A_yl95bQpu6cVPTpK4Mqgkf1CXztLVBSt2Ks3oZwbuwXPXLWyouBWLVWGNWQexSgSxsj_Qulcy4a-fN"
rfc_body = SpinWebPush.encrypt(PLAIN, subscription("https://fcm.googleapis.com/x"),
  salt: decode("DGv6ra1nlYgDCS1FRnbzlw"), sender_key: decode("yfWPiYE-n46HLnH0KqZOF1fJJU3MYrct3AELtAQ-oRw"))
check("rfc8291", encode(rfc_body) == RFC_BODY)
check("decrypts", decrypt(rfc_body) == PLAIN)
first, second = Array.new(2) { SpinWebPush.encrypt(PLAIN, subscription("x")) }
check("random", first != second)
check("largest", SpinWebPush.encrypt("a" * 3993, subscription("x")).bytesize == 4096)
begin
  SpinWebPush.encrypt("a" * 3994, subscription("x"))
  check("too_long", false)
rescue ArgumentError => e
  puts "too_long=#{e.message}"
end

# VAPID
key = SpinWebPush::Codec.random_scalar
public_key = encode(SpinWebPush::Codec.public_point(key))
vapid = SpinWebPush::Vapid.new(public_key: public_key, private_key: encode(key))
check("vapid_keys", vapid.public_key == public_key && vapid.private_key == encode(key))

def refused?(public_key, private_key)
  SpinWebPush::Vapid.new(public_key: public_key, private_key: private_key)
  false
rescue ArgumentError
  true
end

check("vapid_mismatch", refused?(public_key, encode(SpinWebPush::Codec.random_scalar)))
check("vapid_garbage", refused?("nope", "!!"))

ENV["VAPID_PUBLIC_KEY"] = ""
ENV["VAPID_PRIVATE_KEY"] = ""
check("env_unset", SpinWebPush::Vapid.from_env.nil?)
ENV["VAPID_PUBLIC_KEY"] = "#{public_key}\n"
ENV["VAPID_PRIVATE_KEY"] = encode(key)
check("env_set", SpinWebPush::Vapid.from_env.public_key == public_key)

# A DER INTEGER, from 32 unsigned bytes.
def integer(bytes)
  bytes = bytes.byteslice(1, bytes.bytesize - 1) while bytes.bytesize > 1 && bytes.getbyte(0) == 0
  bytes = "\x00".b + bytes if bytes.getbyte(0) >= 128
  "\x02".b + bytes.bytesize.chr + bytes
end

def verified?(token, public_key, private_key)
  head, claims, signature = token.split(".")
  raw = decode(signature)
  both = integer(raw.byteslice(0, 32)) + integer(raw.byteslice(32, 32))
  der = "\x30".b + both.bytesize.chr + both
  sec1 = "\x30\x77\x02\x01\x01\x04\x20".b + private_key +
         "\xa0\x0a\x06\x08\x2a\x86\x48\xce\x3d\x03\x01\x07\xa1\x44\x03\x42\x00".b + decode(public_key)
  OpenSSL::PKey::EC.new(sec1).verify("SHA256", der, "#{head}.#{claims}")
end

def check_header(name, header, public_key, private_key, audience)
  token = header.delete_prefix("vapid t=").split(", k=")[0]
  head, claims = token.split(".")
  claims = JSON.parse(decode(claims))
  check("#{name}_shape", header.start_with?("vapid t=") && header.end_with?(", k=#{public_key}"))
  check("#{name}_head", JSON.parse(decode(head)) == {"typ" => "JWT", "alg" => "ES256"})
  check("#{name}_aud", claims["aud"] == audience)
  check("#{name}_sub", claims["sub"] == "mailto:admin@example.test")
  check("#{name}_signature", verified?(token, public_key, private_key))
  claims["exp"]
end

header = vapid.authorization("https://fcm.googleapis.com:443/fcm/send/abc", subject: "mailto:admin@example.test", now: 1000)
check("jwt_exp", check_header("jwt", header, public_key, key, "https://fcm.googleapis.com") == 1000 + 43_200)

# Validation
["https://fcm.googleapis.com/fcm/send/abc", "https://wns2-par02p.notify.windows.com/w/?token=x",
 "https://web.push.apple.com/x"].each { |url| check("permitted #{url}", SpinWebPush.permitted_endpoint?(url)) }
["http://fcm.googleapis.com/x", "https://fcm.googleapis.com:8443/x", "https://attacker.example.com/fcm.googleapis.com",
 "https://fcm.googleapis.com.attacker.example/x", "https://user@fcm.googleapis.com/x", "https://bad host/", "",
 "https://fcm.googleapis.com/#{"a" * 2000}"].each { |url| check("refused #{url[0, 60]}", !SpinWebPush.permitted_endpoint?(url)) }
check("own_hosts", SpinWebPush.permitted_endpoint?("https://push.example.test/x", hosts: ["example.test"]))

check("keys", SpinWebPush.valid_keys?(BROWSER_PUBLIC, AUTH))
check("short_point", !SpinWebPush.valid_keys?("BAAA", AUTH))
check("off_curve", !SpinWebPush.valid_keys?(encode("\x04".b + ("\x01".b * 64)), AUTH))
check("short_auth", !SpinWebPush.valid_keys?(BROWSER_PUBLIC, "short"))
check("not_base64", !SpinWebPush.valid_keys?("!!!", "!!!"))

# Delivery, to a push service on this machine that answers once.
def serve(server, status, extra)
  client = server.accept
  line = client.gets.to_s
  headers = {}
  while (header = client.gets.to_s) != "\r\n" && !header.empty?
    name, value = header.split(":", 2)
    headers[name.downcase] = value.to_s.strip
  end
  body = client.read(headers["content-length"].to_i)
  client.write("HTTP/1.1 #{status} X\r\ncontent-length: 2\r\n#{extra}connection: close\r\n\r\nno")
  client.close
  [line.strip, headers, body]
end

def exchange(vapid, status, extra)
  server = TCPServer.new("127.0.0.1", 0)
  url = "http://127.0.0.1:#{server.addr[1]}/send/abc"
  service = Thread.new { serve(server, status, extra) }
  result = SpinWebPush.deliver(subscription(url), PLAIN, vapid: vapid, subject: "mailto:admin@example.test", timeout: 5)
  received = service.value
  server.close
  [result, received, url]
end

result, received, url = exchange(vapid, 201, "")
line, headers, body = received
check("request_line", line == "POST /send/abc HTTP/1.1")
check("request_headers", headers["content-encoding"] == "aes128gcm" && headers["content-type"] == "application/octet-stream" &&
      headers["ttl"] == "2419200" && headers["urgency"] == "high")
check("request_body", decrypt(body.b) == PLAIN)
check_header("sent", headers["authorization"], public_key, key, url.delete_suffix("/send/abc"))
puts "created=#{result.status} #{result.retry_after} #{result.success?} #{result.gone?} #{result.retry?}"

answers = [[410, ""], [429, "retry-after: 30\r\n"], [503, "retry-after: 999999\r\n"],
           [400, "retry-after: Wed, 21 Oct 2026 07:28:00 GMT\r\n"]]
answers.each do |status, extra|
  result = exchange(vapid, status, extra)[0]
  puts "answer=#{result.status} #{result.retry_after} #{result.success?} #{result.gone?} #{result.retry?}"
end

silent = TCPServer.new("127.0.0.1", 0)
begin
  SpinWebPush.deliver(subscription("http://127.0.0.1:#{silent.addr[1]}/x"), PLAIN, vapid: vapid, subject: "mailto:a@example.test", timeout: 1)
  check("timeout", false)
rescue Net::ReadTimeout
  check("timeout", true)
end
silent.close
