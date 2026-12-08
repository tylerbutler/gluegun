---
title: Error Handling
description: Use the GluegunError values that public operations return.
---

Gluegun does not throw. Most operations that have an effect, such as opening a connection, sending a request, waiting for a message, or sending a WebSocket frame, return `Result(_, error.GluegunError)`. The detailed WebSocket upgrade helpers return `websocket.UpgradeError` instead, so they can retain rejected HTTP status and headers. Pure builders and accessors return plain values. Only `response.body_text` decodes the body (as UTF-8); `response.body` always returns the raw bytes.

To handle a failure, pattern match on the variants that are important to your application, and keep a fallback for unexpected Erlang or decode errors:

```gleam
import gleam/io
import gleam/result
import gluegun/client
import gluegun/connection
import gluegun/error

fn safe_get(conn) {
  use timeout <- result.try(connection.milliseconds(5000))

  case client.get(conn, "/", [], timeout) {
    Ok(response) -> Ok(response)
    Error(error.Timeout) -> {
      io.println("request timed out")
      Error(error.Timeout)
    }
    Error(error.ConnectionDown(reason)) -> {
      io.println("connection down: " <> reason)
      Error(error.ConnectionDown(reason))
    }
    Error(other) -> {
      io.println("request failed")
      Error(other)
    }
  }
}
```

The fallback is safe because each error has a Gleam type. Gluegun normalizes FFI errors at the API boundary, so Erlang failures become `GluegunError` values and raw Erlang terms do not leak.

Match the variant, not the reason string. Maintainers keep variants and
payload types stable; diagnostic text can change. Incoming data that cannot
form valid Gleam values returns `DecodeError`. Invalid outgoing frames or a
message sequence that does not match the operation returns `InvalidMessage`.
Unexpected runtime failures remain `ErlangError`.

`request.request` and `request.start_stream` can return `InvalidOptions` or
`ErlangError` at dispatch. Connection and stream failures arrive asynchronously
and surface when receiving with `message.await` or collecting with `client`.
Malformed incoming messages return `DecodeError` from `message.await`.

Errors can also come before any network activity. Finite timeouts accept 0 through 4_294_967_295 milliseconds, inclusive, as
supported by OTP 27. Use `connection.infinity()` for no limit. Retry counts
must be non-negative. Flow credit must be positive; TLS depth accepts 0 through
255 and destination ports accept 1 through 65535. Numeric builders return
`InvalidOptions` instead of clamping. This includes literal timeout
construction, so configuration and literal values follow one rule.

## HTTP collection cleanup

A returned error does not always mean that Gun is finished. Once a high-level `client` helper gets a stream, it owns failure cleanup. On a collection error, it attempts to cancel the stream and drains queued messages for that stream, even if cancellation fails. It returns the original collection error. Cleanup failures produce a warning instead of replacing that error.

Valid HTTP/2 pushes do not fail the parent request. The helper cancels and drains
each promised stream, then continues collection under the original deadline.
It also cancels promises queued at successful completion, without cancelling
the successful parent. Cleanup does the same for pushes queued for a failed
stream. Cleanup failures only produce warnings; they do not replace the parent
response or the original collection error. Malformed pushes still return
`DecodeError`; upgrades and WebSocket messages still return `InvalidMessage`.

Cleanup preserves concurrent streams, connection-level messages, and application
mail. It does not close the shared connection or flush all of its messages.
Gun processes cancellation asynchronously; messages or promises in transit can
arrive after the immediate drain. The drain does not clean future mail.
The high-level helper does not return the failed stream handle. For strict
mailbox isolation, use low-level stream ownership in a separate receiving process.

For WebSocket upgrade rejection, the detailed helpers distinguish a cleaned
`Rejected` response from `RejectionCleanupFailed`. Both retain the status and
headers. Cleanup can time out when finite flow stalls the response; the
low-level caller remains responsible for the connection and any later stream
messages. See [Rejected upgrades](/guides/websockets/#rejected-upgrades).

## Error variants

| Variant | Meaning | Common cause |
| --- | --- | --- |
| `Timeout` | An operation timed out. | The server was slow or not reachable, or the timeout was too short. |
| `ConnectionDown(String)` | The Gun connection went down or its process exited. | The remote closed the connection, the network failed, or the process stopped. |
| `ConnectionError(String)` | Connection setup or use failed. | Incorrect host, port, transport, TLS, or Gun connection state. |
| `StreamError(String)` | A stream failure occurred. | A stream was canceled, reset, or rejected. |
| `InvalidOptions(String)` | Gluegun or Gun rejected the options. | A flow-control increment that is not positive, or an unsupported option shape. |
| `InvalidMessage(String)` | A protocol message did not agree with the API in use. | High-level client functions got an upgrade or WebSocket message. Or the code received WebSocket frames before the upgrade was complete. |
| `UnsupportedFeature(String)` | The feature is not supported. | A WebSocket upgrade on an HTTP/2 connection (Gun does not support RFC 8441). Select `Http1`. |
| `ErlangError(String)` | An Erlang or FFI failure occurred that has no category. | An unexpected Gun or BEAM error crossed the FFI boundary. |
| `DecodeError(String)` | Decode failed. | An invalid FFI message shape, or a response body that is not UTF-8 given to `response.body_text`. |

See the [error reference](/reference/gluegun-error/) for the current error type definition.
