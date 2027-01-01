##! Evaluate a bounded captured content response, without making requests.
use targets

## A response ended normally, was aborted, or emitted an error after headers.
export enum Completion { End, Aborted, Failed }
## The collector must stop at 16 MiB and 65536 chunks; do not omit bytes.
## content_length is the parsed HTTP decimal length, or null when absent.
## etag is the normalized Node-compatible header value, not raw header text.
## For Failed, error is the Node-style error code/name; for other events it is null.
export type Response = {status: Int, chunks: List[Bytes], content_length: Int?, response_complete: Bool, completion: Completion, error: Str?, etag: Str?}
## Null fields indicate fields absent from Node's result for that completion.
## Timing is intentionally supplied by the caller, not evaluated here.
export type ContentResult = {ok: Bool, status: Int, bytes: Int, sha256: Str?, complete: Bool?, digestOk: Bool?, etag: Str?, error: Str?}
## Invalid, inconsistent or over-limit captured response.
export error ContentError = InvalidCapture

## Interpret only captured response events. A failed or over-limit capture is
## an error, not a successful prefix. The target comes from targets.parse_content.
export pure interpret(target: targets.ContentTarget, response: Response) -> Result[ContentResult, Error] {
  guard response.status >= 200 and response.status <= 999 else { return Err(ContentError.InvalidCapture("invalid response status")) }
  guard response.chunks.len() <= 65536 else { return Err(ContentError.InvalidCapture("too many chunks")) }
  if let etag = response.etag {
    guard etag.byte_len() <= 16384 and rx"\A[\x09\x20-\x7e\x{80}-\x{ff}]*\z".matches(etag) else { return Err(ContentError.InvalidCapture("invalid ETag")) }
  }
  if let length = response.content_length {
    guard length >= 0 and length <= 9007199254740991 else { return Err(ContentError.InvalidCapture("invalid content length")) }
  }
  if let expected = target.sha256 {
    guard rx"\A[0-9a-f]{64}\z".matches(expected) else { return Err(ContentError.InvalidCapture("invalid target digest")) }
  }
  var count = 0
  for chunk in response.chunks {
    guard chunk.len() <= 16777216 - count else { return Err(ContentError.InvalidCapture("body too large")) }
    count += chunk.len()
  }
  match response.completion {
    End => {
      guard response.error == null else { return Err(ContentError.InvalidCapture("unexpected error")) }
      let digest = hash.sha256(bytes.concat(response.chunks)).hex()
      let complete = response.response_complete and (response.content_length == null or response.content_length == count)
      let digest_ok = target.sha256 == null or target.sha256 == digest
      Ok(ContentResult(ok: response.status == 200 and complete and digest_ok, status: response.status, bytes: count, sha256: digest, complete:, digestOk: digest_ok, etag: response.etag, error: null))
    },
    Aborted => {
      guard response.error == null and !response.response_complete else { return Err(ContentError.InvalidCapture("invalid aborted response")) }
      Ok(ContentResult(ok: false, status: response.status, bytes: count, sha256: null, complete: null, digestOk: null, etag: null, error: "aborted"))
    },
    Failed => {
      guard let code = response.error else { return Err(ContentError.InvalidCapture("missing response error")) }
      guard code != "" and !response.response_complete else { return Err(ContentError.InvalidCapture("invalid response error")) }
      Ok(ContentResult(ok: false, status: response.status, bytes: count, sha256: null, complete: null, digestOk: null, etag: null, error: code))
    },
  }
}
