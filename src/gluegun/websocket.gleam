//// WebSocket helpers for Gun connections.
////
//// ## Protocol limitations
////
//// Gun supports WebSocket over HTTP/1.1 only. WebSocket over HTTP/2 (RFC 8441)
//// is **not** supported by Gun. Call `upgrade` with the protocol
//// returned by `connection.await_up` to reject HTTP/2 before calling Gun.
////
//// Once an HTTP/1.1 connection is upgraded to WebSocket the underlying TCP
//// connection is exclusively used for WebSocket frames. You cannot send
//// concurrent HTTP requests on that same connection after upgrading.
////
//// ## Typical usage
////
//// ```gleam
//// import gleam/result
//// import gluegun/connection
//// import gluegun/error
//// import gluegun/message
//// import gluegun/websocket
////
//// websocket.with_socket(
////   host: "echo.example.com",
////   port: 80,
////   path: "/ws",
////   options: websocket.options(),
////   callback: fn(socket) {
////     use _ <- result.try(websocket.send_frame(socket, message.Text("hello")))
////     case websocket.receive_app_frame(socket) {
////       Ok(message.Text(reply)) -> Ok(reply)
////       Ok(message.Binary(_))
////       | Ok(message.Ping(_))
////       | Ok(message.Pong(_))
////       | Ok(message.Close)
////       | Ok(message.CloseWithReason(_, _)) ->
////         Error(error.InvalidMessage("expected a text frame"))
////       Error(error) -> Error(error)
////     }
////   },
//// )
//// ```

import gleam/erlang/process.{type Pid}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gluegun/connection.{type Connection, type Protocol, type Timeout}
import gluegun/error
import gluegun/fin
import gluegun/message.{type Frame}
import gluegun/request.{type Header, type Stream}

/// A reusable WebSocket handle.
///
/// Wraps the upgraded Gun connection, WebSocket stream, and receive timeout so
/// higher-level helpers can send and receive frames without repeating them.
pub opaque type Socket {
  Socket(
    connection: Connection,
    stream: Stream,
    timeout: Timeout,
    peer_close: PeerClose,
    handshake: Handshake,
  )
}

/// Completed HTTP/1.1 WebSocket handshake, including the response headers and
/// the server's selected subprotocol (if any).
pub opaque type Handshake {
  Handshake(headers: List(Header), selected_subprotocol: Option(String))
}

/// An error from a detailed WebSocket connection or upgrade operation.
pub type UpgradeError {
  /// Gun rejected the upgrade with this HTTP status and normalized headers.
  Rejected(status: Int, headers: List(Header))
  /// Gun rejected the upgrade, but the response could not be cleaned.
  RejectionCleanupFailed(
    status: Int,
    headers: List(Header),
    reason: error.GluegunError,
  )
  /// A failure other than an HTTP rejection.
  UpgradeFailure(error.GluegunError)
}

/// Inspect the completed handshake retained by a socket.
pub fn handshake(socket: Socket) -> Handshake {
  socket.handshake
}

/// Inspect the server-selected subprotocol.
pub fn selected_subprotocol(socket: Socket) -> Option(String) {
  socket.handshake.selected_subprotocol
}

/// Inspect the upgrade response headers, with normalized header names.
pub fn handshake_headers(handshake: Handshake) -> List(Header) {
  handshake.headers
}

/// Inspect the selected subprotocol in a completed handshake.
pub fn handshake_subprotocol(handshake: Handshake) -> Option(String) {
  handshake.selected_subprotocol
}

/// Internal record of a peer close frame received through this socket.
@internal
pub type PeerClose

/// High-level options for opening and upgrading a WebSocket connection.
///
/// Build with `options()` then chain `with_headers`, `with_connect_options`,
/// `with_upgrade_options`, and `with_timeout`. Defaults to HTTP/1.1; Gun's
/// HTTP/2 protocol is rejected before upgrade.
pub opaque type Options {
  Options(
    connect_options: connection.ConnectOptions,
    headers: List(Header),
    upgrade_options: UpgradeOptions,
    timeout: Timeout,
  )
}

