//// Connection management for Erlang Gun.
////
//// Open a Gun process, wait for it to be ready, choose transport and HTTP
//// protocol preferences, then close or shut down the connection. Connections
//// are Erlang process resources and are available on the Erlang target only.

import gleam/bool
import gleam/erlang/process.{type Monitor}
import gleam/list
import gleam/option.{type Option, None, Some}
import gluegun/error
import gluegun/internal
import gluegun/tls

/// Transport selection for a Gun connection.
///
/// This type is closed; new variants are a breaking change. Pin to a major
/// version.
pub type Transport {
  /// Use TLS on port 443 and TCP on all other ports.
  /// TCP connections do not load TLS trust roots.
  ///
  /// If TLS options are configured with `with_tls_options`, Auto uses TLS
  /// on every port instead: configured TLS options are treated as explicit
  /// TLS intent, so they are never silently discarded on non-443 ports.
  Auto
  /// Force plain TCP (no TLS). Use for `http://` endpoints.
  Tcp
  /// Force TLS. Combine with `tls.with_*` builders for verification settings.
  Tls
}

/// HTTP protocol preference for a Gun connection.
///
/// This type is closed; new variants are a breaking change. Pin to a major
/// version.
///
/// `Http2` is encoded as Gun's `http2` protocol atom, so it can be placed
/// before `Http1` when TLS + ALPN should prefer HTTP/2 and fall back to
/// HTTP/1.1.
pub type Protocol {
  /// HTTP/1.1. Required for WebSocket upgrades.
  Http1
  /// HTTP/2. Negotiated via ALPN when paired with TLS.
  Http2
}

/// Timeout in milliseconds, or no limit.
pub opaque type Timeout {
  /// A finite duration from 0 through 4_294_967_295 milliseconds, inclusive.
  Milliseconds(Int)
  /// No upper bound. Wait indefinitely.
  Infinity
}

/// Address family for DNS lookup and socket connection, without fallback.
pub type AddressFamily {
  Ipv4
  Ipv6
}

/// Number of reconnection attempts after the initial connection attempt.
pub opaque type RetryCount {
  RetryCount(Int)
}

/// Opaque handle for an open Gun connection.
pub type Connection =
  internal.Connection

/// Monitor a Gun process from its receiver.
///
/// Compose `process.select_specific_monitor` with `message.select` to observe
/// unexpected process exits that emit no `gun_down`. Only this monitor's
/// `DOWN` is selected. Remove it with `process.demonitor_process` when closing.
@external(erlang, "gluegun_ffi", "monitor_connection")
pub fn monitor(connection: Connection) -> Monitor

/// One Gun connection option, encoded for the Erlang FFI boundary.
///
/// `options_to_ffi` turns `ConnectOptions` into a list of these values.
/// `src/gluegun_ffi.erl` pattern matches each variant and builds the matching
/// `gun:opts()` map entry, so no option ever crosses the boundary untyped.
@internal
pub type ConnectOption {
  TransportOption(Transport)
  ProtocolsOption(List(Protocol))
  RetryOption(RetryCount)
  ConnectTimeoutOption(Timeout)
  AddressFamilyOption(AddressFamily)
  DomainLookupTimeoutOption(Timeout)
  TlsHandshakeTimeoutOption(Timeout)
  WebsocketKeepaliveOption(Timeout)
  TlsOption(List(tls.TlsSetting))
}

/// Pure representation of connection options before FFI conversion.
///
/// Build with `options()` and the `with_*` builders. Configure retry count,
/// address family, separate setup timeouts, and TLS options as needed, then
/// pass the result to `open(host:, port:)`.
pub opaque type ConnectOptions {
  ConnectOptions(
    transport: Transport,
    protocols: Option(List(Protocol)),
    retry: RetryCount,
    connect_timeout: Timeout,
    tls_options: Option(tls.TlsOptions),
    address_family: Option(AddressFamily),
    domain_lookup_timeout: Option(Timeout),
    tls_handshake_timeout: Option(Timeout),
    websocket_keepalive: Option(Timeout),
  )
}

/// Construct default connection options.
pub fn options() -> ConnectOptions {
  ConnectOptions(
    transport: Auto,
    protocols: None,
    retry: default_retry_count(),
    connect_timeout: default_timeout(),
    tls_options: None,
    address_family: None,
    domain_lookup_timeout: None,
    tls_handshake_timeout: None,
    websocket_keepalive: None,
  )
}

/// Construct a retry count. Zero disables retries; negative values are invalid.
pub fn retry_count(value: Int) -> Result(RetryCount, error.GluegunError) {
  case value >= 0 {
    True -> Ok(RetryCount(value))
    False -> Error(error.InvalidOptions("retry count must be non-negative"))
  }
}

