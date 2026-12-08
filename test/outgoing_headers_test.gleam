import gleam/http
import gleam/string
import gluegun/client
import gluegun/connection
import gluegun/error
import gluegun/request
import gluegun/websocket

// Each payload/entry-point combination is a separately selectable Unitest test.
// U+212A lowercases to ASCII "k": validating only after lowercase is unsafe.
pub fn client_add_header_rejects_kelvin_test() -> Nil {
  reject_client("\u{212A}", client.add_header)
}

pub fn client_set_header_rejects_kelvin_test() -> Nil {
  reject_client("\u{212A}", client.set_header)
}

pub fn client_add_header_rejects_embedded_kelvin_test() -> Nil {
  reject_client("X-\u{212A}ey", client.add_header)
}

pub fn client_set_header_rejects_embedded_kelvin_test() -> Nil {
  reject_client("X-\u{212A}ey", client.set_header)
}

pub fn client_add_header_rejects_accented_name_test() -> Nil {
  reject_client("X-\u{00C9}", client.add_header)
}

pub fn client_set_header_rejects_accented_name_test() -> Nil {
  reject_client("X-\u{00C9}", client.set_header)
}

pub fn client_add_header_rejects_long_s_test() -> Nil {
  reject_client("X-\u{017F}", client.add_header)
}

pub fn client_set_header_rejects_long_s_test() -> Nil {
  reject_client("X-\u{017F}", client.set_header)
}

pub fn client_set_header_does_not_match_existing_kelvin_to_ascii_test() -> Nil {
  preserve_invalid_client_header("\u{212A}", "k")
}

pub fn client_set_header_does_not_match_existing_embedded_kelvin_to_ascii_test() -> Nil {
  preserve_invalid_client_header("X-\u{212A}ey", "x-key")
}

pub fn client_set_header_does_not_match_existing_accented_name_to_ascii_test() -> Nil {
  preserve_invalid_client_header("X-\u{00C9}", "x-e")
}

pub fn client_set_header_does_not_match_existing_long_s_to_ascii_test() -> Nil {
  preserve_invalid_client_header("X-\u{017F}", "x-s")
}

fn reject_client(
  name: String,
  builder: fn(client.Request, String, String) -> client.Request,
) -> Nil {
  let built =
    client.new(http.Post, "/upload")
    |> client.add_header("X-Valid", "first")
    |> builder(name, " \tunchanged \u{212A}\u{00E9}\t ")
  let fields = client.inspect_request(built)
  let assert True =
    fields.headers
    == [
      #("X-Valid", "first"),
      #(name, " \tunchanged \u{212A}\u{00E9}\t "),
    ]
  assert_client_rejected(built)
}