/// Typed options for Gun WebSocket upgrades.
///
/// Build with `upgrade_options()` then chain `with_closing_timeout`,
/// `with_compress`, `with_flow`, `with_keepalive`, `with_subprotocols`, and
/// `with_silence_pings`. The fallible `with_flow` builder rejects nonpositive
/// credit. `with_keepalive` is supported only through high-level `connect`
/// and `with_socket`; low-level upgrades require open-time configuration.
pub opaque type UpgradeOptions {
  UpgradeOptions(
    closing_timeout: Option(Timeout),
    compress: Option(Bool),
    default_protocol: Option(String),
    flow: Option(Int),
    keepalive: Option(Timeout),
    protocols: List(#(String, String)),
    reply_to: Option(Pid),
    silence_pings: Option(Bool),
    tunnel: Option(Stream),
    handler_options: Option(HandlerOptions),
  )
}

/// The value Gun forwards unchanged to a WebSocket protocol handler module as
/// its `user_opts` upgrade option. Custom handlers are unsupported internal
/// seams; Socket teardown bookkeeping requires Gun's default handler.
@internal
pub type HandlerOptions

/// One Gun WebSocket upgrade option, encoded for the Erlang FFI boundary.
///
/// `upgrade_options_to_ffi` turns `UpgradeOptions` into a list of these
/// values. `src/gluegun_ffi.erl` pattern matches each variant and builds the
/// matching `gun:ws_opts()` map entry.
@internal
pub type UpgradeOption {
  ClosingTimeout(Timeout)
  Compress(Bool)
  DefaultProtocol(String)
  Flow(Int)
  Keepalive(Timeout)
  Protocols(List(#(String, String)))
  ReplyTo(Pid)
  SilencePings(Bool)
  Tunnel(Stream)
  UserOptions(HandlerOptions)
}

/// Construct a reusable WebSocket handle from an upgraded connection and stream.
@internal
pub fn socket(
  connection: Connection,
  stream: Stream,
  timeout: Timeout,
) -> Socket {
  from_upgrade(connection, stream, Handshake([], None), timeout)
}

/// Adopt a completed upgrade. Call immediately after `await_upgrade`, in the
/// process receiving this stream's Gun messages. This process owns receives
/// and close. Use socket receive helpers, or pass each actor-delivered envelope
/// to `record_frame`, since close tracks delivered frames to restore finite
/// flow credit during teardown.
///
/// Adopting a stream does not transfer the Gun connection's ownership.
/// If this receiver did not open the connection, see `close` for the
/// owner-only `gun_down` limitation.
pub fn from_upgrade(
  connection connection: Connection,
  stream stream: Stream,
  handshake handshake: Handshake,
  timeout timeout: Timeout,
) -> Socket {
  Socket(
    connection: connection,
    stream: stream,
    timeout: timeout,
    peer_close: ffi_peer_close(),
    handshake: handshake,
  )
}

/// Construct default high-level WebSocket connection options.
pub fn options() -> Options {
  Options(
    connect_options: connection.options()
      |> connection.with_protocols([connection.Http1]),
    headers: [],
    upgrade_options: upgrade_options(),
    timeout: connection.default_timeout(),
  )
}

/// Set headers sent with the WebSocket upgrade request.
///
/// Upgrades have no request body. A positive `Content-Length` returns
/// `InvalidOptions` before calling Gun; omit it or use zero.
/// Gun owns `connection`, `upgrade`, `sec-websocket-key`,
/// `sec-websocket-version`, `sec-websocket-protocol`, and
/// `sec-websocket-extensions`. Supplying these headers returns `InvalidOptions`
/// during upgrade. Use `with_subprotocols` and `with_compress` instead.
pub fn with_headers(
  options: Options,
  headers headers: List(Header),
) -> Options {
  Options(..options, headers: headers)
}

/// Set Gun connection options used when opening the connection.
pub fn with_connect_options(
  options: Options,
  connect_options connect: connection.ConnectOptions,
) -> Options {
  Options(..options, connect_options: connect)
}

/// Set Gun WebSocket upgrade options used for the upgrade request.
pub fn with_upgrade_options(
  options: Options,
  upgrade_options upgrade: UpgradeOptions,
) -> Options {
  Options(..options, upgrade_options: upgrade)
}

/// Set one setup timeout for connection readiness and upgrade.
///
/// Default receives and close each use the configured timeout separately.
///
/// Use `receive_frame_within` or `receive_app_frame_within` to override one
/// receive without changing the setup or close timeout.
pub fn with_timeout(options: Options, timeout timeout: Timeout) -> Options {
  Options(..options, timeout: timeout)
}

/// Inspect configured upgrade headers. Intended for deterministic tests.
@internal
pub fn options_headers(options: Options) -> List(Header) {
  options.headers
}

/// Inspect configured connection options. Intended for deterministic tests.
@internal
pub fn options_connect_options(options: Options) -> connection.ConnectOptions {
  options.connect_options
}

/// Inspect configured upgrade options. Intended for deterministic tests.
@internal
pub fn options_upgrade_options(options: Options) -> UpgradeOptions {
  options.upgrade_options
}

/// Inspect configured timeout. Intended for deterministic tests.
@internal
pub fn options_timeout(options: Options) -> Timeout {
  options.timeout
}

/// Construct default WebSocket upgrade options.
pub fn upgrade_options() -> UpgradeOptions {
  UpgradeOptions(
    closing_timeout: None,
    compress: None,
    default_protocol: None,
    flow: None,
    keepalive: None,
    protocols: [],
    reply_to: None,
    silence_pings: None,
    tunnel: None,
    handler_options: None,
  )
}

/// Open a Gun connection, perform a WebSocket upgrade, and return a reusable
/// socket.
///
/// The connection is opened with the configured connect options, awaited up
/// to readiness, then upgraded. If any step fails the underlying Gun
/// connection is closed automatically. On success the caller owns the
/// returned `Socket` and must eventually call `close`
/// (or use `with_socket` for scoped cleanup).
///
/// One monotonic setup budget starts just before opening the connection and
/// covers readiness and upgrade. `Infinity` permits an unlimited wait.
/// Local preparation, mailbox scans, scheduling, and cleanup can add elapsed
/// time. Failed setup retains its original error while termination uses a
/// separate supervisor-stop allowance.
///
/// Defaults to HTTP/1.1; HTTP/2 is rejected with `UnsupportedFeature`
/// because Gun does not support WebSocket over HTTP/2.
/// An explicit upgrade `with_keepalive` setting takes precedence over
/// `connection.with_websocket_keepalive` and is applied when opening.
/// If absent, the connection setting or Gun's default (no pings) is preserved.
///
/// The caller must receive the handshake. A `reply_to` PID other than the
/// caller returns `InvalidOptions` before opening a connection, even with
/// `Infinity`. For another receiver, use `upgrade`, then `await_upgrade` and
/// `from_upgrade` in that receiver.
pub fn connect(
  host host: String,
  port port: Int,
  path path: String,
  options options: Options,
) -> Result(Socket, error.GluegunError) {
  connect_detailed(host, port, path, options)
  |> result.map_error(legacy_upgrade_error)
}

/// Open a WebSocket and retain the HTTP status and headers if it is rejected.
///
/// The connection is terminated on every failure, as with `connect`.
/// Rejection cleanup uses the separate finite allowance of `await_upgrade_detailed`.
pub fn connect_detailed(
  host host: String,
  port port: Int,
  path path: String,
  options options: Options,
) -> Result(Socket, UpgradeError) {
  let caller = process.self()
  use _ <- result.try(
    case options.upgrade_options.reply_to {
      Some(receiver) if receiver != caller ->
        Error(error.InvalidOptions(
          "WebSocket connect requires reply_to to be the calling process; use upgrade and await_upgrade for another receiver",
        ))
      Some(_) | None -> Ok(Nil)
    }
    |> result.map_error(UpgradeFailure),
  )
  let deadline = connection.deadline(options.timeout)
  use opened_connection <- result.try(
    connection.open(connect_options(options), host: host, port: port)
    |> result.map_error(UpgradeFailure),
  )

  close_on_error(opened_connection, {
    use wait <- result.try(
      remaining_setup_time(deadline) |> result.map_error(UpgradeFailure),
    )
    use protocol <- result.try(
      connection.await_up(opened_connection, wait)
      |> result.map_error(UpgradeFailure),
    )
    use #(stream, handshake) <- result.try(upgrade_before_deadline_detailed(
      opened_connection,
      protocol,
      path,
      options,
      deadline,
    ))
    Ok(from_upgrade(opened_connection, stream, handshake, options.timeout))
  })
}

/// Complete setup after connection readiness. Intended for deterministic tests.
@internal
pub fn connect_after_up(
  opened_connection: Connection,
  protocol: Protocol,
  path: String,
  options: Options,
) -> Result(Socket, error.GluegunError) {
  close_on_error(opened_connection, {
    use _ <- result.try(case connection.milliseconds(0) == Ok(options.timeout) {
      True -> Error(error.Timeout)
      False -> Ok(Nil)
    })
    let deadline = connection.deadline(options.timeout)
    use #(stream, handshake) <- result.try(upgrade_before_deadline(
      opened_connection,
      protocol,
      path,
      options,
      deadline,
    ))
    Ok(from_upgrade(opened_connection, stream, handshake, options.timeout))
  })
}

