import gleam/erlang/process
import gleam/http
import gleam/option.{type Option, None, Some}
import gluegun/connection
import gluegun/error
import gluegun/fin
import gluegun/message
import gluegun/request
import gluegun/tls
import payload_server_test

/// Gun `tls_opts()` projected back into Gleam by `gluegun_ffi_test`:
/// `#(verify, versions, depth, server_name_indication, has_cacerts,
/// has_hostname_check)`.
type TlsSummary =
  #(
    Option(String),
    Option(List(String)),
    Option(Int),
    Option(String),
    Bool,
    Bool,
  )

const tls12_cipher = "ECDHE-RSA-AES128-GCM-SHA256"

const tls13_cipher = "TLS_AES_128_GCM_SHA256"

pub fn explicit_empty_cipher_list_is_rejected_before_gun_test() -> Nil {
  tls.options()
  |> tls.with_ciphers([])
  |> assert_no_usable_ciphers
}

pub fn tls13_rejects_tls12_only_cipher_list_before_gun_test() -> Nil {
  tls.options()
  |> tls.with_versions([tls.TlsV13])
  |> tls.with_ciphers([tls12_cipher])
  |> assert_no_usable_ciphers
}

pub fn tls12_rejects_tls13_only_cipher_list_before_gun_test() -> Nil {
  tls.options()
  |> tls.with_versions([tls.TlsV12])
  |> tls.with_ciphers([tls13_cipher])
  |> assert_no_usable_ciphers
}

pub fn empty_versions_are_rejected_before_gun_test() -> Nil {
  let actual =
    tls.options()
    |> tls.with_versions([])
    |> prepare_tls_ciphers
  let assert Error(error.InvalidOptions("Tls(EmptyVersions)")) = actual
  Nil
}

pub fn public_open_rejects_empty_versions_for_verify_peer_without_starting_gun_test() -> Nil {
  assert_empty_versions_rejected_without_start(tls.VerifyPeer)
}

pub fn public_open_rejects_empty_versions_for_verify_none_without_starting_gun_test() -> Nil {
  assert_empty_versions_rejected_without_start(tls.VerifyNone)
}

fn assert_empty_versions_rejected_without_start(verify: tls.VerifyMode) -> Nil {
  let assert Ok(retry) = connection.retry_count(1)
  let tls_options =
    tls.options()
    |> tls.with_verify(verify)
    |> tls.with_versions([])

  let assert Ok(Nil) =
    with_unopened_server(fn(port, _receiver) {
      let assert Error(error.InvalidOptions(_)) =
        connection.options()
        |> connection.with_transport(connection.Tls)
        |> connection.with_retry(retry)
        |> connection.with_tls_options(tls_options)
        |> connection.open(host: "127.0.0.1", port:)
      Ok(Nil)
    })
  Nil
}

pub fn tls13_accepts_compatible_cipher_test() -> Nil {
  tls.options()
  |> tls.with_versions([tls.TlsV13])
  |> assert_prepared_ciphers([tls13_cipher], Some(["tlsv1.3"]))
}

pub fn tls12_accepts_compatible_openssl_cipher_name_test() -> Nil {
  tls.options()
  |> tls.with_versions([tls.TlsV12])
  |> assert_prepared_ciphers([tls12_cipher], Some(["tlsv1.2"]))
}

pub fn tls12_accepts_compatible_rfc_cipher_name_test() -> Nil {
  tls.options()
  |> tls.with_versions([tls.TlsV12])
  |> assert_prepared_ciphers(
    ["TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256"],
    Some(["tlsv1.2"]),
  )
}

pub fn tls12_accepts_suites_introduced_before_tls12_test() -> Nil {
  tls.options()
  |> tls.with_versions([tls.TlsV12])
  |> assert_prepared_ciphers(["AES128-SHA"], Some(["tlsv1.2"]))
}

pub fn tls13_accepts_mixed_cipher_list_unchanged_test() -> Nil {
  tls.options()
  |> tls.with_versions([tls.TlsV13])
  |> assert_prepared_ciphers([tls12_cipher, tls13_cipher], Some(["tlsv1.3"]))
}