fn preserve_invalid_client_header(name: String, ascii_name: String) -> Nil {
  let built =
    client.new(http.Get, "/")
    |> client.add_header(name, "original")
    |> client.set_header(ascii_name, "replacement")
  let fields = client.inspect_request(built)
  let assert True =
    fields.headers == [#(name, "original"), #(ascii_name, "replacement")]
  assert_client_rejected(built)
}

fn assert_client_rejected(built: client.Request) -> Nil {
  let actual = client.send(built, connection: current_connection())
  let cast = has_outgoing_cast()
  let expected = Error(error.InvalidOptions("Request(InvalidHeaderName)"))
  let assert #(True, _, _) = #(actual == expected, actual, expected)
  let assert False = cast
  Nil
}

pub fn request_per_call_rejects_kelvin_test() -> Nil {
  reject_request("\u{212A}", False)
}

pub fn request_later_header_rejects_kelvin_test() -> Nil {
  reject_request("\u{212A}", True)
}

pub fn start_stream_per_call_rejects_kelvin_test() -> Nil {
  reject_headers("\u{212A}", False)
}

pub fn start_stream_later_header_rejects_kelvin_test() -> Nil {
  reject_headers("\u{212A}", True)
}

pub fn websocket_upgrade_rejects_kelvin_test() -> Nil {
  reject_upgrade("\u{212A}")
}

pub fn request_per_call_rejects_embedded_kelvin_test() -> Nil {
  reject_request("X-\u{212A}ey", False)
}

pub fn request_later_header_rejects_embedded_kelvin_test() -> Nil {
  reject_request("X-\u{212A}ey", True)
}

pub fn start_stream_per_call_rejects_embedded_kelvin_test() -> Nil {
  reject_headers("X-\u{212A}ey", False)
}

pub fn start_stream_later_header_rejects_embedded_kelvin_test() -> Nil {
  reject_headers("X-\u{212A}ey", True)
}

pub fn websocket_upgrade_rejects_embedded_kelvin_test() -> Nil {
  reject_upgrade("X-\u{212A}ey")
}

pub fn request_per_call_rejects_accented_name_test() -> Nil {
  reject_request("X-\u{00C9}", False)
}

pub fn request_later_header_rejects_accented_name_test() -> Nil {
  reject_request("X-\u{00C9}", True)
}

pub fn start_stream_per_call_rejects_accented_name_test() -> Nil {
  reject_headers("X-\u{00C9}", False)
}

pub fn start_stream_later_header_rejects_accented_name_test() -> Nil {
  reject_headers("X-\u{00C9}", True)
}

pub fn websocket_upgrade_rejects_accented_name_test() -> Nil {
  reject_upgrade("X-\u{00C9}")
}

pub fn request_per_call_rejects_long_s_test() -> Nil {
  reject_request("X-\u{017F}", False)
}

pub fn request_later_header_rejects_long_s_test() -> Nil {
  reject_request("X-\u{017F}", True)
}

pub fn start_stream_per_call_rejects_long_s_test() -> Nil {
  reject_headers("X-\u{017F}", False)
}

pub fn start_stream_later_header_rejects_long_s_test() -> Nil {
  reject_headers("X-\u{017F}", True)
}

pub fn websocket_upgrade_rejects_long_s_test() -> Nil {
  reject_upgrade("X-\u{017F}")
}

fn reject_request(name: String, later_entry: Bool) -> Nil {
  let #(headers, options) = rejection_headers(name, later_entry)
  request.request(
    current_connection(),
    http.Post,
    "/upload",
    headers,
    <<"body":utf8>>,
    options,
  )
  |> assert_rejected
}

fn reject_headers(name: String, later_entry: Bool) -> Nil {
  let #(headers, options) = rejection_headers(name, later_entry)
  request.start_stream(
    current_connection(),
    http.Post,
    "/upload",
    headers,
    options,
  )
  |> assert_rejected
}

fn reject_upgrade(name: String) -> Nil {
  websocket.upgrade(
    current_connection(),
    connection.Http1,
    "/ws",
    [
      #("X-Valid", "first"),
      #(name, "unchanged"),
    ],
    websocket.upgrade_options(),
  )
  |> assert_rejected
}

fn rejection_headers(
  name: String,
  later_entry: Bool,
) -> #(List(request.Header), request.RequestOptions) {
  case later_entry {
    False -> #([#("X-Valid", "first"), #(name, "unchanged")], request.options())
    True -> #(
      [#("X-Valid", "first"), #("X-Later", "second"), #(name, "unchanged")],
      request.options(),
    )
  }
}

fn assert_rejected(actual: Result(request.Stream, error.GluegunError)) -> Nil {
  // Check and drain casts even when the API incorrectly returned success.
  let cast = has_outgoing_cast()
  let expected = Error(error.InvalidOptions("Request(InvalidHeaderName)"))
  let assert #(True, _, _) = #(actual == expected, actual, expected)
  let assert False = cast
  Nil
}

// All RFC tchar punctuation, mixed case, digits, duplicate-name order, empty
// values, HTAB, and Unicode values must survive the successful outbound path.
fn per_call_headers() -> List(request.Header) {
  [
    #("X-MiXeD", " \tMiXeD \u{212A}\u{00E9}\u{1F642}\t "),
    #("AZaz09!#$%&'*+-.^_`|~", "Punctuation"),
    #("x-MIXED", "\tSecond \u{212A}\u{00E9}\t"),
    #("X-Empty", ""),
  ]
}

