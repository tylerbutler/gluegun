---
title: gluegun/websocket
description: WebSocket helpers for Gun connections.
---

WebSocket helpers for Gun connections.

 ## Protocol limitations

 Gun supports WebSocket over HTTP/1.1 only. WebSocket over HTTP/2 (RFC 8441)
 is **not** supported by Gun. Call `upgrade` with the protocol
 returned by `connection.await_up` to reject HTTP/2 before calling Gun.

 Once an HTTP/1.1 connection is upgraded to WebSocket the underlying TCP
 connection is exclusively used for WebSocket frames. You cannot send
 concurrent HTTP requests on that same connection after upgrading.

 ## Typical usage

 ```gleam
 import gleam/result
 import gluegun/connection
 import gluegun/error
 import gluegun/message
 import gluegun/websocket

 websocket.with_socket(
   host: "echo.example.com",
   port: 80,
   path: "/ws",
   options: websocket.options(),
   callback: fn(socket) {
     use _ <- result.try(websocket.send_frame(socket, message.Text("hello")))
     case websocket.receive_app_frame(socket) {
       Ok(message.Text(reply)) -> Ok(reply)
       Ok(message.Binary(_))
       | Ok(message.Ping(_))
       | Ok(message.Pong(_))
       | Ok(message.Close)
       | Ok(message.CloseWithReason(_, _)) ->
         Error(error.InvalidMessage("expected a text frame"))
       Error(error) -> Error(error)
     }
   },
 )
 ```

## Types

### `Handshake`

Completed HTTP/1.1 WebSocket handshake, including the response headers and
 the server's selected subprotocol (if any).

```gleam
pub type Handshake
```

### `Options`

High-level options for opening and upgrading a WebSocket connection.

 Build with `options()` then chain `with_headers`, `with_connect_options`,
 `with_upgrade_options`, and `with_timeout`. Defaults to HTTP/1.1; Gun's
 HTTP/2 protocol is rejected before upgrade.

```gleam
pub type Options
```

### `Socket`

A reusable WebSocket handle.

 Wraps the upgraded Gun connection, WebSocket stream, and receive timeout so
 higher-level helpers can send and receive frames without repeating them.

```gleam
pub type Socket
```

### `UpgradeError`

An error from a detailed WebSocket connection or upgrade operation.

```gleam
pub type UpgradeError {
  Rejected(
    status: Int,
    headers: List(#(String, String))
  )
  RejectionCleanupFailed(
    status: Int,
    headers: List(#(String, String)),
    reason: error.GluegunError
  )
  UpgradeFailure(error.GluegunError)
}
```

#### Constructors

##### `Rejected(status: Int, headers: List(#(String, String)))`

Gun rejected the upgrade with this HTTP status and normalized headers.

##### `RejectionCleanupFailed(status: Int, headers: List(#(String, String)), reason: error.GluegunError)`

Gun rejected the upgrade, but the response could not be cleaned.

##### `UpgradeFailure(error.GluegunError)`

A failure other than an HTTP rejection.

### `UpgradeOptions`

Typed options for Gun WebSocket upgrades.

 Build with `upgrade_options()` then chain `with_closing_timeout`,
 `with_compress`, `with_flow`, `with_keepalive`, `with_subprotocols`, and
 `with_silence_pings`. The fallible `with_flow` builder rejects nonpositive
 credit. `with_keepalive` is supported only through high-level `connect`
 and `with_socket`; low-level upgrades require open-time configuration.

```gleam
pub type UpgradeOptions
```

## Functions

### `await_upgrade`

Wait for the WebSocket upgrade confirmation (`101 Switching Protocols`).

 Call this after `upgrade`. Informational responses are skipped under one
 absolute deadline. A zero timeout polls one queued message; if it is
 informational, this returns `Timeout` without receiving another message.
 Successful handshakes retain the response headers and selected subprotocol.
 A rejected HTTP response returns the existing `InvalidMessage`, even when
 cleanup fails. Cleanup can add one second and may leave later messages;
 use `await_upgrade_detailed` to distinguish that failure.

```gleam
pub fn await_upgrade(
  connection: connection.Connection,
  stream: request.Stream,
  timeout: connection.Timeout
) -> Result(Handshake, error.GluegunError)
```

### `await_upgrade_detailed`

