---
title: gluegun/client
description: High-level HTTP helpers for existing Gun connections.
---

High-level HTTP helpers for existing Gun connections.

 These helpers collect a full HTTP/1.1 or HTTP/2 response — status,
 headers, body, trailers, and any informational `1xx` responses — into a
 `response.Response(BitArray)`. Its `response` field is a standard
 `gleam/http/response.Response(BitArray)`. The body is held fully in memory;
 use the lower-level `gluegun/request` and `gluegun/message` APIs for
 streaming or very large responses.

 Valid HTTP/2 pushes are cancelled and drained while collection continues
 under the original deadline. Upgrades and WebSockets are rejected with
 `InvalidMessage`; malformed pushes return `DecodeError`. Use the lower-level
 `gluegun/message` API to accept pushes or handle other protocol flows.

 If collection fails, these helpers attempt to cancel the failed stream
 and drain its queued messages, then return the original error. They also
 cancel and drain each promised stream found during collection or queued
 at completion, without cancelling a successful parent response.
 They keep other streams and the connection open. Cancellation is asynchronous:
 messages in transit can arrive after the drain. For strict mailbox
 isolation, use the low-level API in a separate receiving process.

 Blocking helpers consume queued `gun_up` and `gun_down` events for this
 connection before dispatch and after completion, including failures.
 Each drain covers mail queued when it starts, so new lifecycle deliveries
 cannot keep the helper in the drain. Later events can remain queued.
 They preserve stream messages and unrelated mail. Use an actor receive
 loop instead when you need to observe connection lifecycle events.
 These helpers do not drain the owner's mailbox while it is idle.

## Types

### `Request`

A connection-bound request: method, path, headers, body, and total timeout.

 The connection supplied to `send` determines the scheme, host, and port.
 Supply a request target such as `/items?page=2`, not a full URL. Gluegun
 sends the path and query as supplied; it does not percent-encode them.
 The body must contain whole bytes and need not be UTF-8.

 This custom type avoids duplicating the connection's destination fields.
 It does not accept or convert standard `gleam/http/request.Request` values.

```gleam
pub type Request
```

## Functions

### `add_header`

Append a single request header, preserving duplicates.

 The name and value are kept as supplied until dispatch validation.

```gleam
pub fn add_header(
  Request,
  name: String,
  value: String
) -> Request
```

### `add_headers`

Append request headers.

```gleam
pub fn add_headers(
  Request,
  headers: List(#(String, String))
) -> Request
```

### `delete`

Send DELETE on an open connection and collect the full response.

```gleam
pub fn delete(
  connection.Connection,
  path: String,
  headers: List(#(String, String)),
  timeout: connection.Timeout
) -> Result(response.Response(BitArray), error.GluegunError)
```

### `get`

Send GET on an open connection and collect the full response.

```gleam
pub fn get(
  connection.Connection,
  path: String,
  headers: List(#(String, String)),
  timeout: connection.Timeout
) -> Result(response.Response(BitArray), error.GluegunError)
```

### `head`

Send HEAD on an open connection and collect the full response.

```gleam
pub fn head(
  connection.Connection,
  path: String,
  headers: List(#(String, String)),
  timeout: connection.Timeout
) -> Result(response.Response(BitArray), error.GluegunError)
```

### `new`

Start a new `Request` builder with the given method and path.

```gleam
pub fn new(
  http.Method,
  String
) -> Request
```

### `options`

Send OPTIONS on an open connection and collect the full response.

```gleam
pub fn options(
  connection.Connection,
  path: String,
  headers: List(#(String, String)),
  timeout: connection.Timeout
) -> Result(response.Response(BitArray), error.GluegunError)
```

### `patch`

Send PATCH on an open connection and collect the full response.

```gleam
pub fn patch(
  connection.Connection,
  path: String,
  headers: List(#(String, String)),
  body: BitArray,
  timeout: connection.Timeout
) -> Result(response.Response(BitArray), error.GluegunError)
```

### `post`

Send POST on an open connection and collect the full response.

```gleam
pub fn post(
  connection.Connection,
  path: String,
  headers: List(#(String, String)),
  body: BitArray,
  timeout: connection.Timeout
) -> Result(response.Response(BitArray), error.GluegunError)
```

### `put`

Send PUT on an open connection and collect the full response.

```gleam
pub fn put(
  connection.Connection,
  path: String,
  headers: List(#(String, String)),
  body: BitArray,
  timeout: connection.Timeout
) -> Result(response.Response(BitArray), error.GluegunError)
```

### `send`

Send a built `Request` on an open connection and collect the response.

```gleam
pub fn send(
  Request,
  connection: connection.Connection
) -> Result(response.Response(BitArray), error.GluegunError)
```

### `set_header`

Replace all request headers with this name, then append the supplied pair.

 ASCII header names match case-insensitively. Other headers keep their
 order, spelling, and values. The supplied name and value are kept unchanged
 for dispatch validation; this builder does not validate headers.

```gleam
pub fn set_header(
  Request,
  name: String,
  value: String
) -> Request
```

### `with_body`

Replace the request body.

```gleam
pub fn with_body(
  Request,
  body: BitArray
) -> Request
```

### `with_header`

Append a single request header, preserving duplicates.

 Use `add_header` for append or `set_header` for replacement by name.

:::caution[Deprecated]
Use add_header to append or set_header to replace by name.
:::

```gleam
pub fn with_header(
  Request,
  name: String,
  value: String
) -> Request
```

### `with_headers`

Replace request headers.

```gleam
pub fn with_headers(
  Request,
  headers: List(#(String, String))
) -> Request
```

### `with_timeout`

Set the total request budget, including dispatch and all response messages.

 Informational responses and body chunks do not restart the budget.
 `Infinity` has no limit. Collection still keeps the complete body in memory.
 An expired budget returns `Timeout` before dispatch. A later timeout cannot
 undo a request that was already sent.

```gleam
pub fn with_timeout(
  Request,
  timeout: connection.Timeout
) -> Request
```
