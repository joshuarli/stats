##! Gateway identity validation for receiver requests.

use transport

const IDENTITY = rx"^(user:[^\s,]+|tags:tag:[a-z0-9-]+(,tag:[a-z0-9-]+)*)$"

## Authorizes a request only with the configured gateway secret and a valid identity.
export pure authorized(request: transport.Request, secret: Str) -> Bool {
  if secret == "" { return false }
  guard let supplied = request.gateway_secret else { return false }
  guard let identity = request.tailnet_identity else { return false }
  crypto.constant_time_equal(bytes.from_text(secret), bytes.from_text(supplied)) and identity.count_chars() <= 512 and IDENTITY.matches(identity)
}