Wait for an upgrade, preserving the status and headers of HTTP rejections.

 After rejection, cleanup has a separate one-second allowance, even when
 the upgrade timeout is infinite. It consumes only this stream through its
 terminal response, then synchronizes with Gun and drains the stream.
 Call from the stream's `reply_to` receiver. A successful cleanup leaves
 connection lifecycle messages and other streams in the mailbox.
 Do not issue other commands for the upgrade stream after starting it.
 `RejectionCleanupFailed` retains the response but may leave queued or
 later messages in the receiver's mailbox. The caller owns the connection
 and must decide how to handle it; this function never closes a shared connection. A
 connection-level event remains in the mailbox and may result in a cleanup
 timeout if the connection stays alive for retries.
 Finite upgrade flow can stall a rejection body in Gun 2.8, and adding flow
 does not reliably resume it. See issue #78 for HTTP/1 cancellation limits.

```gleam
pub fn await_upgrade_detailed(
  connection: connection.Connection,
  stream: request.Stream,
  timeout: connection.Timeout
) -> Result(Handshake, UpgradeError)
```

### `close`

Send a close frame, await the peer, then release the Gun process.

 The handshake uses one deadline: the socket's finite timeout, or five
 seconds for `Infinity`. Other frames do not extend it. A missing peer close
 returns `Timeout`; connection and stream failures return their typed errors.
 Teardown still terminates the process and flushes its queued Gun messages
 from this caller after a handshake error. The handshake error takes
 precedence over a termination error.

 Process teardown tries supervisor shutdown for up to 100 milliseconds,
 then kills on failure or expiry. This allowance is separate from the
 handshake deadline; waiting for exit and mailbox cleanup can add time.

 An already-exited connection returns `Ok(Nil)`. Repeated close is safe.
 Call from the socket's receiver; other receivers and external forwarders
 need separate mailbox cleanup. Do not reuse the socket after this call.

 Gun sends `gun_down` only to the process that opened the connection,
 even when `with_reply_to` redirects frames. A non-owner receiver can
 complete the peer close handshake but still return `Timeout` or
 `ConnectionDown`, because it cannot receive the normal `gun_down`
 confirmation. Prefer opening and receiving in the same process.

 Teardown calls `connection.terminate`, whose flush also removes queued
 Erlang `DOWN` notifications for all this caller's monitors of the connection.

```gleam
pub fn close(socket: Socket) -> Result(Nil, error.GluegunError)
```

### `connect`

Open a Gun connection, perform a WebSocket upgrade, and return a reusable
 socket.

 The connection is opened with the configured connect options, awaited up
 to readiness, then upgraded. If any step fails the underlying Gun
 connection is closed automatically. On success the caller owns the
 returned `Socket` and must eventually call `close`
 (or use `with_socket` for scoped cleanup).

 One monotonic setup budget starts just before opening the connection and
 covers readiness and upgrade. `Infinity` permits an unlimited wait.
 Local preparation, mailbox scans, scheduling, and cleanup can add elapsed
 time. Failed setup retains its original error while termination uses a
 separate supervisor-stop allowance.

 Defaults to HTTP/1.1; HTTP/2 is rejected with `UnsupportedFeature`
 because Gun does not support WebSocket over HTTP/2.
 An explicit upgrade `with_keepalive` setting takes precedence over
 `connection.with_websocket_keepalive` and is applied when opening.
 If absent, the connection setting or Gun's default (no pings) is preserved.

 The caller must receive the handshake. A `reply_to` PID other than the
 caller returns `InvalidOptions` before opening a connection, even with
 `Infinity`. For another receiver, use `upgrade`, then `await_upgrade` and
 `from_upgrade` in that receiver.

```gleam
pub fn connect(
  host: String,
  port: Int,
  path: String,
  options: Options
) -> Result(Socket, error.GluegunError)
```

### `connect_detailed`

Open a WebSocket and retain the HTTP status and headers if it is rejected.

 The connection is terminated on every failure, as with `connect`.
 Rejection cleanup uses the separate finite allowance of `await_upgrade_detailed`.

```gleam
pub fn connect_detailed(
  host: String,
  port: Int,
  path: String,
  options: Options
) -> Result(Socket, UpgradeError)
```

### `from_upgrade`

Adopt a completed upgrade. Call immediately after `await_upgrade`, in the
 process receiving this stream's Gun messages. This process owns receives
 and close. Use socket receive helpers, or pass each actor-delivered envelope
 to `record_frame`, since close tracks delivered frames to restore finite
 flow credit during teardown.

 Adopting a stream does not transfer the Gun connection's ownership.
 If this receiver did not open the connection, see `close` for the
 owner-only `gun_down` limitation.