pub fn tls12_accepts_mixed_cipher_list_unchanged_test() -> Nil {
  tls.options()
  |> tls.with_versions([tls.TlsV12])
  |> assert_prepared_ciphers([tls13_cipher, tls12_cipher], Some(["tlsv1.2"]))
}

pub fn secure_default_versions_accept_tls12_cipher_test() -> Nil {
  tls.options()
  |> assert_prepared_ciphers([tls12_cipher], default_versions())
}

pub fn secure_default_versions_accept_tls13_cipher_test() -> Nil {
  tls.options()
  |> assert_prepared_ciphers([tls13_cipher], default_versions())
}

pub fn omitted_secure_ciphers_preserve_otp_defaults_test() -> Nil {
  let assert Ok(#(None, Some(["tlsv1.3", "tlsv1.2"]))) =
    prepare_tls_ciphers(tls.options())
  Nil
}

pub fn omitted_insecure_ciphers_and_versions_preserve_otp_defaults_test() -> Nil {
  let assert Ok(#(None, None)) = prepare_tls_ciphers(tls.insecure())
  Nil
}

pub fn insecure_empty_cipher_list_is_rejected_before_gun_test() -> Nil {
  tls.insecure()
  |> tls.with_ciphers([])
  |> assert_no_usable_ciphers
}

pub fn public_open_reports_unusable_ciphers_as_invalid_options_test() -> Nil {
  let actual =
    connection.options()
    |> connection.with_tls_options(
      tls.insecure()
      |> tls.with_versions([tls.TlsV13])
      |> tls.with_ciphers([tls12_cipher]),
    )
    |> connection.open(host: "127.0.0.1", port: 443)
  let assert Error(error.InvalidOptions("Tls(NoUsableCiphers)")) = actual
  Nil
}

pub fn unknown_cipher_name_is_rejected_before_gun_test() -> Nil {
  let assert Error(error.InvalidOptions(_)) =
    tls.options()
    |> tls.with_ciphers(["not-a-cipher"])
    |> prepare_tls_ciphers
  Nil
}

pub fn insecure_runtime_tls12_rejects_tls13_only_ciphers_test() -> Nil {
  use <- with_runtime_tls_versions([tls.TlsV12])
  tls.insecure()
  |> tls.with_ciphers([tls13_cipher])
  |> assert_no_usable_ciphers
}

pub fn insecure_runtime_tls13_rejects_tls12_only_ciphers_test() -> Nil {
  use <- with_runtime_tls_versions([tls.TlsV13])
  tls.insecure()
  |> tls.with_ciphers([tls12_cipher])
  |> assert_no_usable_ciphers
}

pub fn insecure_runtime_tls12_accepts_mixed_ciphers_test() -> Nil {
  use <- with_runtime_tls_versions([tls.TlsV12])
  tls.insecure()
  |> assert_prepared_ciphers([tls13_cipher, tls12_cipher], None)
}

pub fn insecure_runtime_tls13_accepts_compatible_cipher_test() -> Nil {
  use <- with_runtime_tls_versions([tls.TlsV13])
  tls.insecure()
  |> assert_prepared_ciphers([tls13_cipher], None)
}

pub fn insecure_explicit_versions_override_runtime_versions_test() -> Nil {
  use <- with_runtime_tls_versions([tls.TlsV12])
  tls.insecure()
  |> tls.with_versions([tls.TlsV13])
  |> assert_prepared_ciphers([tls13_cipher], Some(["tlsv1.3"]))
}

pub fn secure_default_versions_override_runtime_versions_test() -> Nil {
  use <- with_runtime_tls_versions([tls.TlsV12])
  tls.options()
  |> assert_prepared_ciphers([tls13_cipher], default_versions())
}

fn assert_no_usable_ciphers(options: tls.TlsOptions) -> Nil {
  let actual = prepare_tls_ciphers(options)
  let expected = Error(error.InvalidOptions("Tls(NoUsableCiphers)"))
  let assert #(True, _, _) = #(actual == expected, actual, expected)
  Nil
}

fn assert_prepared_ciphers(
  options: tls.TlsOptions,
  ciphers: List(String),
  versions: Option(List(String)),
) -> Nil {
  let actual =
    options
    |> tls.with_ciphers(ciphers)
    |> prepare_tls_ciphers
  let expected = Ok(#(Some(ciphers), versions))
  let assert #(True, _, _) = #(actual == expected, actual, expected)
  Nil
}

fn prepare_tls_ciphers(
  options: tls.TlsOptions,
) -> Result(#(Option(List(String)), Option(List(String))), error.GluegunError) {
  connection.options()
  |> connection.with_tls_options(options)
  |> connection.options_to_ffi
  |> prepared_tls_cipher_summary
}

@external(erlang, "gluegun_ffi_test", "prepared_tls_cipher_summary")
fn prepared_tls_cipher_summary(
  options: List(connection.ConnectOption),
) -> Result(#(Option(List(String)), Option(List(String))), error.GluegunError)

@external(erlang, "gluegun_ws_close_test", "with_unopened_server")
fn with_unopened_server(
  callback: fn(Int, process.Pid) -> Result(Nil, error.GluegunError),
) -> Result(Nil, error.GluegunError)

@external(erlang, "gluegun_ffi_test", "with_runtime_tls_versions")
fn with_runtime_tls_versions(
  versions: List(tls.TlsVersion),
  callback: fn() -> Nil,
) -> Nil

pub fn depth_accepts_zero_test() -> Nil {
  let assert Ok(_) = tls.with_depth(tls.options(), 0)
  Nil
}

pub fn depth_accepts_255_test() -> Nil {
  let assert Ok(_) = tls.with_depth(tls.options(), 255)
  Nil
}

pub fn depth_rejects_negative_test() -> Nil {
  let assert Error(error.InvalidOptions(_)) = tls.with_depth(tls.options(), -1)
  Nil
}

pub fn depth_rejects_256_test() -> Nil {
  let assert Error(error.InvalidOptions(_)) = tls.with_depth(tls.options(), 256)
  Nil
}

pub fn nests_tls_options_under_transport_opts_in_connection_ffi_test() -> Nil {
  let options =
    connection.options()
    |> connection.with_transport(transport: connection.Tls)
    |> connection.with_tls_options(
      tls.options()
      |> tls.with_verify(verify: tls.VerifyPeer)
      |> tls.with_versions(versions: [tls.TlsV12, tls.TlsV13]),
    )

  let actual_1 = connection.options_to_ffi(options)
  let expected_1 = [
    connection.TransportOption(connection.Tls),
    connection.RetryOption(connection.default_retry_count()),
    connection.ConnectTimeoutOption(connection.default_timeout()),
    connection.TlsOption([
      tls.VerifySetting(tls.VerifyPeer),
      tls.VersionsSetting([tls.TlsV12, tls.TlsV13]),
    ]),
  ]
  let assert #(True, _, _) = #(actual_1 == expected_1, actual_1, expected_1)
  Nil
}

pub fn converts_nested_tls_options_to_gun_tls_opts_test() -> Nil {
  let tls_options =
    tls.options()
    |> tls.with_verify(verify: tls.VerifyPeer)
    |> tls.with_versions(versions: [tls.TlsV12, tls.TlsV13])

  let actual_2 = {
    connection.options()
    |> connection.with_transport(transport: connection.Tls)
    |> connection.with_tls_options(tls_options)
    |> connection.options_to_ffi
    |> gun_tls_options
  }
  let expected_2 = [
    #("verify", ["verify_peer"]),
    #("versions", ["tlsv1.2", "tlsv1.3"]),
  ]
  let assert #(True, _, _) = #(actual_2 == expected_2, actual_2, expected_2)
  Nil
}

pub fn includes_tls_options_for_auto_transport_test() -> Nil {
  let tls_options = tls.options() |> tls.with_verify(verify: tls.VerifyPeer)

  let actual_3 = {
    connection.options()
    |> connection.with_tls_options(tls_options)
    |> connection.options_to_ffi
  }
  let expected_3 = [
    connection.TransportOption(connection.Auto),
    connection.RetryOption(connection.default_retry_count()),
    connection.ConnectTimeoutOption(connection.default_timeout()),
    connection.TlsOption([tls.VerifySetting(tls.VerifyPeer)]),
  ]
  let assert #(True, _, _) = #(actual_3 == expected_3, actual_3, expected_3)
  Nil
}

pub fn resolves_auto_to_gun_s_tls_transport_when_tls_options_are_configured_preventing_a_silent_downgrade_to_plaintext_on_non_443_ports_test() -> Nil {
  let tls_options = tls.options() |> tls.with_verify(verify: tls.VerifyPeer)

  let actual_4 = {
    connection.options()
    |> connection.with_tls_options(tls_options)
    |> connection.options_to_ffi
    |> gun_transport
  }
  let expected_4 = "tls"
  let assert #(True, _, _) = #(actual_4 == expected_4, actual_4, expected_4)
  Nil
}

pub fn leaves_auto_unresolved_for_gun_s_own_port_based_default_when_no_tls_options_are_configured_test() -> Nil {
  let actual_5 = {
    connection.options()
    |> connection.options_to_ffi
    |> gun_transport
  }
  let expected_5 = "undefined"
  let assert #(True, _, _) = #(actual_5 == expected_5, actual_5, expected_5)
  Nil
}

pub fn keeps_the_resolved_gun_transport_as_tcp_when_transport_is_explicitly_tcp_test() -> Nil {
  let actual_6 = {
    connection.options()
    |> connection.with_transport(transport: connection.Tcp)
    |> connection.options_to_ffi
    |> gun_transport
  }
  let expected_6 = "tcp"
  let assert #(True, _, _) = #(actual_6 == expected_6, actual_6, expected_6)
  Nil
}

pub fn keeps_the_resolved_gun_transport_as_tls_when_transport_is_explicitly_tls_test() -> Nil {
  let actual_7 = {
    connection.options()
    |> connection.with_transport(transport: connection.Tls)
    |> connection.options_to_ffi
    |> gun_transport
  }
  let expected_7 = "tls"
  let assert #(True, _, _) = #(actual_7 == expected_7, actual_7, expected_7)
  Nil
}

pub fn tcp_rejects_empty_tls_options_before_gun_test() -> Nil {
  connection.options()
  |> connection.with_transport(connection.Tcp)
  |> connection.with_tls_options(tls.options())
  |> assert_tcp_tls_rejected
}

pub fn tcp_rejects_empty_tls_options_set_before_transport_test() -> Nil {
  connection.options()
  |> connection.with_tls_options(tls.options())
  |> connection.with_transport(connection.Tcp)
  |> assert_tcp_tls_rejected
}

pub fn tcp_rejects_configured_tls_options_before_gun_test() -> Nil {
  connection.options()
  |> connection.with_transport(connection.Tcp)
  |> connection.with_tls_options(
    tls.options()
    |> tls.with_verify(tls.VerifyPeer)
    |> tls.with_cacertfile("/fixture/ca.pem"),
  )
  |> assert_tcp_tls_rejected
}

pub fn tcp_rejects_configured_tls_options_set_before_transport_test() -> Nil {
  connection.options()
  |> connection.with_tls_options(
    tls.options()
    |> tls.with_verify(tls.VerifyPeer)
    |> tls.with_cacertfile("/fixture/ca.pem"),
  )
  |> connection.with_transport(connection.Tcp)
  |> assert_tcp_tls_rejected
}

fn assert_tcp_tls_rejected(options: connection.ConnectOptions) -> Nil {
  let assert Ok(Nil) =
    with_unopened_server(fn(port, _) {
      let assert Error(error.InvalidOptions(
        "TLS options require Auto or Tls transport",
      )) = connection.open(options, host: "127.0.0.1", port: port)
      Ok(Nil)
    })
  Nil
}

@external(erlang, "gluegun_ws_close_test", "with_unopened_server")
fn with_unopened_server(
  callback: fn(Int, process.Pid) -> Result(Nil, error.GluegunError),
) -> Result(Nil, error.GluegunError)

pub fn applies_the_secure_baseline_when_tls_is_used_and_no_options_are_set_test() -> Nil {
  let options =
    connection.options()
    |> connection.with_transport(transport: connection.Tls)
    |> connection.options_to_ffi

  let actual_9 = gun_secure_tls_summary("example.com", 443, options)
  let expected_9 =
    secure_tls_summary(
      server_name_indication: Some("example.com"),
      versions: default_versions(),
      depth: Some(10),
      has_cacerts: True,
      has_hostname_check: True,
    )
  let assert #(True, _, _) = #(actual_9 == expected_9, actual_9, expected_9)
  Nil
}

pub fn lets_user_set_tls_fields_override_the_secure_baseline_test() -> Nil {
  let assert Ok(tls_options) =
    tls.options()
    |> tls.with_versions(versions: [tls.TlsV13])
    |> tls.with_server_name_indication(server_name_indication: tls.ServerName(
      "override.example",
    ))
    |> tls.with_depth(depth: 3)

  let options =
    connection.options()
    |> connection.with_transport(transport: connection.Tls)
    |> connection.with_tls_options(tls_options)
    |> connection.options_to_ffi

  let actual_10 = gun_secure_tls_summary("example.com", 8443, options)
  let expected_10 =
    secure_tls_summary(
      server_name_indication: Some("override.example"),
      versions: Some(["tlsv1.3"]),
      depth: Some(3),
      has_cacerts: True,
      has_hostname_check: True,
    )
  let assert #(True, _, _) = #(actual_10 == expected_10, actual_10, expected_10)
  Nil
}

pub fn documented_custom_ca_options_use_the_public_tls_builder_test() -> Nil {
  let assert Ok(tls_options) =
    tls.options()
    |> tls.with_versions(versions: [tls.TlsV13])
    |> tls.with_cacertfile(cacertfile: "/etc/ssl/cert.pem")
    |> tls.with_depth(depth: 5)

  let options =
    connection.options()
    |> connection.with_transport(transport: connection.Tls)
    |> connection.with_tls_options(tls_options: tls_options)
    |> connection.options_to_ffi

  let actual = options |> gun_tls_options
  let expected = [
    #("versions", ["tlsv1.3"]),
    #("cacertfile", ["/etc/ssl/cert.pem"]),
    #("depth", ["5"]),
  ]
  let assert #(True, _, _) = #(actual == expected, actual, expected)
  Nil
}

pub fn tls_insecure_suppresses_the_secure_baseline_test() -> Nil {
  let options =
    connection.options()
    |> connection.with_transport(transport: connection.Tls)
    |> connection.with_tls_options(tls_options: tls.insecure())
    |> connection.options_to_ffi

  let actual_11 = gun_secure_tls_summary("example.com", 8443, options)
  let expected_11 = insecure_tls_summary()
  let assert #(True, _, _) = #(actual_11 == expected_11, actual_11, expected_11)
  Nil
}

pub fn insecure_effective_gun_options_skip_system_roots_test() -> Nil {
  assert_effective_ca_options(tls.insecure(), Some([]), None)
}

pub fn verify_none_effective_gun_options_skip_system_roots_test() -> Nil {
  assert_effective_ca_options(
    tls.options() |> tls.with_verify(tls.VerifyNone),
    Some([]),
    None,
  )
}

pub fn verify_none_preserves_effective_explicit_cacerts_test() -> Nil {
  let certificates = [<<"fixture-ca":utf8>>]
  assert_effective_ca_options(
    tls.insecure() |> tls.with_cacerts(certificates),
    Some(certificates),
    None,
  )
}

pub fn verify_none_preserves_effective_explicit_empty_cacerts_test() -> Nil {
  assert_effective_ca_options(
    tls.insecure() |> tls.with_cacerts([]),
    Some([]),
    None,
  )
}

pub fn verify_none_preserves_effective_explicit_cacertfile_test() -> Nil {
  assert_effective_ca_options(
    tls.insecure() |> tls.with_cacertfile("/fixture/ca.pem"),
    None,
    Some("/fixture/ca.pem"),
  )
}

pub fn verify_none_preserves_effective_both_ca_sources_test() -> Nil {
  let certificates = [<<"fixture-ca":utf8>>]
  assert_effective_ca_options(
    tls.insecure()
      |> tls.with_cacerts(certificates)
      |> tls.with_cacertfile("/fixture/ca.pem"),
    Some(certificates),
    Some("/fixture/ca.pem"),
  )
}

fn assert_effective_ca_options(
  options: tls.TlsOptions,
  certificates: Option(List(BitArray)),
  file: Option(String),
) -> Nil {
  let actual =
    connection.options()
    |> connection.with_transport(connection.Tls)
    |> connection.with_tls_options(options)
    |> connection.options_to_ffi
    |> effective_ca_options(certificates, file)
  // Exact effective values plus unchanged CA options prove Gun did not fill
  // absent roots; the count independently checks Gluegun's injected loader.
  let expected = #(True, True, 0)
  let assert #(True, _, _) = #(actual == expected, actual, expected)
  Nil
}

@external(erlang, "gluegun_tls_options_test", "effective_ca_options")
fn effective_ca_options(
  options: List(connection.ConnectOption),
  certificates: Option(List(BitArray)),
  file: Option(String),
) -> #(Bool, Bool, Int)

pub fn skips_sni_when_host_is_an_ip_literal_test() -> Nil {
  let options =
    connection.options()
    |> connection.with_transport(transport: connection.Tls)
    |> connection.options_to_ffi

  let actual_12 = gun_secure_tls_summary("127.0.0.1", 443, options)
  let expected_12 =
    secure_tls_summary(
      server_name_indication: None,
      versions: default_versions(),
      depth: Some(10),
      has_cacerts: True,
      has_hostname_check: True,
    )
  let assert #(True, _, _) = #(actual_12 == expected_12, actual_12, expected_12)
  Nil
}

pub fn skips_sni_when_host_is_a_bracketed_ipv6_literal_test() -> Nil {
  let options =
    connection.options()
    |> connection.with_transport(transport: connection.Tls)
    |> connection.options_to_ffi

  let actual_13 = gun_secure_tls_summary("[::1]", 443, options)
  let expected_13 =
    secure_tls_summary(
      server_name_indication: None,
      versions: default_versions(),
      depth: Some(10),
      has_cacerts: True,
      has_hostname_check: True,
    )
  let assert #(True, _, _) = #(actual_13 == expected_13, actual_13, expected_13)

  let actual_14 = gun_secure_tls_summary("[2001:db8::1]", 443, options)
  let expected_14 =
    secure_tls_summary(
      server_name_indication: None,
      versions: default_versions(),
      depth: Some(10),
      has_cacerts: True,
      has_hostname_check: True,
    )
  let assert #(True, _, _) = #(actual_14 == expected_14, actual_14, expected_14)
  Nil
}

pub fn applies_the_secure_baseline_for_auto_transport_on_443_test() -> Nil {
  let options =
    connection.options()
    |> connection.options_to_ffi

  let actual_15 = gun_secure_tls_summary("example.com", 443, options)
  let expected_15 =
    secure_tls_summary(
      server_name_indication: Some("example.com"),
      versions: default_versions(),
      depth: Some(10),
      has_cacerts: True,
      has_hostname_check: True,
    )
  let assert #(True, _, _) = #(actual_15 == expected_15, actual_15, expected_15)
  Nil
}

pub fn does_not_apply_the_secure_baseline_for_tcp_transport_test() -> Nil {
  let options =
    connection.options()
    |> connection.with_transport(transport: connection.Tcp)
    |> connection.options_to_ffi

  let actual_16 = gun_secure_tls_summary("example.com", 443, options)
  let expected_16 =
    tls_summary(
      verify: None,
      versions: None,
      depth: None,
      server_name_indication: None,
      has_cacerts: False,
      has_hostname_check: False,
    )
  let assert #(True, _, _) = #(actual_16 == expected_16, actual_16, expected_16)
  Nil
}

pub fn returns_invalidoptions_when_secure_defaults_cannot_load_system_cas_test() -> Nil {
  let options =
    connection.options()
    |> connection.with_transport(transport: connection.Tls)
    |> connection.options_to_ffi

  let actual_17 =
    gun_secure_tls_summary_with_empty_cacerts("example.com", 8443, options)
  let expected_17 = Error(error.InvalidOptions("Tls(NoSystemCacerts(Empty))"))
  let assert #(True, _, _) = #(actual_17 == expected_17, actual_17, expected_17)
  Nil
}

pub fn returns_invalidoptions_when_hostname_match_function_is_unavailable_test() -> Nil {
  let options =
    connection.options()
    |> connection.with_transport(transport: connection.Tls)
    |> connection.options_to_ffi

  let actual_18 =
    gun_secure_tls_summary_with_hostname_match_failure(
      "example.com",
      443,
      options,
    )
  let expected_18 =
    Error(error.InvalidOptions(
      "Tls(HostnameMatchFunUnavailable(Error(TestHostnameMatchFailure)))",
    ))
  let assert #(True, _, _) = #(actual_18 == expected_18, actual_18, expected_18)
  Nil
}

pub fn caches_system_ca_certificates_after_the_first_successful_load_test() -> Nil {
  let options =
    connection.options()
    |> connection.with_transport(transport: connection.Tls)
    |> connection.options_to_ffi

  let actual_19 = gun_secure_tls_cacerts_load_count("example.com", 443, options)
  let expected_19 = 1
  let assert #(True, _, _) = #(actual_19 == expected_19, actual_19, expected_19)
  Nil
}

pub fn auto_80_skips_unavailable_ca_loader_test() -> Nil {
  assert_plain_preparation(connection.options(), 80)
}

pub fn auto_custom_plain_port_skips_unavailable_ca_loader_test() -> Nil {
  assert_plain_preparation(connection.options(), 8080)
}

pub fn explicit_tcp_443_skips_unavailable_ca_loader_test() -> Nil {
  assert_plain_preparation(
    connection.options()
      |> connection.with_transport(connection.Tcp),
    443,
  )
}

pub fn auto_443_requires_system_cas_test() -> Nil {
  assert_ca_required(connection.options(), 443)
}

pub fn explicit_tls_custom_port_requires_system_cas_test() -> Nil {
  assert_ca_required(
    connection.options() |> connection.with_transport(connection.Tls),
    8443,
  )
}

pub fn auto_configured_tls_custom_port_requires_system_cas_test() -> Nil {
  assert_ca_required(
    connection.options()
      |> connection.with_tls_options(
        tls.options() |> tls.with_verify(tls.VerifyPeer),
      ),
    8443,
  )
}

pub fn auto_empty_tls_options_custom_port_requires_system_cas_test() -> Nil {
  assert_ca_required(
    connection.options() |> connection.with_tls_options(tls.options()),
    8443,
  )
}

pub fn auto_empty_tls_options_custom_port_gets_secure_baseline_test() -> Nil {
  let options =
    connection.options()
    |> connection.with_tls_options(tls.options())
    |> connection.options_to_ffi
  let actual = gun_secure_tls_summary("example.com", 8443, options)
  let expected =
    secure_tls_summary(
      server_name_indication: Some("example.com"),
      versions: default_versions(),
      depth: Some(10),
      has_cacerts: True,
      has_hostname_check: True,
    )
  let assert #(True, _, _) = #(actual == expected, actual, expected)
  Nil
}

pub fn public_auto_open_serves_plain_http_on_a_local_custom_port_test() -> Nil {
  use server, port <- with_http_server(False)
  let assert Ok(connection) =
    connection.options()
    |> connection.with_protocols([connection.Http1])
    |> connection.open(host: "127.0.0.1", port: port)
  use <- with_http_connection(connection)
  let assert Ok(stream) =
    request.request(
      connection,
      http.Post,
      "/auto",
      [],
      <<"plain HTTP":utf8>>,
      request.options(),
    )
  let assert Ok(#("/auto", <<"plain HTTP":utf8>>)) = await_http(server)
  let assert Ok(message.Response(fin.NoFin, 200, _)) =
    message.await(connection, stream, connection.default_timeout())
  let assert Ok(<<"plain HTTP":utf8>>) =
    message.await_body(connection, stream, connection.default_timeout())
  Nil
}

pub fn public_tcp_open_without_tls_options_serves_plain_http_test() -> Nil {
  use server, port <- with_http_server(False)
  let assert Ok(connection) =
    connection.options()
    |> connection.with_transport(connection.Tcp)
    |> connection.with_protocols([connection.Http1])
    |> connection.open(host: "127.0.0.1", port: port)
  use <- with_http_connection(connection)
  let assert Ok(_) =
    request.request(connection, http.Post, "/tcp", [], <<>>, request.options())
  let assert Ok(#("/tcp", <<>>)) = await_http(server)
  Nil
}

fn assert_plain_preparation(
  options: connection.ConnectOptions,
  port: Int,
) -> Nil {
  let actual =
    prepared_options_with_empty_cacerts(
      "example.com",
      port,
      connection.options_to_ffi(options),
    )
  let expected = #(
    Ok(#("tcp", tls_summary(None, None, None, None, False, False))),
    0,
  )
  let assert #(True, _, _) = #(actual == expected, actual, expected)
  Nil
}

fn assert_ca_required(options: connection.ConnectOptions, port: Int) -> Nil {
  let actual =
    prepared_options_with_empty_cacerts(
      "example.com",
      port,
      connection.options_to_ffi(options),
    )
  let expected = #(
    Error(error.InvalidOptions("Tls(NoSystemCacerts(Empty))")),
    1,
  )
  let assert #(True, _, _) = #(actual == expected, actual, expected)
  Nil
}

@external(erlang, "gluegun_ffi_test", "prepared_options_with_empty_cacerts")
fn prepared_options_with_empty_cacerts(
  host: String,
  port: Int,
  options: List(connection.ConnectOption),
) -> #(Result(#(String, TlsSummary), error.GluegunError), Int)

@external(erlang, "gluegun_payload_server_test", "with_server")
fn with_http_server(
  websocket: Bool,
  callback: fn(payload_server_test.Server, Int) -> Nil,
) -> Nil

@external(erlang, "gluegun_payload_server_test", "with_connection")
fn with_http_connection(
  connection: connection.Connection,
  callback: fn() -> Nil,
) -> Nil

@external(erlang, "gluegun_payload_server_test", "await_http")
fn await_http(
  server: payload_server_test.Server,
) -> Result(#(String, BitArray), String)

@external(erlang, "gluegun_ffi_test", "gun_tls_opts")
fn gun_tls_options(
  options: List(connection.ConnectOption),
) -> List(#(String, List(String)))

/// Gun's resolved `transport` option after `connect_options_to_gun`, or
/// `"undefined"` when left unset for Gun's own port-based default.
@external(erlang, "gluegun_ffi_test", "gun_transport")
fn gun_transport(options: List(connection.ConnectOption)) -> String

@external(erlang, "gluegun_ffi_test", "secure_tls_opts_summary")
fn gun_secure_tls_summary(
  host: String,
  port: Int,
  options: List(connection.ConnectOption),
) -> TlsSummary

@external(erlang, "gluegun_ffi_test", "secure_tls_opts_with_empty_cacerts")
fn gun_secure_tls_summary_with_empty_cacerts(
  host: String,
  port: Int,
  options: List(connection.ConnectOption),
) -> Result(TlsSummary, error.GluegunError)

@external(erlang, "gluegun_ffi_test", "secure_tls_opts_with_hostname_match_failure")
fn gun_secure_tls_summary_with_hostname_match_failure(
  host: String,
  port: Int,
  options: List(connection.ConnectOption),
) -> Result(TlsSummary, error.GluegunError)

@external(erlang, "gluegun_ffi_test", "secure_tls_opts_caches_cacerts")
fn gun_secure_tls_cacerts_load_count(
  host: String,
  port: Int,
  options: List(connection.ConnectOption),
) -> Int

fn secure_tls_summary(
  server_name_indication server_name_indication: Option(String),
  versions versions: Option(List(String)),
  depth depth: Option(Int),
  has_cacerts has_cacerts: Bool,
  has_hostname_check has_hostname_check: Bool,
) -> TlsSummary {
  tls_summary(
    verify: Some("verify_peer"),
    versions: versions,
    depth: depth,
    server_name_indication: server_name_indication,
    has_cacerts: has_cacerts,
    has_hostname_check: has_hostname_check,
  )
}

fn insecure_tls_summary() -> TlsSummary {
  tls_summary(
    verify: Some("verify_none"),
    versions: None,
    depth: None,
    server_name_indication: Some("disable"),
    has_cacerts: True,
    has_hostname_check: False,
  )
}

fn tls_summary(
  verify verify: Option(String),
  versions versions: Option(List(String)),
  depth depth: Option(Int),
  server_name_indication server_name_indication: Option(String),
  has_cacerts has_cacerts: Bool,
  has_hostname_check has_hostname_check: Bool,
) -> TlsSummary {
  #(
    verify,
    versions,
    depth,
    server_name_indication,
    has_cacerts,
    has_hostname_check,
  )
}

fn default_versions() -> Option(List(String)) {
  Some(["tlsv1.3", "tlsv1.2"])
}