fn expected_headers() -> List(request.Header) {
  [
    #("x-mixed", " \tMiXeD \u{212A}\u{00E9}\u{1F642}\t "),
    #("azaz09!#$%&'*+-.^_`|~", "Punctuation"),
    #("x-mixed", "\tSecond \u{212A}\u{00E9}\t"),
    #("x-empty", ""),
  ]
}

pub fn request_preserves_normalized_headers_order_and_values_test() -> Nil {
  let body = <<"body":utf8>>
  let assert Ok(stream) =
    request.request(
      current_connection(),
      http.Other("MiXeD"),
      "/upload?Case=Keep",
      per_call_headers(),
      body,
      request.options(),
    )
  let actual = capture_request(stream)
  let expected = Ok(#("MiXeD", "/upload?Case=Keep", expected_headers(), body))
  let assert #(True, _, _) = #(actual == expected, actual, expected)
  let assert False = has_outgoing_cast()
  Nil
}

pub fn start_stream_preserves_normalized_headers_order_and_values_test() -> Nil {
  let assert Ok(stream) =
    request.start_stream(
      current_connection(),
      http.Other("MiXeD"),
      "/upload?Case=Keep",
      per_call_headers(),
      request.options(),
    )
  let actual = capture_headers(stream)
  let expected = Ok(#("MiXeD", "/upload?Case=Keep", expected_headers()))
  let assert #(True, _, _) = #(actual == expected, actual, expected)
  let assert False = has_outgoing_cast()
  Nil
}

pub fn websocket_upgrade_preserves_normalized_headers_and_values_test() -> Nil {
  let assert Ok(stream) =
    websocket.upgrade(
      current_connection(),
      connection.Http1,
      "/ws?Case=Keep",
      per_call_headers(),
      websocket.upgrade_options(),
    )
  assert_upgrade(stream)
}

pub fn websocket_upgrade_rejects_positive_content_length_before_cast_test() -> Nil {
  reject_upgrade_content_length("1")
}

pub fn websocket_upgrade_rejects_connection_header_test() -> Nil {
  reject_handshake_header("CoNnEcTiOn", "connection", "")
}

pub fn websocket_upgrade_rejects_upgrade_header_test() -> Nil {
  reject_handshake_header("UpGrAdE", "upgrade", "")
}

pub fn websocket_upgrade_rejects_key_header_test() -> Nil {
  reject_handshake_header("SeC-WeBsOcKeT-KeY", "sec-websocket-key", "")
}

pub fn websocket_upgrade_rejects_version_header_test() -> Nil {
  reject_handshake_header("SeC-WeBsOcKeT-VeRsIoN", "sec-websocket-version", "")
}

pub fn websocket_upgrade_rejects_protocol_header_test() -> Nil {
  reject_handshake_header(
    "SeC-WeBsOcKeT-PrOtOcOl",
    "sec-websocket-protocol",
    "with_subprotocols",
  )
}

pub fn websocket_upgrade_rejects_extensions_header_test() -> Nil {
  reject_handshake_header(
    "SeC-WeBsOcKeT-ExTeNsIoNs",
    "sec-websocket-extensions",
    "with_compress",
  )
}

fn reject_handshake_header(
  name: String,
  normalized: String,
  hint: String,
) -> Nil {
  assert_handshake_header_rejected(
    name,
    normalized,
    hint,
    websocket.upgrade_options(),
  )
  assert_handshake_header_rejected(
    name,
    normalized,
    hint,
    websocket.upgrade_options()
      |> websocket.with_subprotocols(["chat"])
      |> websocket.with_compress(True),
  )
}

fn assert_handshake_header_rejected(
  name: String,
  normalized: String,
  hint: String,
  options: websocket.UpgradeOptions,
) -> Nil {
  let actual =
    websocket.upgrade(
      current_connection(),
      connection.Http1,
      "/ws",
      [#("X-Valid", "first"), #(name, "value")],
      options,
    )
  let cast = has_outgoing_cast()
  let assert Error(error.InvalidOptions(reason)) = actual
  let assert True = string.contains(reason, normalized)
  case hint {
    "" -> Nil
    _ -> {
      let assert True = string.contains(reason, hint)
      Nil
    }
  }
  let assert False = cast
  Nil
}

pub fn regular_request_allows_websocket_handshake_header_names_test() -> Nil {
  let headers = [#("Upgrade", "h2c"), #("Sec-WebSocket-Protocol", "chat")]
  let assert Ok(stream) =
    request.request(
      current_connection(),
      http.Get,
      "/",
      headers,
      <<>>,
      request.options(),
    )
  let assert Ok(#(
    "GET",
    "/",
    [#("upgrade", "h2c"), #("sec-websocket-protocol", "chat")],
    <<>>,
  )) = capture_request(stream)
  let assert False = has_outgoing_cast()
  Nil
}

pub fn websocket_upgrade_rejects_padded_positive_content_length_test() -> Nil {
  reject_upgrade_content_length("0001")
}

pub fn websocket_upgrade_rejects_large_positive_content_length_test() -> Nil {
  reject_upgrade_content_length("9999999999999999999999999999999999999999")
}

fn reject_upgrade_content_length(value: String) -> Nil {
  let actual =
    websocket.upgrade(
      current_connection(),
      connection.Http1,
      "/ws",
      [#("CoNtEnT-LeNgTh", value)],
      websocket.upgrade_options(),
    )
  let cast = has_outgoing_cast()
  let expected = Error(error.InvalidOptions("Request(WebsocketContentLength)"))
  let assert #(True, _, _) = #(actual == expected, actual, expected)
  let assert False = cast
  Nil
}

pub fn websocket_upgrade_accepts_zero_content_length_test() -> Nil {
  accept_upgrade_zero_content_length("0")
}

pub fn websocket_upgrade_accepts_padded_zero_content_length_test() -> Nil {
  accept_upgrade_zero_content_length("000")
}

fn accept_upgrade_zero_content_length(value: String) -> Nil {
  let assert Ok(stream) =
    websocket.upgrade(
      current_connection(),
      connection.Http1,
      "/ws",
      [#("CoNtEnT-LeNgTh", value)],
      websocket.upgrade_options(),
    )
  let actual = capture_ws_upgrade(stream)
  let expected = Ok(#("/ws", [#("content-length", value)]))
  let assert #(True, _, _) = #(actual == expected, actual, expected)
  let assert False = has_outgoing_cast()
  Nil
}

pub fn request_preserves_positive_content_length_and_body_test() -> Nil {
  let body = <<"body":utf8>>
  let assert Ok(stream) =
    request.request(
      current_connection(),
      http.Post,
      "/upload",
      [#("Content-Length", "4")],
      body,
      request.options(),
    )
  let actual = capture_request(stream)
  let expected = Ok(#("POST", "/upload", [#("content-length", "4")], body))
  let assert #(True, _, _) = #(actual == expected, actual, expected)
  let assert False = has_outgoing_cast()
  Nil
}

fn assert_upgrade(stream: request.Stream) -> Nil {
  let actual = capture_ws_upgrade(stream)
  let expected = Ok(#("/ws?Case=Keep", expected_headers()))
  let assert #(True, _, _) = #(actual == expected, actual, expected)
  let assert False = has_outgoing_cast()
  Nil
}

@external(erlang, "gluegun_ffi_test", "current_connection")
fn current_connection() -> connection.Connection

@external(erlang, "gluegun_outgoing_headers_test", "capture_request")
fn capture_request(
  stream: request.Stream,
) -> Result(#(String, String, List(request.Header), BitArray), Nil)

@external(erlang, "gluegun_outgoing_headers_test", "capture_headers")
fn capture_headers(
  stream: request.Stream,
) -> Result(#(String, String, List(request.Header)), Nil)

@external(erlang, "gluegun_outgoing_headers_test", "capture_ws_upgrade")
fn capture_ws_upgrade(
  stream: request.Stream,
) -> Result(#(String, List(request.Header)), Nil)

@external(erlang, "gluegun_outgoing_headers_test", "has_outgoing_cast")
fn has_outgoing_cast() -> Bool