```gleam
pub fn from_upgrade(
  connection: connection.Connection,
  stream: request.Stream,
  handshake: Handshake,
  timeout: connection.Timeout
) -> Socket
```

### `handshake`

Inspect the completed handshake retained by a socket.

```gleam
pub fn handshake(Socket) -> Handshake
```

### `handshake_headers`

Inspect the upgrade response headers, with normalized header names.

```gleam
pub fn handshake_headers(Handshake) -> List(#(String, String))
```

### `handshake_subprotocol`

Inspect the selected subprotocol in a completed handshake.

```gleam
pub fn handshake_subprotocol(Handshake) -> option.Option(String)
```

### `options`

Construct default high-level WebSocket connection options.

```gleam
pub fn options() -> Options
```

### `ping`

Send a ping WebSocket frame using a reusable socket.

```gleam
pub fn ping(
  socket: Socket,
  data: BitArray
) -> Result(Nil, error.GluegunError)
```

### `pong`

Send a pong WebSocket frame using a reusable socket.

```gleam
pub fn pong(
  socket: Socket,
  data: BitArray
) -> Result(Nil, error.GluegunError)
```

### `receive_app_frame`

Receive the next application frame, handling ping/pong control frames.

 Gun automatically answers incoming pings with a matching pong. This helper
 skips visible ping and pong frames, including empty payloads, without sending
 another reply. Text, binary, close, and close-with-reason frames are returned
 to the caller. Use `pong` to send an explicit pong.

 Each call uses one total deadline from the socket's timeout. Skipped
 control frames do not restart it. `Infinity` permits an unlimited wait;
 a zero timeout polls one queued frame. A skipped control frame ends the
 call with `Timeout` without receiving another frame.
 A receive `Timeout` does not close the socket.

```gleam
pub fn receive_app_frame(socket: Socket) -> Result(message.Frame, error.GluegunError)
```

### `receive_app_frame_within`

Receive the next application frame with a timeout for this call only.

 Uses one total deadline while skipping visible ping and pong frames.
 A zero timeout polls one queued frame; a skipped control frame returns
 `Timeout` without receiving another frame.
 `Infinity` permits an unlimited wait. A receive `Timeout` does not close
 the socket. This call does not change the socket's default receive timeout
 or its setup and close limits.

```gleam
pub fn receive_app_frame_within(
  socket: Socket,
  timeout: connection.Timeout
) -> Result(message.Frame, error.GluegunError)
```

### `receive_frame`

Receive the next WebSocket frame using a reusable socket.

 Returns `Ok(frame)` when a WebSocket frame arrives.
 Returns `Error(InvalidMessage(...))` if a non-WebSocket message arrives
 (e.g. an HTTP response or upgrade acknowledgement that arrived out of order).
 Returns `DecodeError` for malformed incoming values, `Timeout` when no
 frame arrives, and `ConnectionDown` on disconnect (even with Gun retries).
 Only this socket's stream and connection messages are consumed.
 A receive `Timeout` does not close the socket.

```gleam
pub fn receive_frame(socket: Socket) -> Result(message.Frame, error.GluegunError)
```

### `receive_frame_within`

Receive the next WebSocket frame with a timeout for this call only.

 Uses the same message handling as `receive_frame`. A zero timeout polls
 queued frames; `Infinity` permits an unlimited wait. A receive `Timeout`
 does not close the socket. This call does not change the socket's default
 receive timeout or its setup and close limits.

```gleam
pub fn receive_frame_within(
  socket: Socket,
  timeout: connection.Timeout
) -> Result(message.Frame, error.GluegunError)
```

### `record_frame`

Record a WebSocket envelope received through `message.select`.

 Checks the socket's connection and stream before recording peer-close and
 delivered flow credit, then returns the frame. A different source or a
 non-WebSocket envelope returns `InvalidMessage` without changing state.
 Call exactly once per delivered envelope in the socket's receiver, before
 handling the frame or closing. Do not also receive it through a socket helper.

```gleam
pub fn record_frame(
  socket: Socket,
  envelope: message.Envelope
) -> Result(message.Frame, error.GluegunError)
```

### `selected_subprotocol`

Inspect the server-selected subprotocol.

```gleam
pub fn selected_subprotocol(Socket) -> option.Option(String)
```

### `send_binary`

Send a binary WebSocket frame using a reusable socket.

```gleam
pub fn send_binary(
  socket: Socket,
  data: BitArray
) -> Result(Nil, error.GluegunError)
```

### `send_close_frame`