/// Complete the upgrade within an existing setup deadline.
@internal
pub fn upgrade_before_deadline(
  connection: Connection,
  protocol: Protocol,
  path: String,
  options: Options,
  deadline: Option(Int),
) -> Result(#(Stream, Handshake), error.GluegunError) {
  upgrade_before_deadline_detailed(
    connection,
    protocol,
    path,
    options,
    deadline,
  )
  |> result.map_error(legacy_upgrade_error)
}

fn upgrade_before_deadline_detailed(
  connection: Connection,
  protocol: Protocol,
  path: String,
  options: Options,
  deadline: Option(Int),
) -> Result(#(Stream, Handshake), UpgradeError) {
  use _ <- result.try(
    remaining_setup_time(deadline) |> result.map_error(UpgradeFailure),
  )
  use stream <- result.try(
    upgrade(
      connection,
      protocol,
      path,
      options.headers,
      UpgradeOptions(..options.upgrade_options, keepalive: None),
    )
    |> result.map_error(UpgradeFailure),
  )
  use handshake <- result.try(await_upgrade_detailed_until(
    connection,
    stream,
    deadline,
  ))
  Ok(#(stream, handshake))
}

fn remaining_setup_time(
  deadline: Option(Int),
) -> Result(Timeout, error.GluegunError) {
  let remaining = connection.remaining(deadline)
  case Ok(remaining) == connection.milliseconds(0) {
    True -> Error(error.Timeout)
    False -> Ok(remaining)
  }
}

/// Effective options: WebSockets cannot negotiate HTTP/2 or resume on retry.
@internal
pub fn connect_options(options: Options) -> connection.ConnectOptions {
  let connect_options = case options.upgrade_options.keepalive {
    Some(interval) ->
      connection.with_websocket_keepalive(options.connect_options, interval)
    None -> options.connect_options
  }
  connect_options
  |> connection.with_protocols([connection.Http1])
  |> connection.with_retry(connection.default_retry_count())
}

fn close_on_error(
  opened_connection: Connection,
  result: Result(a, e),
) -> Result(a, e) {
  case result {
    Error(error) -> {
      let _ = connection.terminate(opened_connection)
      Error(error)
    }
    Ok(value) -> Ok(value)
  }
}

/// Open a WebSocket, run a callback, then send the close frame and close
/// the underlying connection.
///
/// Scoped lifecycle helper. Use this when the WebSocket session is
/// self-contained. The callback receives a reusable `Socket`. Errors from
/// the callback take precedence over cleanup errors; cleanup is attempted
/// even when the callback fails. If the callback panics, fails an assertion,
/// or raises an Erlang exception, teardown uses a finite close deadline before
/// re-raising the original exception class, reason, and stack. Cleanup cannot
/// replace it.
///
/// Like `connect`, rejects a different `reply_to` PID with `InvalidOptions`
/// before opening a connection or calling the callback.
pub fn with_socket(
  host host: String,
  port port: Int,
  path path: String,
  options options: Options,
  callback callback: fn(Socket) -> Result(a, error.GluegunError),
) -> Result(a, error.GluegunError) {
  with_socket_from(
    connect(host: host, port: port, path: path, options: options),
    callback,
  )
}

/// Run a scoped callback after setup. Intended for deterministic tests.
@internal
pub fn with_socket_from(
  setup: Result(Socket, error.GluegunError),
  callback: fn(Socket) -> Result(a, error.GluegunError),
) -> Result(a, error.GluegunError) {
  use socket <- result.try(setup)
  let #(callback_result, cleanup_result) =
    ffi_ws_with_cleanup(fn() { callback(socket) }, fn() { close(socket) })
  with_socket_result(callback_result, cleanup_result)
}

/// Like `with_socket`, but retain rejected HTTP status and headers.
///
/// Callback errors take precedence over close errors. Both are returned as
/// `UpgradeFailure`; rejection cleanup failures retain the response details.
pub fn with_socket_detailed(
  host host: String,
  port port: Int,
  path path: String,
  options options: Options,
  callback callback: fn(Socket) -> Result(a, error.GluegunError),
) -> Result(a, UpgradeError) {
  use socket <- result.try(connect_detailed(host, port, path, options))
  let #(callback_result, cleanup_result) =
    ffi_ws_with_cleanup(fn() { callback(socket) }, fn() { close(socket) })
  with_socket_result(callback_result, cleanup_result)
  |> result.map_error(UpgradeFailure)
}

/// Combine callback and cleanup results using `with_socket` error precedence.
@internal
pub fn with_socket_result(
  callback_result: Result(a, error.GluegunError),
  cleanup_result: Result(Nil, error.GluegunError),
) -> Result(a, error.GluegunError) {
  use value <- result.try(callback_result)
  use _ <- result.try(cleanup_result)
  Ok(value)
}

/// Set Gun's WebSocket closing timeout.
pub fn with_closing_timeout(
  options: UpgradeOptions,
  timeout timeout: Timeout,
) -> UpgradeOptions {
  UpgradeOptions(..options, closing_timeout: Some(timeout))
}

/// Enable or disable WebSocket compression.
pub fn with_compress(
  options: UpgradeOptions,
  enabled enabled: Bool,
) -> UpgradeOptions {
  UpgradeOptions(..options, compress: Some(enabled))
}

/// Set a positive initial WebSocket flow-control allowance.
///
/// Use `update_flow(socket, increment)` to add credit after receiving frames.
/// With Gun's default handler, each delivered frame consumes one credit,
/// including visible ping and pong frames. Credit does not limit frame bytes
/// or frames already buffered.
pub fn with_flow(
  options: UpgradeOptions,
  initial_flow initial_flow: Int,
) -> Result(UpgradeOptions, error.GluegunError) {
  case initial_flow > 0 {
    True -> Ok(UpgradeOptions(..options, flow: Some(initial_flow)))
    False ->
      Error(error.InvalidOptions("WebSocket initial flow must be positive"))
  }
}

/// Set the interval between automatic pings for `connect` and `with_socket`.
///
/// High-level helpers apply this value at connection open, overriding any
/// `connection.with_websocket_keepalive` setting. Without it, they preserve
/// the connection setting or Gun's default `infinity()` (no pings).
/// This does not change the caller's receive timeout.
///
/// Low-level `upgrade` rejects this option with `InvalidOptions`, even for
/// `infinity()`: configure `connection.with_websocket_keepalive` before
/// opening the connection instead.
pub fn with_keepalive(
  options: UpgradeOptions,
  timeout timeout: Timeout,
) -> UpgradeOptions {
  UpgradeOptions(..options, keepalive: Some(timeout))
}

/// Enable or disable silencing automatic ping frames.
pub fn with_silence_pings(
  options: UpgradeOptions,
  enabled enabled: Bool,
) -> UpgradeOptions {
  UpgradeOptions(..options, silence_pings: Some(enabled))
}

/// Set the default WebSocket protocol callback module.
@internal
pub fn with_default_protocol_module(
  options: UpgradeOptions,
  module_name: String,
) -> UpgradeOptions {
  UpgradeOptions(..options, default_protocol: Some(module_name))
}

/// Add a WebSocket subprotocol callback module.
@internal
pub fn with_protocol_module(
  options: UpgradeOptions,
  protocol: String,
  module_name: String,
) -> UpgradeOptions {
  UpgradeOptions(
    ..options,
    protocols: list.append(options.protocols, [#(protocol, module_name)]),
  )
}

/// Offer subprotocols using Gun's standard WebSocket handler. Invalid tokens
/// and exact duplicate names return `InvalidOptions` before sending.
/// Order and case are preserved; `"chat"` and `"Chat"` are distinct names.
pub fn with_subprotocols(
  options: UpgradeOptions,
  protocols protocols: List(String),
) -> UpgradeOptions {
  UpgradeOptions(
    ..options,
    protocols: list.map(protocols, fn(protocol) { #(protocol, "gun_ws_h") }),
  )
}

/// Deliver upgrade and frame messages to this process. That receiver must
/// await the upgrade, adopt it, receive frames, and close its socket.
///
/// This does not transfer connection ownership or redirect `gun_up` and
/// `gun_down`; those still go only to the process that opened the connection.
/// A non-owner receiver can get a close error after a successful handshake;
/// see `close`. Keep the connection owner alive for the socket's lifetime.
///
/// `connect` and `with_socket` accept only the caller's PID. To delegate
/// reception, use `upgrade`, then `await_upgrade` and `from_upgrade` in the
/// receiver.
pub fn with_reply_to(
  options: UpgradeOptions,
  receiver receiver: Pid,
) -> UpgradeOptions {
  with_reply_to_raw(options, receiver)
}

@internal
pub fn with_reply_to_raw(
  options: UpgradeOptions,
  reply_to: Pid,
) -> UpgradeOptions {
  UpgradeOptions(..options, reply_to: Some(reply_to))
}

@internal
pub fn with_tunnel_raw(
  options: UpgradeOptions,
  tunnel: Stream,
) -> UpgradeOptions {
  UpgradeOptions(..options, tunnel: Some(tunnel))
}

@internal
pub fn with_handler_options_raw(
  options: UpgradeOptions,
  handler_options: HandlerOptions,
) -> UpgradeOptions {
  UpgradeOptions(..options, handler_options: Some(handler_options))
}

/// Convert WebSocket upgrade options to the typed shape the Erlang FFI expects.
@internal
pub fn upgrade_options_to_ffi(options: UpgradeOptions) -> List(UpgradeOption) {
  []
  |> prepend_optional(options.closing_timeout, ClosingTimeout)
  |> prepend_optional(options.compress, Compress)
  |> prepend_optional(options.default_protocol, DefaultProtocol)
  |> prepend_optional(options.flow, Flow)
  |> prepend_optional(options.keepalive, Keepalive)
  |> prepend_optional(non_empty(options.protocols), Protocols)
  |> prepend_optional(options.reply_to, ReplyTo)
  |> prepend_optional(options.silence_pings, SilencePings)
  |> prepend_optional(options.tunnel, Tunnel)
  |> prepend_optional(options.handler_options, UserOptions)
}

/// Initiate a WebSocket upgrade with options when the negotiated protocol is known.
///
/// Returns `UnsupportedFeature` for HTTP/2 because Gun does not support
/// WebSocket over HTTP/2. Path, headers, subprotocol tokens, and subprotocol
/// name uniqueness are validated before calling Gun; invalid input returns
/// `InvalidOptions`. Subprotocol names are case-sensitive.
/// Upgrades have no request body, so a positive `Content-Length` also returns
/// `InvalidOptions`. An absent or zero `Content-Length` is accepted.
/// Gun-owned handshake headers are rejected. Use `with_subprotocols` and
/// `with_compress` instead of setting protocol or extension headers.
/// `with_keepalive` also returns `InvalidOptions` before sending an upgrade:
/// use `connection.with_websocket_keepalive` before `connection.open`.
pub fn upgrade(
  connection connection: Connection,
  protocol protocol: Protocol,
  path path: String,
  headers headers: List(Header),
  options options: UpgradeOptions,
) -> Result(Stream, error.GluegunError) {
  case protocol {
    connection.Http1 ->
      ffi_ws_upgrade(connection, path, headers, upgrade_options_to_ffi(options))
    connection.Http2 ->
      Error(error.UnsupportedFeature("WebSocket upgrade requires HTTP/1.1"))
  }
}

/// Wait for the WebSocket upgrade confirmation (`101 Switching Protocols`).
///
/// Call this after `upgrade`. Informational responses are skipped under one
/// absolute deadline. A zero timeout polls one queued message; if it is
/// informational, this returns `Timeout` without receiving another message.
/// Successful handshakes retain the response headers and selected subprotocol.
/// A rejected HTTP response returns the existing `InvalidMessage`, even when
/// cleanup fails. Cleanup can add one second and may leave later messages;
/// use `await_upgrade_detailed` to distinguish that failure.
pub fn await_upgrade(
  connection connection: Connection,
  stream stream: Stream,
  timeout timeout: Timeout,
) -> Result(Handshake, error.GluegunError) {
  await_upgrade_detailed(connection, stream, timeout)
  |> result.map_error(legacy_upgrade_error)
}

/// Wait for an upgrade, preserving the status and headers of HTTP rejections.
///
/// After rejection, cleanup has a separate one-second allowance, even when
/// the upgrade timeout is infinite. It consumes only this stream through its
/// terminal response, then synchronizes with Gun and drains the stream.
/// Call from the stream's `reply_to` receiver. A successful cleanup leaves
/// connection lifecycle messages and other streams in the mailbox.
/// Do not issue other commands for the upgrade stream after starting it.
/// `RejectionCleanupFailed` retains the response but may leave queued or
/// later messages in the receiver's mailbox. The caller owns the connection
/// and must decide how to handle it; this function never closes a shared connection. A
/// connection-level event remains in the mailbox and may result in a cleanup
/// timeout if the connection stays alive for retries.
/// Finite upgrade flow can stall a rejection body in Gun 2.8, and adding flow
/// does not reliably resume it. See issue #78 for HTTP/1 cancellation limits.
pub fn await_upgrade_detailed(
  connection connection: Connection,
  stream stream: Stream,
  timeout timeout: Timeout,
) -> Result(Handshake, UpgradeError) {
  let deadline = connection.deadline(timeout)
  await_upgrade_next(
    connection,
    stream,
    deadline,
    connection.remaining(deadline),
  )
}

/// Await an upgrade using an existing deadline.
@internal
pub fn await_upgrade_until(
  connection: Connection,
  stream: Stream,
  deadline: Option(Int),
) -> Result(Handshake, error.GluegunError) {
  await_upgrade_detailed_until(connection, stream, deadline)
  |> result.map_error(legacy_upgrade_error)
}

fn await_upgrade_detailed_until(
  connection: Connection,
  stream: Stream,
  deadline: Option(Int),
) -> Result(Handshake, UpgradeError) {
  use wait <- result.try(
    remaining_setup_time(deadline) |> result.map_error(UpgradeFailure),
  )
  await_upgrade_next(connection, stream, deadline, wait)
}

fn await_upgrade_next(
  connection: Connection,
  stream: Stream,
  deadline: Option(Int),
  wait: Timeout,
) -> Result(Handshake, UpgradeError) {
  use received <- result.try(
    ffi_ws_await(connection, stream, wait)
    |> result.map_error(UpgradeFailure),
  )
  case received {
    message.Inform(_, _) ->
      await_upgrade_detailed_until(connection, stream, deadline)
    message.Response(fin, status, headers) ->
      case ffi_ws_cleanup_rejection(connection, stream, fin) {
        Ok(Nil) -> Error(Rejected(status, headers))
        Error(reason) -> Error(RejectionCleanupFailed(status, headers, reason))
      }
    message.Data(_, _)
    | message.Trailers(_)
    | message.Push(_, _, _, _)
    | message.Upgrade(_, _)
    | message.WebSocket(_) ->
      await_upgrade_from(Ok(received)) |> result.map_error(UpgradeFailure)
  }
}

fn legacy_upgrade_error(reason: UpgradeError) -> error.GluegunError {
  case reason {
    Rejected(_, _) | RejectionCleanupFailed(_, _, _) ->
      error.InvalidMessage("websocket.await_upgrade: expected Upgrade message")
    UpgradeFailure(reason) -> reason
  }
}

/// Send a single WebSocket frame using a reusable socket.
///
/// Supported frame types: `Text`, `Binary`, `Ping`, `Pong`, `Close`,
/// `CloseWithReason`. Invalid control frames return `InvalidMessage` before
/// calling Gun. Ping and Pong payloads can contain at most 125 bytes. Close
/// reasons must be valid UTF-8 and contain at most 123 bytes.
/// Accepted close codes: 1000-1003, 1007-1014, and 3000-4999.
pub fn send_frame(
  socket socket: Socket,
  frame frame: Frame,
) -> Result(Nil, error.GluegunError) {
  ffi_ws_send(socket.connection, socket.stream, [frame])
}

/// Send a text WebSocket frame using a reusable socket.
pub fn send_text(
  socket socket: Socket,
  text text: String,
) -> Result(Nil, error.GluegunError) {
  send_frame(socket, message.Text(text))
}

/// Send a binary WebSocket frame using a reusable socket.
pub fn send_binary(
  socket socket: Socket,
  data data: BitArray,
) -> Result(Nil, error.GluegunError) {
  send_frame(socket, message.Binary(data))
}

/// Send a ping WebSocket frame using a reusable socket.
pub fn ping(
  socket socket: Socket,
  data data: BitArray,
) -> Result(Nil, error.GluegunError) {
  send_frame(socket, message.Ping(data))
}

/// Send a pong WebSocket frame using a reusable socket.
pub fn pong(
  socket socket: Socket,
  data data: BitArray,
) -> Result(Nil, error.GluegunError) {
  send_frame(socket, message.Pong(data))
}

/// Send a close WebSocket frame using a reusable socket.
///
/// This only sends the close frame; it does not close the underlying Gun
/// connection. Follow with `close(socket)` or use
/// `with_socket` for automatic teardown.
pub fn send_close_frame(
  socket socket: Socket,
) -> Result(Nil, error.GluegunError) {
  send_frame(socket, message.Close)
}

/// Send a close frame, await the peer, then release the Gun process.
///
/// The handshake uses one deadline: the socket's finite timeout, or five
/// seconds for `Infinity`. Other frames do not extend it. A missing peer close
/// returns `Timeout`; connection and stream failures return their typed errors.
/// Teardown still terminates the process and flushes its queued Gun messages
/// from this caller after a handshake error. The handshake error takes
/// precedence over a termination error.
///
/// Process teardown tries supervisor shutdown for up to 100 milliseconds,
/// then kills on failure or expiry. This allowance is separate from the
/// handshake deadline; waiting for exit and mailbox cleanup can add time.
///
/// An already-exited connection returns `Ok(Nil)`. Repeated close is safe.
/// Call from the socket's receiver; other receivers and external forwarders
/// need separate mailbox cleanup. Do not reuse the socket after this call.
///
/// Gun sends `gun_down` only to the process that opened the connection,
/// even when `with_reply_to` redirects frames. A non-owner receiver can
/// complete the peer close handshake but still return `Timeout` or
/// `ConnectionDown`, because it cannot receive the normal `gun_down`
/// confirmation. Prefer opening and receiving in the same process.
///
/// Teardown calls `connection.terminate`, whose flush also removes queued
/// Erlang `DOWN` notifications for all this caller's monitors of the connection.
pub fn close(socket socket: Socket) -> Result(Nil, error.GluegunError) {
  ffi_ws_close(
    socket.connection,
    socket.stream,
    socket.timeout,
    socket.peer_close,
  )
}

/// Send one or more WebSocket frames on the stream.
///
/// Validates the complete list before sending. If a frame is invalid, returns
/// `InvalidMessage` without sending any frame.
/// `Close` or `CloseWithReason` must be the last frame in the list. A frame
/// after either close variant returns `InvalidMessage` without sending any frame.
///
/// Binary, ping, pong, and close-reason payloads must contain whole bytes.
/// Empty payloads are valid. A non-byte-aligned `BitArray` returns
/// `InvalidMessage` before Gun receives any frame in the list. Payloads are
/// never padded or truncated, and the connection remains usable.
pub fn send_many(
  socket socket: Socket,
  frames frames: List(Frame),
) -> Result(Nil, error.GluegunError) {
  ffi_ws_send(socket.connection, socket.stream, frames)
}

/// Add a positive increment to the socket's WebSocket flow-control allowance.
///
/// With Gun's default handler, each delivered frame consumes one credit,
/// including visible ping and pong frames skipped by `receive_app_frame`.
/// Finite credit pauses socket reads; it does not limit frame bytes or frames
/// already buffered. Zero or negative increments return `InvalidOptions`
/// without calling Gun. Success confirms dispatch, not receipt by the peer.
/// This does not change the socket's receive or close bookkeeping.
pub fn update_flow(
  socket socket: Socket,
  increment increment: Int,
) -> Result(Nil, error.GluegunError) {
  request.update_flow(socket.connection, socket.stream, increment)
}

/// Receive the next WebSocket frame using a reusable socket.
///
/// Returns `Ok(frame)` when a WebSocket frame arrives.
/// Returns `Error(InvalidMessage(...))` if a non-WebSocket message arrives
/// (e.g. an HTTP response or upgrade acknowledgement that arrived out of order).
/// Returns `DecodeError` for malformed incoming values, `Timeout` when no
/// frame arrives, and `ConnectionDown` on disconnect (even with Gun retries).
/// Only this socket's stream and connection messages are consumed.
/// A receive `Timeout` does not close the socket.
pub fn receive_frame(
  socket socket: Socket,
) -> Result(Frame, error.GluegunError) {
  receive_frame_within(socket, socket.timeout)
}

/// Receive the next WebSocket frame with a timeout for this call only.
///
/// Uses the same message handling as `receive_frame`. A zero timeout polls
/// queued frames; `Infinity` permits an unlimited wait. A receive `Timeout`
/// does not close the socket. This call does not change the socket's default
/// receive timeout or its setup and close limits.
pub fn receive_frame_within(
  socket socket: Socket,
  timeout timeout: Timeout,
) -> Result(Frame, error.GluegunError) {
  ffi_ws_await(socket.connection, socket.stream, timeout)
  |> receive_from
  |> ffi_record_peer_close(socket.peer_close)
}

/// Record a WebSocket envelope received through `message.select`.
///
/// Checks the socket's connection and stream before recording peer-close and
/// delivered flow credit, then returns the frame. A different source or a
/// non-WebSocket envelope returns `InvalidMessage` without changing state.
/// Call exactly once per delivered envelope in the socket's receiver, before
/// handling the frame or closing. Do not also receive it through a socket helper.
pub fn record_frame(
  socket socket: Socket,
  envelope envelope: message.Envelope,
) -> Result(Frame, error.GluegunError) {
  ffi_record_envelope(
    envelope,
    socket.connection,
    socket.stream,
    socket.peer_close,
  )
}

/// Receive the next application frame, handling ping/pong control frames.
///
/// Gun automatically answers incoming pings with a matching pong. This helper
/// skips visible ping and pong frames, including empty payloads, without sending
/// another reply. Text, binary, close, and close-with-reason frames are returned
/// to the caller. Use `pong` to send an explicit pong.
///
/// Each call uses one total deadline from the socket's timeout. Skipped
/// control frames do not restart it. `Infinity` permits an unlimited wait;
/// a zero timeout polls one queued frame. A skipped control frame ends the
/// call with `Timeout` without receiving another frame.
/// A receive `Timeout` does not close the socket.
pub fn receive_app_frame(
  socket socket: Socket,
) -> Result(Frame, error.GluegunError) {
  receive_app_frame_within(socket, socket.timeout)
}

/// Receive the next application frame with a timeout for this call only.
///
/// Uses one total deadline while skipping visible ping and pong frames.
/// A zero timeout polls one queued frame; a skipped control frame returns
/// `Timeout` without receiving another frame.
/// `Infinity` permits an unlimited wait. A receive `Timeout` does not close
/// the socket. This call does not change the socket's default receive timeout
/// or its setup and close limits.
pub fn receive_app_frame_within(
  socket socket: Socket,
  timeout timeout: Timeout,
) -> Result(Frame, error.GluegunError) {
  receive_app_frame_next(socket, connection.deadline(timeout))
}

fn receive_app_frame_until(
  socket: Socket,
  deadline: Option(Int),
) -> Result(Frame, error.GluegunError) {
  use _ <- result.try(case connection.expired(deadline) {
    True -> Error(error.Timeout)
    False -> Ok(Nil)
  })
  receive_app_frame_next(socket, deadline)
}

fn receive_app_frame_next(
  socket: Socket,
  deadline: Option(Int),
) -> Result(Frame, error.GluegunError) {
  use frame <- result.try(receive_frame_within(
    socket,
    connection.remaining(deadline),
  ))
  case frame {
    message.Ping(_) | message.Pong(_) ->
      receive_app_frame_until(socket, deadline)
    message.Text(_)
    | message.Binary(_)
    | message.Close
    | message.CloseWithReason(_, _) -> Ok(frame)
  }
}

/// Route pre-resolved frame results through application-frame handling.
///
/// This is an internal helper exposed for deterministic unit testing.
/// Production callers should use `receive_app_frame/1` instead.
@internal
pub fn receive_app_frame_from(
  frame_results: List(Result(Frame, error.GluegunError)),
) -> Result(Frame, error.GluegunError) {
  case frame_results {
    [] ->
      Error(error.InvalidMessage(
        "websocket.receive_app_frame: expected WebSocket application frame",
      ))
    [frame_result, ..rest] -> {
      use frame <- result.try(frame_result)
      case frame {
        message.Ping(_) | message.Pong(_) -> receive_app_frame_from(rest)
        message.Text(_)
        | message.Binary(_)
        | message.Close
        | message.CloseWithReason(_, _) -> Ok(frame)
      }
    }
  }
}

/// Route a pre-resolved message result to a WebSocket frame.
///
/// This is an internal helper exposed for deterministic unit testing.
/// Production callers should use `receive_frame` instead.
@internal
pub fn receive_from(
  message_result: Result(message.Message, error.GluegunError),
) -> Result(Frame, error.GluegunError) {
  use message <- result.try(message_result)
  case message {
    message.WebSocket(frame) -> Ok(frame)
    message.Upgrade(_, _) ->
      Error(error.InvalidMessage(
        "websocket.receive: expected WebSocket frame, got Upgrade message; call await_upgrade first",
      ))
    message.Inform(_, _)
    | message.Response(_, _, _)
    | message.Data(_, _)
    | message.Trailers(_)
    | message.Push(_, _, _, _) ->
      Error(error.InvalidMessage(
        "websocket.receive: expected WebSocket frame, got HTTP message",
      ))
  }
}

/// Route a pre-resolved message result to an upgrade confirmation.
///
/// This is an internal helper exposed for deterministic unit testing.
/// Production callers should use `await_upgrade/3` instead.
@internal
pub fn await_upgrade_from(
  message_result: Result(message.Message, error.GluegunError),
) -> Result(Handshake, error.GluegunError) {
  use message <- result.try(message_result)
  case message {
    message.Upgrade(_, headers) -> {
      let selected_result =
        headers
        |> list.find_map(fn(header) {
          case header {
            #("sec-websocket-protocol", value) -> Ok(string.trim(value))
            _ -> Error(Nil)
          }
        })
      let selected = case selected_result {
        Ok(protocol) -> Some(protocol)
        Error(_) -> None
      }
      Ok(Handshake(headers, selected))
    }
    message.Inform(_, _)
    | message.Response(_, _, _)
    | message.Data(_, _)
    | message.Trailers(_)
    | message.Push(_, _, _, _)
    | message.WebSocket(_) ->
      Error(error.InvalidMessage(
        "websocket.await_upgrade: expected Upgrade message",
      ))
  }
}

@external(erlang, "gluegun_ffi", "ws_await")
fn ffi_ws_await(
  connection: Connection,
  stream: Stream,
  timeout: Timeout,
) -> Result(message.Message, error.GluegunError)

@external(erlang, "gluegun_ffi", "ws_cleanup_rejection")
fn ffi_ws_cleanup_rejection(
  connection: Connection,
  stream: Stream,
  fin: fin.Fin,
) -> Result(Nil, error.GluegunError)

@external(erlang, "gluegun_ffi", "ws_upgrade")
fn ffi_ws_upgrade(
  connection: Connection,
  path: String,
  headers: List(Header),
  options: List(UpgradeOption),
) -> Result(Stream, error.GluegunError)

@external(erlang, "gluegun_ffi", "ws_send")
fn ffi_ws_send(
  connection: Connection,
  stream: Stream,
  frames: List(Frame),
) -> Result(Nil, error.GluegunError)

@external(erlang, "gluegun_ffi", "ws_peer_close")
fn ffi_peer_close() -> PeerClose

@external(erlang, "gluegun_ffi", "ws_record_peer_close")
fn ffi_record_peer_close(
  frame: Result(Frame, error.GluegunError),
  peer_close: PeerClose,
) -> Result(Frame, error.GluegunError)

@external(erlang, "gluegun_ffi", "ws_close")
fn ffi_ws_close(
  connection: Connection,
  stream: Stream,
  timeout: Timeout,
  peer_close: PeerClose,
) -> Result(Nil, error.GluegunError)

@external(erlang, "gluegun_ffi", "ws_record_envelope")
fn ffi_record_envelope(
  envelope: message.Envelope,
  connection: Connection,
  stream: Stream,
  peer_close: PeerClose,
) -> Result(Frame, error.GluegunError)

@external(erlang, "gluegun_ffi", "ws_with_cleanup")
fn ffi_ws_with_cleanup(
  callback: fn() -> Result(a, error.GluegunError),
  cleanup: fn() -> Result(Nil, error.GluegunError),
) -> #(Result(a, error.GluegunError), Result(Nil, error.GluegunError))

fn prepend_optional(
  options: List(UpgradeOption),
  value: Option(value),
  encode: fn(value) -> UpgradeOption,
) -> List(UpgradeOption) {
  case value {
    Some(value) -> [encode(value), ..options]
    None -> options
  }
}

fn non_empty(values: List(value)) -> Option(List(value)) {
  case values {
    [] -> None
    _ -> Some(values)
  }
}