/// No automatic retries. Opt in with `with_retry` when reconnection is useful.
@internal
pub fn default_retry_count() -> RetryCount {
  RetryCount(0)
}

/// Construct a finite timeout.
///
/// Accepts 0 through 4_294_967_295 milliseconds, inclusive, as supported by
/// OTP 27. Returns `InvalidOptions` outside this range; does not clamp.
/// Use `infinity()` to wait without a limit.
pub fn milliseconds(value: Int) -> Result(Timeout, error.GluegunError) {
  case value {
    value if value < 0 ->
      Error(error.InvalidOptions("timeout must be non-negative"))
    value if value > 4_294_967_295 ->
      Error(error.InvalidOptions("timeout must not exceed 4294967295 ms"))
    _ -> Ok(Milliseconds(value))
  }
}

/// Construct a timeout with no upper bound.
pub fn infinity() -> Timeout {
  Infinity
}

/// Construct the default five-second timeout.
@internal
pub fn default_timeout() -> Timeout {
  Milliseconds(5000)
}

/// Set the transport Gun should use for a connection.
pub fn with_transport(
  options: ConnectOptions,
  transport transport: Transport,
) -> ConnectOptions {
  ConnectOptions(..options, transport: transport)
}

/// Set HTTP protocol preference ordering for a connection.
///
/// TLS advertises the protocols in this order in the ALPN ClientHello.
/// The server selects the protocol and can use its own preference order.
/// With no explicit list, Gun's default protocols are unchanged.
///
/// Plain TCP uses only the first protocol, with no fallback.
/// This also applies when `Auto` selects TCP.
/// An empty list makes `open` return `InvalidOptions`.
pub fn with_protocols(
  options: ConnectOptions,
  protocols protocols: List(Protocol),
) -> ConnectOptions {
  ConnectOptions(..options, protocols: Some(protocols))
}

/// Set Gun's retry count, including zero to disable retries.
///
/// Gun waits five seconds between subsequent retries by default. This count
/// does not set that delay or any setup timeout.
/// Gun resets the count after an established connection disconnects, so a
/// long-lived connection can reconnect for more than this number of cycles.
/// Reconnection does not replay failed HTTP requests or restore WebSockets.
pub fn with_retry(
  options: ConnectOptions,
  retry retry: RetryCount,
) -> ConnectOptions {
  ConnectOptions(..options, retry: retry)
}

/// Bound socket connection across the resolved addresses in one attempt.
///
/// This does not cover DNS lookup or TLS handshake. Use
/// `with_domain_lookup_timeout` and `with_tls_handshake_timeout` for those.
pub fn with_connect_timeout(
  options: ConnectOptions,
  timeout timeout: Timeout,
) -> ConnectOptions {
  ConnectOptions(..options, connect_timeout: timeout)
}

/// Select only IPv4 or only IPv6 for DNS lookup and TCP connection.
///
/// TLS uses the same TCP setup. This does not change TLS verification or SNI.
/// With no selection, Gun uses the runtime's default address family.
pub fn with_address_family(
  options: ConnectOptions,
  family family: AddressFamily,
) -> ConnectOptions {
  ConnectOptions(..options, address_family: Some(family))
}

/// Bound DNS lookup per connection attempt. Gun defaults to no limit.
pub fn with_domain_lookup_timeout(
  options: ConnectOptions,
  timeout timeout: Timeout,
) -> ConnectOptions {
  ConnectOptions(..options, domain_lookup_timeout: Some(timeout))
}

/// Bound the TLS handshake per connection attempt. Gun defaults to no limit.
pub fn with_tls_handshake_timeout(
  options: ConnectOptions,
  timeout timeout: Timeout,
) -> ConnectOptions {
  ConnectOptions(..options, tls_handshake_timeout: Some(timeout))
}

/// Set the interval between automatic WebSocket pings, in milliseconds.
///
/// Gun reads this setting from the original connection options, not the
/// upgrade options. Set it before `open`, then upgrade with
/// `websocket.upgrade_options()` without `websocket.with_keepalive`.
/// Defaults to `infinity()` (no automatic pings). This does not change
/// connection, upgrade, or frame receive timeouts.
pub fn with_websocket_keepalive(
  options: ConnectOptions,
  interval interval: Timeout,
) -> ConnectOptions {
  ConnectOptions(..options, websocket_keepalive: Some(interval))
}

/// Set TLS options for TLS or auto-transport connections.
///
/// Configuring TLS options on an `Auto`-transport connection is treated as
/// explicit TLS intent: the connection uses TLS on every port, not only
/// port 443, so the configured options are never silently dropped in favor
/// of plaintext.
///
/// With `Tcp`, `open` returns `InvalidOptions` before starting Gun, even
/// for an empty `tls.options()`. Use `Auto` or `Tls` with TLS options.
pub fn with_tls_options(
  options: ConnectOptions,
  tls_options tls_options: tls.TlsOptions,
) -> ConnectOptions {
  ConnectOptions(..options, tls_options: Some(tls_options))
}

