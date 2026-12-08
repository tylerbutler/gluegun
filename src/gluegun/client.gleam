//// High-level HTTP helpers for existing Gun connections.
////
//// These helpers collect a full HTTP/1.1 or HTTP/2 response — status,
//// headers, body, trailers, and any informational `1xx` responses — into a
//// `response.Response(BitArray)`. Its `response` field is a standard
//// `gleam/http/response.Response(BitArray)`. The body is held fully in memory;
//// use the lower-level `gluegun/request` and `gluegun/message` APIs for
//// streaming or very large responses.
////
//// Valid HTTP/2 pushes are cancelled and drained while collection continues
//// under the original deadline. Upgrades and WebSockets are rejected with
//// `InvalidMessage`; malformed pushes return `DecodeError`. Use the lower-level
//// `gluegun/message` API to accept pushes or handle other protocol flows.
////
//// If collection fails, these helpers attempt to cancel the failed stream
//// and drain its queued messages, then return the original error. They also
//// cancel and drain each promised stream found during collection or queued
//// at completion, without cancelling a successful parent response.
//// They keep other streams and the connection open. Cancellation is asynchronous:
//// messages in transit can arrive after the drain. For strict mailbox
//// isolation, use the low-level API in a separate receiving process.
////
//// Blocking helpers consume queued `gun_up` and `gun_down` events for this
//// connection before dispatch and after completion, including failures.
//// Each drain covers mail queued when it starts, so new lifecycle deliveries
//// cannot keep the helper in the drain. Later events can remain queued.
//// They preserve stream messages and unrelated mail. Use an actor receive
//// loop instead when you need to observe connection lifecycle events.
//// These helpers do not drain the owner's mailbox while it is idle.

import gleam/bit_array
import gleam/http
import gleam/http/response as http_response
import gleam/list
import gleam/option.{type Option}
import gleam/result
import gleam/string
import gluegun/connection.{type Connection, type Timeout}
import gluegun/error
import gluegun/fin
import gluegun/message.{type Message}
import gluegun/request as low_request
import gluegun/response.{type Informational, type Response}

/// A connection-bound request: method, path, headers, body, and total timeout.
///
/// The connection supplied to `send` determines the scheme, host, and port.
/// Supply a request target such as `/items?page=2`, not a full URL. Gluegun
/// sends the path and query as supplied; it does not percent-encode them.
/// The body must contain whole bytes and need not be UTF-8.
///
/// This custom type avoids duplicating the connection's destination fields.
/// It does not accept or convert standard `gleam/http/request.Request` values.
pub opaque type Request {
  Request(
    method: http.Method,
    path: String,
    headers: List(low_request.Header),
    body: BitArray,
    timeout: Timeout,
  )
}

/// Inspectable request fields for deterministic tests.
@internal
pub type RequestFields {
  RequestFields(
    method: http.Method,
    path: String,
    headers: List(low_request.Header),
    body: BitArray,
    timeout: Timeout,
  )
}

type Collection {
  AwaitingResponse(informational: List(Informational))
  Collecting(
    status: Int,
    headers: List(low_request.Header),
    chunks: List(BitArray),
    trailers: List(low_request.Header),
    informational: List(Informational),
  )
}

type Step {
  Continue(Collection)
  Done(Response(BitArray))
}

/// Start a new `Request` builder with the given method and path.
pub fn new(method: http.Method, path: String) -> Request {
  Request(
    method: method,
    path: path,
    headers: [],
    body: <<>>,
    timeout: connection.default_timeout(),
  )
}