Send a close WebSocket frame using a reusable socket.

 This only sends the close frame; it does not close the underlying Gun
 connection. Follow with `close(socket)` or use
 `with_socket` for automatic teardown.

```gleam
pub fn send_close_frame(socket: Socket) -> Result(Nil, error.GluegunError)
```

### `send_frame`

Send a single WebSocket frame using a reusable socket.

 Supported frame types: `Text`, `Binary`, `Ping`, `Pong`, `Close`,
 `CloseWithReason`. Invalid control frames return `InvalidMessage` before
 calling Gun. Ping and Pong payloads can contain at most 125 bytes. Close
 reasons must be valid UTF-8 and contain at most 123 bytes.
 Accepted close codes: 1000-1003, 1007-1014, and 3000-4999.

```gleam
pub fn send_frame(
  socket: Socket,
  frame: message.Frame
) -> Result(Nil, error.GluegunError)
```

### `send_many`

Send one or more WebSocket frames on the stream.

 Validates the complete list before sending. If a frame is invalid, returns
 `InvalidMessage` without sending any frame.
 `Close` or `CloseWithReason` must be the last frame in the list. A frame
 after either close variant returns `InvalidMessage` without sending any frame.

 Binary, ping, pong, and close-reason payloads must contain whole bytes.
 Empty payloads are valid. A non-byte-aligned `BitArray` returns
 `InvalidMessage` before Gun receives any frame in the list. Payloads are
 never padded or truncated, and the connection remains usable.

```gleam
pub fn send_many(
  socket: Socket,
  frames: List(message.Frame)
) -> Result(Nil, error.GluegunError)
```

### `send_text`

Send a text WebSocket frame using a reusable socket.

```gleam
pub fn send_text(
  socket: Socket,
  text: String
) -> Result(Nil, error.GluegunError)
```

### `update_flow`

Add a positive increment to the socket's WebSocket flow-control allowance.

 With Gun's default handler, each delivered frame consumes one credit,
 including visible ping and pong frames skipped by `receive_app_frame`.
 Finite credit pauses socket reads; it does not limit frame bytes or frames
 already buffered. Zero or negative increments return `InvalidOptions`
 without calling Gun. Success confirms dispatch, not receipt by the peer.
 This does not change the socket's receive or close bookkeeping.

```gleam
pub fn update_flow(
  socket: Socket,
  increment: Int
) -> Result(Nil, error.GluegunError)
```

### `upgrade`

Initiate a WebSocket upgrade with options when the negotiated protocol is known.

 Returns `UnsupportedFeature` for HTTP/2 because Gun does not support
 WebSocket over HTTP/2. Path, headers, subprotocol tokens, and subprotocol
 name uniqueness are validated before calling Gun; invalid input returns
 `InvalidOptions`. Subprotocol names are case-sensitive.
 Upgrades have no request body, so a positive `Content-Length` also returns
 `InvalidOptions`. An absent or zero `Content-Length` is accepted.
 Gun-owned handshake headers are rejected. Use `with_subprotocols` and
 `with_compress` instead of setting protocol or extension headers.
 `with_keepalive` also returns `InvalidOptions` before sending an upgrade:
 use `connection.with_websocket_keepalive` before `connection.open`.

```gleam
pub fn upgrade(
  connection: connection.Connection,
  protocol: connection.Protocol,
  path: String,
  headers: List(#(String, String)),
  options: UpgradeOptions
) -> Result(request.Stream, error.GluegunError)
```

### `upgrade_options`

Construct default WebSocket upgrade options.

```gleam
pub fn upgrade_options() -> UpgradeOptions
```

### `with_closing_timeout`

Set Gun's WebSocket closing timeout.

```gleam
pub fn with_closing_timeout(
  UpgradeOptions,
  timeout: connection.Timeout
) -> UpgradeOptions
```

### `with_compress`

Enable or disable WebSocket compression.

```gleam
pub fn with_compress(
  UpgradeOptions,
  enabled: Bool
) -> UpgradeOptions
```

### `with_connect_options`

Set Gun connection options used when opening the connection.

```gleam
pub fn with_connect_options(
  Options,
  connect_options: connection.ConnectOptions
) -> Options
```

### `with_flow`

Set a positive initial WebSocket flow-control allowance.

 Use `update_flow(socket, increment)` to add credit after receiving frames.
 With Gun's default handler, each delivered frame consumes one credit,
 including visible ping and pong frames. Credit does not limit frame bytes
 or frames already buffered.