/// Inspect configured transport for deterministic tests.
@internal
pub fn transport(options: ConnectOptions) -> Transport {
  options.transport
}

/// Inspect explicitly configured protocol ordering, if any.
@internal
pub fn protocols(options: ConnectOptions) -> Option(List(Protocol)) {
  options.protocols
}

/// Inspect retry count.
@internal
pub fn retry(options: ConnectOptions) -> RetryCount {
  options.retry
}

/// Inspect connect timeout duration.
@internal
pub fn connect_timeout(options: ConnectOptions) -> Timeout {
  options.connect_timeout
}

/// Inspect explicitly configured TLS options, if any.
@internal
pub fn tls_options(options: ConnectOptions) -> Option(tls.TlsOptions) {
  options.tls_options
}

/// Open a Gun connection to `host:port`.
///
/// Accepts DNS names, IPv4 text, and IPv6 text with or without brackets.
/// IP literals are passed to Gun as address tuples so IPv6 HTTP authorities
/// have brackets. DNS lookup keeps the supplied name, including a final root
/// dot. Derived TLS SNI omits that dot; explicit SNI settings are unchanged.
/// TLS certificate identity checks remain enabled for DNS names and IPs.
///
/// Returns immediately with a `Connection` handle; the underlying TCP/TLS
/// handshake completes asynchronously. Call `await_up` before sending any
/// request or WebSocket upgrade.
///
/// The calling process is the connection owner. Gun monitors it and stops
/// the connection when it exits, even if another process holds the handle.
/// Passing the handle does not transfer ownership; Gluegun has no owner
/// transfer API. Open long-lived connections in a long-lived process.
///
/// Gun sends connection lifecycle messages, including `gun_up` and
/// `gun_down`, only to the owner. Stream replies go to the request caller
/// or a configured reply receiver; this does not change the owner.
///
/// Errors:
/// - `InvalidOptions` — the port is outside 1 through 65535, TLS options are
///   configured with `Tcp`, the protocol or TLS version list is empty, or Gun
///   rejected the options.
/// - `ErlangError` — Gun could not spawn the connection process.
pub fn open(
  options: ConnectOptions,
  host host: String,
  port port: Int,
) -> Result(Connection, error.GluegunError) {
  use <- bool.guard(
    when: options.transport == Tcp && option.is_some(options.tls_options),
    return: Error(error.InvalidOptions(
      "TLS options require Auto or Tls transport",
    )),
  )
  case valid_destination_port(port) {
    True -> ffi_open(host, port, options_to_ffi(options))
    False -> Error(error.InvalidOptions("port must be between 1 and 65535"))
  }
}

/// Check whether a destination port is in the valid TCP/UDP port range.
@internal
pub fn valid_destination_port(port: Int) -> Bool {
  port >= 1 && port <= 65_535
}

/// Start one monotonic timeout budget. `None` represents an unlimited wait.
@internal
pub fn deadline(timeout: Timeout) -> Option(Int) {
  case timeout {
    Infinity -> None
    Milliseconds(value) -> Some(monotonic_milliseconds() + value)
  }
}

/// Calculate the remaining budget without restarting its deadline.
@internal
pub fn remaining(deadline: Option(Int)) -> Timeout {
  case deadline {
    None -> Infinity
    Some(end) -> {
      let left = end - monotonic_milliseconds()
      Milliseconds(case left > 0 {
        True -> left
        False -> 0
      })
    }
  }
}

/// Check the budget before receiving, even when messages are already queued.
@internal
pub fn expired(deadline: Option(Int)) -> Bool {
  case deadline {
    None -> False
    Some(end) -> monotonic_milliseconds() >= end
  }
}

@external(erlang, "gluegun_ffi", "monotonic_milliseconds")
fn monotonic_milliseconds() -> Int