/// Append a single request header, preserving duplicates.
///
/// The name and value are kept as supplied until dispatch validation.
pub fn add_header(
  request: Request,
  name name: String,
  value value: String,
) -> Request {
  Request(..request, headers: list.append(request.headers, [#(name, value)]))
}

/// Replace all request headers with this name, then append the supplied pair.
///
/// ASCII header names match case-insensitively. Other headers keep their
/// order, spelling, and values. The supplied name and value are kept unchanged
/// for dispatch validation; this builder does not validate headers.
pub fn set_header(
  request: Request,
  name name: String,
  value value: String,
) -> Request {
  let target = header_name_key(name)
  let headers =
    list.filter(request.headers, fn(header) {
      header_name_key(header.0) != target
    })
  Request(..request, headers: list.append(headers, [#(name, value)]))
}

fn header_name_key(name: String) -> String {
  // Only ASCII names can have equal byte and grapheme counts.
  case string.byte_size(name) == string.length(name) {
    True -> string.lowercase(name)
    False -> name
  }
}

/// Append a single request header, preserving duplicates.
///
/// Use `add_header` for append or `set_header` for replacement by name.
@deprecated("Use add_header to append or set_header to replace by name.")
pub fn with_header(
  request: Request,
  name name: String,
  value value: String,
) -> Request {
  add_header(request, name: name, value: value)
}

/// Append request headers.
pub fn add_headers(
  request: Request,
  headers headers: List(low_request.Header),
) -> Request {
  Request(..request, headers: list.append(request.headers, headers))
}

/// Replace request headers.
pub fn with_headers(
  request: Request,
  headers headers: List(low_request.Header),
) -> Request {
  Request(..request, headers: headers)
}

/// Replace the request body.
pub fn with_body(request: Request, body body: BitArray) -> Request {
  Request(..request, body: body)
}

/// Set the total request budget, including dispatch and all response messages.
///
/// Informational responses and body chunks do not restart the budget.
/// `Infinity` has no limit. Collection still keeps the complete body in memory.
/// An expired budget returns `Timeout` before dispatch. A later timeout cannot
/// undo a request that was already sent.
pub fn with_timeout(request: Request, timeout timeout: Timeout) -> Request {
  Request(..request, timeout: timeout)
}

/// Inspect a built `Request`. Intended for deterministic tests.
@internal
pub fn inspect_request(request: Request) -> RequestFields {
  RequestFields(
    method: request.method,
    path: request.path,
    headers: request.headers,
    body: request.body,
    timeout: request.timeout,
  )
}

/// Send a built `Request` on an open connection and collect the response.
pub fn send(
  request: Request,
  connection connection: Connection,
) -> Result(Response(BitArray), error.GluegunError) {
  send_raw(
    connection,
    request.method,
    request.path,
    request.headers,
    request.body,
    low_request.options(),
    request.timeout,
  )
}

/// Send an HTTP request on an open connection and collect its full response.
@internal
pub fn send_raw(
  connection: Connection,
  method: http.Method,
  path: String,
  headers: List(low_request.Header),
  body: BitArray,
  options: low_request.RequestOptions,
  timeout: Timeout,
) -> Result(Response(BitArray), error.GluegunError) {
  request_with(
    connection,
    method,
    path,
    headers,
    body,
    options,
    timeout,
    low_request.request,
    await_client_message,
  )
}

/// Send GET on an open connection and collect the full response.
pub fn get(
  connection: Connection,
  path path: String,
  headers headers: List(low_request.Header),
  timeout timeout: Timeout,
) -> Result(Response(BitArray), error.GluegunError) {
  new(http.Get, path)
  |> add_headers(headers: headers)
  |> with_timeout(timeout: timeout)
  |> send(connection: connection)
}

/// Send POST on an open connection and collect the full response.
pub fn post(
  connection: Connection,
  path path: String,
  headers headers: List(low_request.Header),
  body body: BitArray,
  timeout timeout: Timeout,
) -> Result(Response(BitArray), error.GluegunError) {
  new(http.Post, path)
  |> add_headers(headers: headers)
  |> with_body(body: body)
  |> with_timeout(timeout: timeout)
  |> send(connection: connection)
}

/// Send PUT on an open connection and collect the full response.
pub fn put(
  connection: Connection,
  path path: String,
  headers headers: List(low_request.Header),
  body body: BitArray,
  timeout timeout: Timeout,
) -> Result(Response(BitArray), error.GluegunError) {
  new(http.Put, path)
  |> add_headers(headers: headers)
  |> with_body(body: body)
  |> with_timeout(timeout: timeout)
  |> send(connection: connection)
}

/// Send PATCH on an open connection and collect the full response.
pub fn patch(
  connection: Connection,
  path path: String,
  headers headers: List(low_request.Header),
  body body: BitArray,
  timeout timeout: Timeout,
) -> Result(Response(BitArray), error.GluegunError) {
  new(http.Patch, path)
  |> add_headers(headers: headers)
  |> with_body(body: body)
  |> with_timeout(timeout: timeout)
  |> send(connection: connection)
}

/// Send DELETE on an open connection and collect the full response.
pub fn delete(
  connection: Connection,
  path path: String,
  headers headers: List(low_request.Header),
  timeout timeout: Timeout,
) -> Result(Response(BitArray), error.GluegunError) {
  new(http.Delete, path)
  |> add_headers(headers: headers)
  |> with_timeout(timeout: timeout)
  |> send(connection: connection)
}

/// Send HEAD on an open connection and collect the full response.
pub fn head(
  connection: Connection,
  path path: String,
  headers headers: List(low_request.Header),
  timeout timeout: Timeout,
) -> Result(Response(BitArray), error.GluegunError) {
  new(http.Head, path)
  |> add_headers(headers: headers)
  |> with_timeout(timeout: timeout)
  |> send(connection: connection)
}

/// Send OPTIONS on an open connection and collect the full response.
pub fn options(
  connection: Connection,
  path path: String,
  headers headers: List(low_request.Header),
  timeout timeout: Timeout,
) -> Result(Response(BitArray), error.GluegunError) {
  new(http.Options, path)
  |> add_headers(headers: headers)
  |> with_timeout(timeout: timeout)
  |> send(connection: connection)
}

@internal
pub fn collect_messages(
  messages: List(Result(Message, error.GluegunError)),
) -> Result(Response(BitArray), error.GluegunError) {
  collect_message_results(messages, AwaitingResponse([]))
}

@internal
pub fn get_with(
  connection: Connection,
  path: String,
  headers: List(low_request.Header),
  timeout: Timeout,
  request_fn: fn(
    Connection,
    http.Method,
    String,
    List(low_request.Header),
    BitArray,
    low_request.RequestOptions,
  ) -> Result(low_request.Stream, error.GluegunError),
  await_fn: fn(Connection, low_request.Stream, Timeout) ->
    Result(Message, error.GluegunError),
) -> Result(Response(BitArray), error.GluegunError) {
  request_with(
    connection,
    http.Get,
    path,
    headers,
    <<>>,
    low_request.options(),
    timeout,
    request_fn,
    await_fn,
  )
}

@internal
pub fn request_with(
  connection: Connection,
  method: http.Method,
  path: String,
  headers: List(low_request.Header),
  body: BitArray,
  options: low_request.RequestOptions,
  timeout: Timeout,
  request_fn: fn(
    Connection,
    http.Method,
    String,
    List(low_request.Header),
    BitArray,
    low_request.RequestOptions,
  ) -> Result(low_request.Stream, error.GluegunError),
  await_fn: fn(Connection, low_request.Stream, Timeout) ->
    Result(Message, error.GluegunError),
) -> Result(Response(BitArray), error.GluegunError) {
  let deadline = connection.deadline(timeout)
  drain_lifecycle(connection)
  let outcome = {
    use _ <- result.try(case connection.expired(deadline) {
      True -> Error(error.Timeout)
      False -> Ok(Nil)
    })
    use stream <- result.try(request_fn(
      connection,
      method,
      path,
      headers,
      body,
      options,
    ))
    case
      collect_stream_with(
        connection,
        stream,
        AwaitingResponse([]),
        deadline,
        await_fn,
      )
    {
      Ok(response) -> {
        let _ = cleanup_promises(connection, stream)
        Ok(response)
      }
      Error(reason) -> {
        let _ = cleanup_stream(connection, stream)
        Error(reason)
      }
    }
  }
  drain_lifecycle(connection)
  outcome
}

@external(erlang, "gluegun_ffi", "drain_lifecycle")
fn drain_lifecycle(connection: Connection) -> Nil

@external(erlang, "gluegun_ffi", "cleanup_stream")
fn cleanup_stream(
  connection: Connection,
  stream: low_request.Stream,
) -> Result(Nil, error.GluegunError)

@external(erlang, "gluegun_ffi", "cleanup_promises")
fn cleanup_promises(
  connection: Connection,
  stream: low_request.Stream,
) -> Result(Nil, error.GluegunError)

@external(erlang, "gluegun_ffi", "client_await")
fn await_client_message(
  connection: Connection,
  stream: low_request.Stream,
  timeout: Timeout,
) -> Result(Message, error.GluegunError)

fn collect_stream_with(
  connection: Connection,
  stream: low_request.Stream,
  collection: Collection,
  deadline: Option(Int),
  await_fn: fn(Connection, low_request.Stream, Timeout) ->
    Result(Message, error.GluegunError),
) -> Result(Response(BitArray), error.GluegunError) {
  use _ <- result.try(case connection.expired(deadline) {
    True -> Error(error.Timeout)
    False -> Ok(Nil)
  })
  let timeout = connection.remaining(deadline)
  use awaited <- result.try(await_fn(connection, stream, timeout))
  case awaited {
    message.Push(promised, _, _, _) -> {
      let _ = cleanup_stream(connection, promised)
      Nil
    }
    message.Inform(_, _)
    | message.Response(_, _, _)
    | message.Data(_, _)
    | message.Trailers(_)
    | message.Upgrade(_, _)
    | message.WebSocket(_) -> Nil
  }
  use next <- result.try(step(collection, awaited))
  case next {
    Done(response) -> Ok(response)
    Continue(collection) ->
      collect_stream_with(connection, stream, collection, deadline, await_fn)
  }
}

fn collect_message_results(
  messages: List(Result(Message, error.GluegunError)),
  collection: Collection,
) -> Result(Response(BitArray), error.GluegunError) {
  case messages {
    [] -> finalize_end(collection)
    [message_result, ..rest] -> {
      use awaited <- result.try(message_result)
      use next <- result.try(step(collection, awaited))
      case next {
        Done(response) -> Ok(response)
        Continue(collection) -> collect_message_results(rest, collection)
      }
    }
  }
}

fn step(
  collection: Collection,
  message: Message,
) -> Result(Step, error.GluegunError) {
  case collection {
    AwaitingResponse(informational) -> handle_awaiting(informational, message)
    Collecting(status, headers, chunks, trailers, informational) ->
      handle_collecting(
        status,
        headers,
        chunks,
        trailers,
        informational,
        message,
      )
  }
}

fn handle_awaiting(
  informational: List(Informational),
  message: Message,
) -> Result(Step, error.GluegunError) {
  case message {
    message.Inform(status, headers) ->
      Ok(
        Continue(
          AwaitingResponse(
            list.append(informational, [
              http_response.Response(
                status: status,
                headers: headers,
                body: Nil,
              ),
            ]),
          ),
        ),
      )
    message.Response(fin, status, headers) ->
      case fin {
        fin.Fin ->
          Ok(Done(build_response(status, headers, [], [], informational)))
        fin.NoFin ->
          Ok(Continue(Collecting(status, headers, [], [], informational)))
      }
    message.Data(_, _) -> invalid("HTTP helper received body before response")
    message.Trailers(_) ->
      invalid("HTTP helper received trailers before response")
    message.Push(_, _, _, _) -> Ok(Continue(AwaitingResponse(informational)))
    message.Upgrade(_, _) -> invalid("HTTP helper received upgrade message")
    message.WebSocket(_) -> invalid("HTTP helper received websocket message")
  }
}

fn handle_collecting(
  status: Int,
  headers: List(low_request.Header),
  chunks: List(BitArray),
  trailers: List(low_request.Header),
  informational: List(Informational),
  message: Message,
) -> Result(Step, error.GluegunError) {
  case message {
    message.Inform(_, _) ->
      invalid(
        "HTTP helper received informational response after final response",
      )
    message.Response(_, _, _) ->
      invalid("HTTP helper received duplicate response")
    message.Data(fin, data) -> {
      let chunks = [data, ..chunks]
      case fin {
        fin.Fin ->
          Ok(
            Done(build_response(
              status,
              headers,
              chunks,
              trailers,
              informational,
            )),
          )
        fin.NoFin ->
          Ok(
            Continue(Collecting(
              status,
              headers,
              chunks,
              trailers,
              informational,
            )),
          )
      }
    }
    message.Trailers(trailer_headers) ->
      Ok(
        Done(build_response(
          status,
          headers,
          chunks,
          list.append(trailers, trailer_headers),
          informational,
        )),
      )
    message.Push(_, _, _, _) ->
      Ok(Continue(Collecting(status, headers, chunks, trailers, informational)))
    message.Upgrade(_, _) -> invalid("HTTP helper received upgrade message")
    message.WebSocket(_) -> invalid("HTTP helper received websocket message")
  }
}

fn finalize_end(
  collection: Collection,
) -> Result(Response(BitArray), error.GluegunError) {
  case collection {
    AwaitingResponse(_) -> invalid("HTTP helper stream ended before response")
    Collecting(_, _, _, _, _) ->
      invalid("HTTP helper stream ended before final message")
  }
}

fn build_response(
  status: Int,
  headers: List(low_request.Header),
  chunks: List(BitArray),
  trailers: List(low_request.Header),
  informational: List(Informational),
) -> Response(BitArray) {
  response.new(
    status: status,
    headers: headers,
    body: bit_array.concat(list.reverse(chunks)),
    trailers: trailers,
  )
  |> response.with_informational(informational: informational)
}

fn invalid(message: String) -> Result(a, error.GluegunError) {
  Error(error.InvalidMessage(message))
}