```gleam
pub fn with_flow(
  UpgradeOptions,
  initial_flow: Int
) -> Result(UpgradeOptions, error.GluegunError)
```

### `with_headers`

Set headers sent with the WebSocket upgrade request.

 Upgrades have no request body. A positive `Content-Length` returns
 `InvalidOptions` before calling Gun; omit it or use zero.
 Gun owns `connection`, `upgrade`, `sec-websocket-key`,
 `sec-websocket-version`, `sec-websocket-protocol`, and
 `sec-websocket-extensions`. Supplying these headers returns `InvalidOptions`
 during upgrade. Use `with_subprotocols` and `with_compress` instead.

```gleam
pub fn with_headers(
  Options,
  headers: List(#(String, String))
) -> Options
```

### `with_keepalive`

Set the interval between automatic pings for `connect` and `with_socket`.

 High-level helpers apply this value at connection open, overriding any
 `connection.with_websocket_keepalive` setting. Without it, they preserve
 the connection setting or Gun's default `infinity()` (no pings).
 This does not change the caller's receive timeout.

 Low-level `upgrade` rejects this option with `InvalidOptions`, even for
 `infinity()`: configure `connection.with_websocket_keepalive` before
 opening the connection instead.

```gleam
pub fn with_keepalive(
  UpgradeOptions,
  timeout: connection.Timeout
) -> UpgradeOptions
```

### `with_reply_to`

Deliver upgrade and frame messages to this process. That receiver must
 await the upgrade, adopt it, receive frames, and close its socket.

 This does not transfer connection ownership or redirect `gun_up` and
 `gun_down`; those still go only to the process that opened the connection.
 A non-owner receiver can get a close error after a successful handshake;
 see `close`. Keep the connection owner alive for the socket's lifetime.

 `connect` and `with_socket` accept only the caller's PID. To delegate
 reception, use `upgrade`, then `await_upgrade` and `from_upgrade` in the
 receiver.

```gleam
pub fn with_reply_to(
  UpgradeOptions,
  receiver: process.Pid
) -> UpgradeOptions
```

### `with_silence_pings`

Enable or disable silencing automatic ping frames.

```gleam
pub fn with_silence_pings(
  UpgradeOptions,
  enabled: Bool
) -> UpgradeOptions
```

### `with_socket`

Open a WebSocket, run a callback, then send the close frame and close
 the underlying connection.

 Scoped lifecycle helper. Use this when the WebSocket session is
 self-contained. The callback receives a reusable `Socket`. Errors from
 the callback take precedence over cleanup errors; cleanup is attempted
 even when the callback fails. If the callback panics, fails an assertion,
 or raises an Erlang exception, teardown uses a finite close deadline before
 re-raising the original exception class, reason, and stack. Cleanup cannot
 replace it.

 Like `connect`, rejects a different `reply_to` PID with `InvalidOptions`
 before opening a connection or calling the callback.

```gleam
pub fn with_socket(
  host: String,
  port: Int,
  path: String,
  options: Options,
  callback: fn(Socket) -> Result(a, error.GluegunError)
) -> Result(a, error.GluegunError)
```

### `with_socket_detailed`

Like `with_socket`, but retain rejected HTTP status and headers.

 Callback errors take precedence over close errors. Both are returned as
 `UpgradeFailure`; rejection cleanup failures retain the response details.

```gleam
pub fn with_socket_detailed(
  host: String,
  port: Int,
  path: String,
  options: Options,
  callback: fn(Socket) -> Result(a, error.GluegunError)
) -> Result(a, UpgradeError)
```

### `with_subprotocols`

Offer subprotocols using Gun's standard WebSocket handler. Invalid tokens
 and exact duplicate names return `InvalidOptions` before sending.
 Order and case are preserved; `"chat"` and `"Chat"` are distinct names.

```gleam
pub fn with_subprotocols(
  UpgradeOptions,
  protocols: List(String)
) -> UpgradeOptions
```

### `with_timeout`

Set one setup timeout for connection readiness and upgrade.

 Default receives and close each use the configured timeout separately.

 Use `receive_frame_within` or `receive_app_frame_within` to override one
 receive without changing the setup or close timeout.

```gleam
pub fn with_timeout(
  Options,
  timeout: connection.Timeout
) -> Options
```

### `with_upgrade_options`

Set Gun WebSocket upgrade options used for the upgrade request.

```gleam
pub fn with_upgrade_options(
  Options,
  upgrade_options: UpgradeOptions
) -> Options
```