/// Wait until a Gun connection is up and return the negotiated protocol.
///
/// Call after `open` and before any request, WebSocket upgrade, or close.
/// Blocks the caller process until Gun reports readiness or `timeout` elapses.
/// Consumes this connection's queued `gun_up` and `gun_down` lifecycle events.
/// The latest queued event determines readiness: an up followed by a down
/// does not report ready. A latest up can succeed with a zero timeout.
/// Down events during the wait do not restart the timeout budget.
/// The initial queued-mail scan and scheduler delays can add elapsed time.
///
/// Readiness reflects received events, not a guarantee that the socket will
/// remain open. Call from the receiving process. Do not combine this blocking
/// helper with an actor receive loop that needs the same lifecycle events.
///
/// Call from the process that opened the connection. Gun sends `gun_up`
/// only to that owner. A different process cannot receive readiness through
/// this function: it can return `Timeout` while the connection stays alive,
/// or `ConnectionDown` if the connection process exits during the wait.
///
/// Errors:
/// - `Timeout` — Gun did not report ready within `timeout`.
/// - `ConnectionDown` / `ConnectionError` — handshake failed.
/// - `DecodeError` — Gun returned an unrecognized protocol atom.
pub fn await_up(
  connection: Connection,
  timeout: Timeout,
) -> Result(Protocol, error.GluegunError) {
  ffi_await_up(connection, timeout)
}

/// Stop a Gun connection through its supervisor.
///
/// Gun's supervisor waits for process exit, with a supervisor shutdown
/// timeout before forced termination. This is not a graceful HTTP drain.
/// It does not flush the caller's mailbox. Use `terminate` for a stalled
/// connection or deadline cleanup.
pub fn close(connection: Connection) -> Result(Nil, error.GluegunError) {
  ffi_close(connection)
}

/// Request graceful shutdown of a Gun connection.
///
/// Sends an asynchronous cast. Gun can finish active streams before it
/// exits; this call does not wait for exit and cannot interrupt blocked setup.
pub fn shutdown(connection: Connection) -> Result(Nil, error.GluegunError) {
  ffi_shutdown(connection)
}

/// Stop the connection, wait for process exit, then flush its Gun messages.
///
/// Use on deadline expiry, including during DNS, connect, or TLS setup.
/// Attempts supervisor shutdown for up to 100 milliseconds, then uses a kill
/// signal if the stop fails or exceeds that allowance. The allowance is
/// separate from the operation's deadline; waiting for exit and mailbox
/// cleanup can add time. This is not a graceful HTTP drain.
/// Call from the process that receives the connection's messages. On return,
/// the Gun process cannot send more messages and its queued messages are gone.
/// This does not drain other receiving processes or third-party forwarders.
/// It discards all streams on this connection, not only one stream.
///
/// The flush also removes queued Erlang `DOWN` messages for this connection
/// from the caller's mailbox, for every monitor reference, including monitors
/// created by application code. Do not wait for those notifications after
/// this call; they are not preserved for separate lifecycle handling.
pub fn terminate(connection: Connection) -> Result(Nil, error.GluegunError) {
  ffi_terminate(connection)
}

/// Convert connection options to the typed shape the Erlang FFI expects.
@internal
pub fn options_to_ffi(options: ConnectOptions) -> List(ConnectOption) {
  let protocol_options = case options.protocols {
    Some(protocols) -> [ProtocolsOption(protocols)]
    None -> []
  }

  let tls_options = case options.transport, options.tls_options {
    Auto, Some(tls_options) | Tls, Some(tls_options) -> [
      TlsOption(tls.to_ffi(tls_options)),
    ]
    Auto, None | Tcp, None | Tcp, Some(_) | Tls, None -> []
  }

  let family_options = case options.address_family {
    Some(family) -> [AddressFamilyOption(family)]
    None -> []
  }
  let lookup_options = case options.domain_lookup_timeout {
    Some(timeout) -> [DomainLookupTimeoutOption(timeout)]
    None -> []
  }
  let handshake_options = case options.tls_handshake_timeout {
    Some(timeout) -> [TlsHandshakeTimeoutOption(timeout)]
    None -> []
  }
  let websocket_options = case options.websocket_keepalive {
    Some(interval) -> [WebsocketKeepaliveOption(interval)]
    None -> []
  }

  list.flatten([
    [
      TransportOption(options.transport),
      RetryOption(options.retry),
      ConnectTimeoutOption(options.connect_timeout),
    ],
    protocol_options,
    tls_options,
    family_options,
    lookup_options,
    handshake_options,
    websocket_options,
  ])
}

@external(erlang, "gluegun_ffi", "open")
fn ffi_open(
  host: String,
  port: Int,
  options: List(ConnectOption),
) -> Result(Connection, error.GluegunError)

@external(erlang, "gluegun_ffi", "await_up")
fn ffi_await_up(
  connection: Connection,
  timeout: Timeout,
) -> Result(Protocol, error.GluegunError)

@external(erlang, "gluegun_ffi", "close")
fn ffi_close(connection: Connection) -> Result(Nil, error.GluegunError)

@external(erlang, "gluegun_ffi", "shutdown")
fn ffi_shutdown(connection: Connection) -> Result(Nil, error.GluegunError)

@external(erlang, "gluegun_ffi", "terminate")
fn ffi_terminate(connection: Connection) -> Result(Nil, error.GluegunError)
