# SpinWebPush

Web Push for CRuby and for native binaries compiled with
[Spinel](https://github.com/matz/spinel): message encryption (RFC 8291), VAPID (RFC 8292)
and delivery over `Net::HTTP`. No dependencies.

```ruby
# Gemfile: gem "spin-webpush"
require "spin_webpush"

vapid = SpinWebPush::Vapid.from_env # VAPID_PUBLIC_KEY, VAPID_PRIVATE_KEY; nil when unset
# or SpinWebPush::Vapid.new(public_key: "...", private_key: "...")

subscription = SpinWebPush::Subscription.new(endpoint: endpoint, p256dh: p256dh, auth: auth)
result = SpinWebPush.deliver(subscription, json, vapid: vapid, subject: "mailto:admin@example.com")

if result.gone?      then forget(subscription) # 404, 410
elsif result.retry?  then retry_in(result.retry_after) # 429, 5xx
end
```

Keys are base64url, as browsers and the `web-push` gem write them. `Vapid` raises
`ArgumentError` when the two are not a P-256 key pair.

## Delivery

`deliver` returns `Result(status, retry_after)`; `retry_after` is in seconds, at most
3600, and 0 when the service names none or names a date. Network errors and timeouts
raise. Options: `ttl:` (default four weeks), `urgency:` (`"high"`), `timeout:` (7
seconds). A payload is at most 3993 bytes.

## Check what browsers send

`deliver` posts to whatever endpoint it is given. Check a subscription before storing it,
so a client cannot make your server call an address of its choosing:

```ruby
SpinWebPush.permitted_endpoint?(endpoint) && SpinWebPush.valid_keys?(p256dh, auth)
```

`permitted_endpoint?` wants https on port 443 and a host in `SpinWebPush::HOSTS`, the
push services browsers use. Pass `hosts:` for your own list.

## Lower level

- `SpinWebPush.encrypt(message, subscription)` is the `aes128gcm` request body.
- `vapid.authorization(endpoint, subject:)` is the `Authorization` header.

## Development

`bin/verify` (CRuby and Spinel), `bin/lint` and `bin/strict`.
