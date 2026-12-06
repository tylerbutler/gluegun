-module(gluegun_timeout_test).
-export([unchecked_milliseconds/1, with_fixture/3, rejected_close/1,
    assert_rejected_options/1, with_body_sequence/2]).

%% Test-only constructor for the actual opaque Timeout representation.
%% Deliberately bypasses the public constructor to exercise FFI defenses.
unchecked_milliseconds(Value) -> {milliseconds, Value}.

%% Gleam: (Fixture, Bool, fn(Connection, Stream) -> Nil) -> Nil.
%% Runs in the calling test process, with no network or timing dependency.
with_fixture(Kind, Consumed, Callback) ->
    Conn = self(),
    Stream = make_ref(),
    Sentinel = {make_ref(), sentinel},
    Message = case Kind of
        up -> {gun_up, Conn, http};
        message -> {gun_data, Conn, Stream, fin, <<"body">>};
        body -> {gun_data, Conn, Stream, fin, <<"body">>};
        body_trailers -> {gun_trailers, Conn, Stream, [{<<"x-end">>, <<"yes">>}]};
        websocket -> {gun_ws, Conn, Stream, {text, <<"hello">>}}
    end,
    self() ! Sentinel,
    self() ! Message,
    {messages, Before} = process_info(self(), messages),
    Monitors = monitors(),
    try
        nil = Callback(Conn, Stream),
        Monitors = monitors(),
        Expected = case Consumed of
            true -> lists:delete(Message, Before);
            false -> Before
        end,
        {messages, Expected} = process_info(self(), messages),
        nil
    after
        receive Sentinel -> ok after 0 -> ok end,
        receive Message -> ok after 0 -> ok end
    end.

%% The zero-budget case leaves the final chunk and unrelated messages queued.
with_body_sequence(FinalConsumed, Callback) ->
    Conn = self(),
    Stream = make_ref(),
    OtherStream = make_ref(),
    First = {gun_data, Conn, Stream, nofin, <<0, 255>>},
    Final = {gun_data, Conn, Stream, fin, <<1, 128>>},
    Other = {gun_data, Conn, OtherStream, fin, <<"other">>},
    Response = {gun_response, Conn, Stream, nofin, 200, []},
    Sentinel = {make_ref(), sentinel},
    lists:foreach(fun(Message) -> self() ! Message end,
        [Sentinel, Other, Response, First, Final]),
    {messages, Before} = process_info(self(), messages),
    Monitors = monitors(),
    try
        nil = Callback(Conn, Stream),
        Monitors = monitors(),
        Expected = lists:delete(First, Before),
        Remaining = case FinalConsumed of
            true -> lists:delete(Final, Expected);
            false -> Expected
        end,
        {messages, Remaining} = process_info(self(), messages),
        nil
    after
        lists:foreach(fun(Message) ->
            receive Message -> ok after 0 -> ok end
        end, [Sentinel, Other, Response, First, Final])
    end.

%% Gleam: (Int) -> Result(Nil, GluegunError).
%% Invalid close must not send frames, exchange credit, or kill the process.
rejected_close(Value) ->
    {Conn, Monitor} = spawn_monitor(fun() -> receive stop -> ok end end),
    Stream = make_ref(),
    PeerClose = gluegun_ffi:ws_peer_close(),
    atomics:put(PeerClose, 2, 3),
    Sentinel = {make_ref(), sentinel},
    Message = {gun_ws, Conn, Stream, close},
    self() ! Sentinel,
    self() ! Message,
    {messages, Before} = process_info(self(), messages),
    Monitors = monitors(),
    try
        Result = gluegun_ffi:ws_close(Conn, Stream, {milliseconds, Value}, PeerClose),
        Monitors = monitors(),
        {messages, Before} = process_info(self(), messages),
        true = is_process_alive(Conn),
        {messages, []} = process_info(Conn, messages),
        0 = atomics:get(PeerClose, 1),
        3 = atomics:get(PeerClose, 2),
        Result
    after
        exit(Conn, kill),
        receive {'DOWN', Monitor, process, Conn, _} -> ok end,
        receive Sentinel -> ok after 0 -> ok end,
        receive Message -> ok after 0 -> ok end
    end.

%% All option paths sharing timeout_to_gun must reject before Gun is called.
%% Gleam: (Int) -> Nil.
assert_rejected_options(Value) ->
    Timeout = {milliseconds, Value},
    with_fixture(up, false, fun(Conn, Stream) ->
        lists:foreach(fun(Key) ->
            {error, {invalid_options, Reason}} =
                gluegun_ffi:open(<<"localhost">>, 80, [{Key, Timeout}]),
            true = is_binary(Reason)
        end, [connect_timeout_option, domain_lookup_timeout_option,
            tls_handshake_timeout_option, websocket_keepalive_option]),
        lists:foreach(fun(Key) ->
            {error, {invalid_options, Reason}} =
                gluegun_ffi:ws_upgrade(Conn, <<"/">>, [], [{Key, Timeout}]),
            true = is_binary(Reason)
        end, [closing_timeout]),
        %% Upgrade keepalive is always rejected, including valid timeouts;
        %% its replacement must still share timeout validation at open.
        lists:foreach(fun(UpgradeTimeout) ->
            {error, {invalid_options, Reason}} =
                gluegun_ffi:ws_upgrade(Conn, <<"/">>, [],
                    [{keepalive, UpgradeTimeout}]),
            true = is_binary(Reason),
            {_, _} = binary:match(Reason, <<"connection.with_websocket_keepalive">>)
        end, [Timeout, infinity, {milliseconds, 25}]),
        %% Catch an accidental Gun cast to the connection fixture too.
        true = is_reference(Stream),
        nil
    end).

monitors() ->
    {monitors, Monitors} = process_info(self(), monitors),
    lists:sort(Monitors).
