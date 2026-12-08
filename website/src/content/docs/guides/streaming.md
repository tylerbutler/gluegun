---
title: Streaming
description: Send chunked request bodies and read asynchronous response messages.
---

The `client` functions wait for a complete response. Streaming removes that
wait in both directions. Use `gluegun/request` to send a request body in
chunks, and use `gluegun/message` to read response chunks as they arrive.
This guide starts with an upload, then follows the response messages, and
ends with the controls that keep a long stream inside your memory and time
limits.

## Upload a chunked body and collect the response

For an upload, start with `request.start_stream`, send zero or more chunks
with `fin.NoFin`, and complete the body with `fin.Fin`.

```gleam
import gleam/http
import gluegun/connection
import gluegun/error
import gluegun/fin
import gluegun/message
import gluegun/request
import gleam/result

pub fn upload_chunks(conn) {
  use timeout <- result.try(connection.milliseconds(5000))

  use stream <- result.try(
    request.start_stream(
      conn,
      http.Post,
      "/upload",
      [#("content-type", "text/plain")],
      request.options(),
    ),
  )

  use _ <- result.try(request.data(conn, stream, fin.NoFin, <<"first ":utf8>>))
  use _ <- result.try(request.data(conn, stream, fin.Fin, <<"last":utf8>>))

  use response <- result.try(await_final_response(conn, stream, timeout))

  case response {
    message.Response(fin.NoFin, _status, _headers) ->
      message.await_body(conn, stream, timeout)
    message.Response(fin.Fin, _status, _headers) -> Ok(<<>>)
    _ -> Error(error.InvalidMessage("expected a final response message"))
  }
}

fn await_final_response(conn, stream, timeout) {
  case message.await(conn, stream, timeout) {
    Ok(message.Inform(_status, _headers)) ->
      await_final_response(conn, stream, timeout)
    other -> other
  }
}
```

## Message sequence

For a normal HTTP response, Gun sends zero or more
`message.Inform(status, headers)` messages for 1xx informational responses.
Then it sends exactly one `message.Response(fin, status, headers)` with the
final status and headers. The response follows one of three sequences:

| Response | Message sequence after any `Inform` messages |
|---|---|
| Headers only | `Response(fin.Fin, status, headers)` |
| Body without trailers | `Response(fin.NoFin, status, headers)`, zero or more `Data(fin.NoFin, bytes)`, then `Data(fin.Fin, bytes)` |
| Response with trailers | `Response(fin.NoFin, status, headers)`, zero or more `Data(fin.NoFin, bytes)`, then `Trailers(headers)` |

These are `gluegun/message` variants. Stop receiving for that response at
`Response(fin.Fin, ...)`, `Data(fin.Fin, ...)`, or `Trailers(...)`.
Trailers end the response without a separate `Data(fin.Fin, ...)`.
Do not wait for trailers after `Fin`.

HTTP/2 server push comes as `message.Push(stream, …)`. It holds a new stream.
You can wait for that stream or cancel it. The high-level `client` functions
cancel valid pushes and continue collecting the parent under the original
deadline. They also cancel promises queued at successful completion without
cancelling the parent. Cancellation is asynchronous: an immediate drain does
not clean messages or promises that arrive later. Use the low-level loop to
accept pushed responses.

Protocol upgrade flows give `message.Upgrade(...)`. After a successful
WebSocket upgrade, frames come as `message.WebSocket(frame)`. The high-level
`client` functions still reject `Upgrade` and `WebSocket` with `InvalidMessage`,
and malformed pushes return `DecodeError`.

## Read response chunks

The upload example streams the request body but collects the response. To
process the response in chunks, replace `message.await_body` with a
`message.await` loop. Handle `message.Data` and `message.Trailers` as they
arrive instead of collecting the full body.

`message.await_body` collects all body chunks into one `BitArray` in memory. Call it only after you receive `message.Response(fin.NoFin, ...)` (for example, from a previous `message.await`). It stops at `Data(fin.Fin, ...)` or `Trailers(...)` and discards trailer headers. After `Response(fin.Fin, ...)`, the response is complete and there is no body to await. For very large responses, or responses without a known size, write your own loop with `message.await`. Then you can apply backpressure or send the body to a different location.

Its finite timeout is one budget for the full body, not a fresh timeout for
each chunk. At zero, it can read one queued body message or error; a non-final
chunk returns `Timeout` even if a final message is queued. `Infinity` has no
deadline. A timeout does not cancel the stream. Messages selected at expiry,
including terminal messages and errors, may already be consumed and cannot be
recovered. Cancel the stream or terminate the connection when abandoning it.
The budget does not limit the number of bytes collected.

## Stream control

When you read messages yourself, you also decide what happens to the stream:

- Use `request.cancel(conn, stream)` to cancel a request stream.
- Use `request.update_flow(conn, stream, increment)` to add data-message credit. The increment must be positive.
- Use `request.flush(conn)` to remove Gun messages queued at the time of the call. Cancellation can still produce late arrivals.
- Use `connection.terminate(conn)` for terminal cleanup: stop the process, wait for exit, and flush its Gun messages from this receiver.

## Finite response credit

Flow credit is how you slow a stream down. Set credit before you start the request:

```gleam
import gleam/http
use options <- result.try(
  request.options() |> request.with_initial_flow(credit: 1),
)
use stream <- result.try(
  request.request(conn, http.Get, path, [], <<>>, options),
)
```

Both `request.request` and `request.start_stream` pass this option to Gun. Credit must be positive. Without a setting, Gun keeps its unlimited default. Adding credit after an unlimited start cannot establish backpressure.

Use finite credit with your `message.await` loop. `message.await_body` and the high-level `client` collectors do not replenish credit and can time out after they consume it.

With Gun's default data handler, credit counts `message.Data` messages, not bytes. Headers do not consume credit. You can inspect status and `Content-Length` before you retain body data, although the first body message can already be in your mailbox. Reject non-success statuses and an oversized length, then cancel and terminate the connection.

For an accepted response, count `bit_array.byte_size(data)` for each `message.Data` before you retain, print, or write it. Reject a chunk when its size exceeds the remaining byte allowance. This check must include the final `fin.Fin` chunk. It also applies to chunked and close-delimited responses, which do not need a `Content-Length`. After processing each non-final chunk, call `request.update_flow(conn, stream, 1)`.

Flow credit cannot impose a strict allocation cap:

- Gun can split a large HTTP chunk over socket reads, or combine small HTTP chunks into a data message. HTTP chunk boundaries do not define message size.
- Gun can parse several HTTP/2 frames from a socket read before it stops stream-window updates. Data already inside the HTTP/2 window can still arrive.
- OTP and the operating system hold socket buffers. Gun also holds parser state and buffered bytes. Gluegun does not set a maximum size for these allocations or for one `BitArray`.

You must enforce the byte limit and handle any archive processing in your
application. For the test evidence behind these limits, see the
[streaming guide validation notes](https://github.com/tylerbutler/gluegun/blob/main/website/README.md#streaming-guide-validation).

## Connection setup time limits

Response flow control does not limit connection setup time. Set separate
timeouts for DNS lookup, socket connection, and the TLS handshake:

```gleam
use stage_timeout <- result.try(connection.milliseconds(1000))
use retries <- result.try(connection.retry_count(0))

let connect_options =
  connection.options()
  |> connection.with_transport(connection.Tls)
  |> connection.with_address_family(connection.Ipv6)
  |> connection.with_retry(retries)
  |> connection.with_domain_lookup_timeout(stage_timeout)
  |> connection.with_connect_timeout(stage_timeout)
  |> connection.with_tls_handshake_timeout(stage_timeout)
```

The example selects IPv6. Choose `Ipv4` or `Ipv6` to match your application's
network requirements. Gun uses that family for DNS lookup and TCP connection,
including the TCP socket below TLS, and does not switch families on failure.
Keep the DNS hostname as `open`'s host to preserve hostname verification and
SNI. These controls do not disable peer verification or system CA roots.

Gun 2.1 and 2.2 split setup into three stages on OTP 27:

| Setting | Coverage per attempt | Default |
|---|---|---|
| `with_domain_lookup_timeout` | Gun's OTP address lookup timer | Unlimited |
| `with_connect_timeout` | Socket connection across addresses returned by lookup | 5000 ms in Gluegun |
| `with_tls_handshake_timeout` | TLS handshake after TCP connection | Unlimited |

`connect_timeout` does not cover DNS or TLS. Resolver behavior depends on OTP and the host resolver configuration; stage timers do not replace the caller's total deadline. `retry_count(0)` disables retries. The default is zero retries; Gun uses a separate five-second retry delay. `with_retry` accepts a `RetryCount`, not a timeout or retry duration.

## Total deadline and cleanup

Before `open`, record `deadline = monotonic_now_ms + budget_ms`. Before each `await_up` or `message.await`, compute `remaining = deadline - monotonic_now_ms`. If it is non-positive, stop. Otherwise pass `connection.milliseconds(remaining)`. Recompute after informational responses and each data chunk; a fresh full timeout for each receive would let a dribbling peer extend the operation.

Use Erlang's `erlang:monotonic_time(millisecond)` for the clock. Include time spent processing chunks in the budget and check the deadline before further credit. An `await` timeout only stops that receive; it does not stop Gun. On expiry or rejection, cancel the stream if one exists, then call `connection.terminate` even if cancellation fails. Report cleanup errors as well as the original failure.

`terminate` can interrupt Gun during DNS lookup, socket connect, or TLS handshake.
It first attempts supervisor shutdown for up to 100 milliseconds, then sends a
kill signal if the stop fails or exceeds that allowance. The allowance is
separate from your operation's deadline; waiting for exit and mailbox cleanup
can add time. It waits for the process monitor's exit notification, then flushes
that connection's Gun messages. Call it from the process that receives the
messages, with no external forwarder still sending them. Other receiving
processes must drain their own mailboxes. `request.flush` alone only clears the
current queue.

The buildable [`examples/streaming_download`](https://github.com/tylerbutler/gluegun/tree/main/examples/streaming_download) demonstrates finite credit, header checks, actual-byte checks, stage timeouts, a monotonic total deadline, and terminal cleanup.

See the [request reference](/reference/gluegun-request/) and [message reference](/reference/gluegun-message/) for the full streaming API.
