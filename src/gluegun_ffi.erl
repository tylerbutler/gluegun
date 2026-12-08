-module(gluegun_ffi).

-export([
    open/3,
    await_up/2,
    drain_lifecycle/1,
    monitor_connection/1,
    close/1,
    shutdown/1,
    terminate/1,
    headers/5,
    request/6,
    data/4,
    await/3,
    client_await/3,
    await_body/3,
    cancel/2,
    cleanup_stream/2,
    cleanup_promises/2,
    update_flow/3,
    flush/1,
    ws_upgrade/4,
    ws_send/3,
    ws_await/3,
    ws_cleanup_rejection/3,
    monotonic_milliseconds/0,
    ws_peer_close/0,
    ws_record_peer_close/2,
    ws_record_envelope/4,
    ws_close/4,
    ws_with_cleanup/2,
    decode_message/1,
    safe_decode_message/1,
    decode_event/1,
    select_messages/2,
    protocol_result/1,
    identity/1,
    connect_options_to_gun/1,
    prepare_connect_options/3,
    prepare_connect_options/4,
    apply_secure_tls_defaults/2,
    apply_secure_tls_defaults/3
]).

%% Signed monotonic milliseconds, not a wall-clock timestamp.
monotonic_milliseconds() -> erlang:monotonic_time(millisecond).

%% Fallible Gun operations return a Gleam `Result(value, GluegunError)`:
%% `{ok, Value}` or `{error, GleamError}`, where `GleamError` is the Erlang
%% representation of `gluegun/error.GluegunError`. Option arguments arrive as
%% Gleam values (`gluegun/connection.ConnectOption`, `gluegun/tls.TlsSetting`,
%% `gluegun/websocket.UpgradeOption`, `gluegun/connection.Timeout`,
%% `gluegun/fin.Fin`, `gluegun/message.Frame`) and are converted to Gun terms
%% here, so nothing crosses the boundary untyped.

open(Host, Port, Options) ->
    try
        GunOptions = prepare_connect_options(Host, Port, Options),
        with_normalize(connection, fun() ->
            gun:open(normalize_host(Host), Port, GunOptions)
        end)
    catch
        error:{options, Reason}:_Stack -> {error, gleam_error({invalid_options, Reason})};
        error:{invalid_options, Reason}:_Stack -> {error, gleam_error({invalid_options, Reason})};
        Class:Reason:_Stack -> {error, gleam_error({erlang_error, {Class, Reason}})}
    end.

await_up(ConnPid, Timeout) ->
    case
        with_normalize(connection, fun() ->
            await_connection_up(ConnPid, timeout_to_gun(Timeout))
        end)
    of
        {ok, Protocol} -> protocol_result(Protocol);
        {error, _} = Error -> Error
    end.

%% These blocking operations own only this connection's lifecycle messages.
%% A private fence bounds the observation to mail queued when it is sent,
%% even if matching messages keep arriving. It is not a transit barrier.
%% In particular, do not flush streams or external monitors.
drain_lifecycle(ConnPid) ->
    with_lifecycle_fence(fun(Fence) ->
        queued_lifecycle(ConnPid, none, Fence, waiting, infinity),
        nil
    end).

with_lifecycle_fence(Callback) ->
    Fence = make_ref(),
    self() ! {gluegun_lifecycle_fence, Fence},
    try Callback(Fence)
    after
        %% Only our own marker: preserve application mail and other invocations'
        %% fences, including when a monitor DOWN or an exception ends the scan.
        receive {gluegun_lifecycle_fence, Fence} -> ok after 0 -> ok end
    end.

await_connection_up(ConnPid, Timeout) ->
    Deadline = case Timeout of
        infinity -> infinity;
        _ -> monotonic_milliseconds() + Timeout
    end,
    Monitor = erlang:monitor(process, ConnPid),
    try
        %% Exactly one finite initial observation, including at timeout zero.
        %% Its scan/scheduler cost can exceed the budget; later observations
        %% must never extend that budget or accept a late up after expiry.
        case with_lifecycle_fence(fun(Fence) ->
            queued_lifecycle(ConnPid, Monitor, Fence, waiting, infinity)
        end) of
            {up, Protocol} -> {ok, Protocol};
            {error, _} = Error -> Error;
            waiting -> await_connection_up(ConnPid, Monitor, Deadline, waiting)
        end
    after erlang:demonitor(Monitor, [flush])
    end.

%% Keep the newest queued event, rather than discarding the sole initial up
%% or letting an old up win over a later down. Gun's await_up only matches up
%% and process DOWN; Gun may stay alive through any number of retry cycles.
await_connection_up(ConnPid, Monitor, Deadline, State) ->
    case {lifecycle_remaining(Deadline), State} of
        {_, {error, _} = Error} -> Error;
        {0, _} -> {error, timeout};
        {_, {up, Protocol}} -> {ok, Protocol};
        {Remaining, waiting} ->
            receive
                {gun_up, ConnPid, Protocol} ->
                    observe_connection_up(ConnPid, Monitor, Deadline, {up, Protocol});
                {gun_down, ConnPid, _, _, _} ->
                    observe_connection_up(ConnPid, Monitor, Deadline, waiting);
                {'DOWN', Monitor, process, ConnPid, Reason} ->
                    {error, {down, Reason}}
            after Remaining -> {error, timeout}
            end
    end.

observe_connection_up(ConnPid, Monitor, Deadline, State) ->
    Observed = with_lifecycle_fence(fun(Fence) ->
        queued_lifecycle(ConnPid, Monitor, Fence, State, Deadline)
    end),
    await_connection_up(ConnPid, Monitor, Deadline, Observed).

lifecycle_remaining(infinity) -> infinity;
lifecycle_remaining(Deadline) -> max(0, Deadline - monotonic_milliseconds()).

queued_lifecycle(ConnPid, Monitor, Fence, State, Deadline) ->
    case lifecycle_remaining(Deadline) of
        0 -> {error, timeout};
        _ -> queued_lifecycle_receive(ConnPid, Monitor, Fence, State, Deadline)
    end.

queued_lifecycle_receive(ConnPid, Monitor, Fence, State, Deadline) ->
    receive
        {gun_up, ConnPid, Protocol} ->
            queued_lifecycle(ConnPid, Monitor, Fence, {up, Protocol}, Deadline);
        {gun_down, ConnPid, _, _, _} ->
            queued_lifecycle(ConnPid, Monitor, Fence, waiting, Deadline);
        {'DOWN', Monitor, process, ConnPid, Reason} when is_reference(Monitor) ->
            {error, {down, Reason}};
        {gluegun_lifecycle_fence, Fence} -> State
    end.

%% Connection is a distinct Gleam foreign type from process.Pid. Bridge only
%% that typed handle to the same reference returned by process.monitor.
%% The caller owns the monitor and its DOWN; selectors do not consume it.
monitor_connection(ConnPid) ->
    erlang:monitor(process, ConnPid).

close(ConnPid) ->
    with_normalize(connection_error, fun() ->
        case gun:close(ConnPid) of
            {error, Reason} -> {error, {error, Reason}};
            Other -> Other
        end
    end).

shutdown(ConnPid) -> with_normalize(connection_error, fun() -> gun:shutdown(ConnPid) end).

terminate(ConnPid) when is_pid(ConnPid), ConnPid =/= self(), node(ConnPid) =:= node() ->
    with_normalize(connection_error, fun() ->
        Monitor = erlang:monitor(process, ConnPid),
        try
            case is_process_alive(ConnPid) of
                false -> await_terminated(ConnPid, Monitor);
                true ->
                    case supervisor_stop(ConnPid, Monitor) of
                        dead -> ok;
                        Stop ->
                            case {Stop, is_process_alive(ConnPid)} of
                                {{stopped, ok}, false} -> ok;
                                {{stopped, {error, not_found}}, false} -> ok;
                                {timeout, _} -> exit(ConnPid, kill);
                                {Failure, _} ->
                                    logger:warning(
                                        "Gluegun connection supervisor-stop cleanup failed: ~p",
                                        [Failure]),
                                    exit(ConnPid, kill)
                            end,
                            await_terminated(ConnPid, Monitor)
                    end
            end,
            gun:flush(ConnPid),
            flush_connection_pushes(ConnPid)
        after
            erlang:demonitor(Monitor, [flush])
        end
    end);
terminate(_) ->
    {error, gleam_error({invalid_options, terminate_requires_local_connection})}.

await_terminated(ConnPid, Monitor) ->
    receive {'DOWN', Monitor, process, ConnPid, _} -> ok end.

%% gun:close/1 calls supervisor:terminate_child/2 with an infinite call timeout.
%% This budget is independent of the preceding WebSocket handshake deadline.
%% Results travel only in the private monitor's DOWN, never as late replies.
supervisor_stop(ConnPid, TargetMonitor) ->
    Caller = self(),
    Deadline = monotonic_milliseconds() + 100,
    try spawn_monitor(fun() -> stop_guardian(Caller, ConnPid) end) of
        {Guardian, Monitor} ->
            await_supervisor_stop(ConnPid, TargetMonitor, Guardian, Monitor, Caller, Deadline)
    catch error:system_limit -> {stop_failed, system_limit}
    end.

await_supervisor_stop(ConnPid, TargetMonitor, Guardian, Monitor, Caller, Deadline) ->
    try
        receive
            {'DOWN', TargetMonitor, process, ConnPid, _} -> dead;
            {'DOWN', Monitor, process, Guardian, {stop_result, Result}} ->
                {stopped, Result};
            {'DOWN', Monitor, process, Guardian, Reason} ->
                {stop_failed, Reason}
        after max(0, Deadline - monotonic_milliseconds()) ->
            timeout
        end
    after
        %% A fresh monitor also works when the result DOWN was already consumed.
        %% Wait for the guardian to reap its worker before returning on any path.
        DisposeMonitor = erlang:monitor(process, Guardian),
        Guardian ! {dispose, Caller},
        receive {'DOWN', DisposeMonitor, process, Guardian, _} -> ok end,
        erlang:demonitor(DisposeMonitor, [flush]),
        erlang:demonitor(Monitor, [flush])
    end.

%% A monitor alone cannot interrupt a worker blocked inside gun:close. The
%% guardian stays responsive and explicitly kills/reaps its linked, non-trapping
%% worker on caller death (including normal exits) or timeout. No caller flags
%% or links are changed. If the guardian itself crashes, its link kills the worker.
stop_guardian(Caller, ConnPid) ->
    process_flag(trap_exit, true),
    CallerMonitor = erlang:monitor(process, Caller),
    Worker = spawn_link(fun() ->
        Result = try gun:close(ConnPid)
        catch Class:Reason:Stack -> {exception, Class, Reason, Stack}
        end,
        exit({stop_result, Result})
    end),
    receive
        {'EXIT', Worker, Result} -> exit(Result);
        {'DOWN', CallerMonitor, process, Caller, _} -> dispose_stop_worker(Worker);
        {dispose, Caller} -> dispose_stop_worker(Worker)
    end.

dispose_stop_worker(Worker) ->
    exit(Worker, kill),
    receive {'EXIT', Worker, _} -> ok end.

%% Gun 2.1 through 2.8 flush matches an eight-field push, but emits seven fields.
flush_connection_pushes(ConnPid) ->
    receive
        {gun_push, ConnPid, _, _, _, _, _} -> flush_connection_pushes(ConnPid)
    after 0 ->
        ok
    end.

request(ConnPid, Method, Path, Headers, Body, Options) ->
    try
        MethodBin = validate_request_method(Method),
        PathBin = validate_request_path(Path),
        HeadersOut = validate_request_headers(Headers),
        BodyOut = validate_byte_payload(Body),
        GunOptions = request_options_to_gun(Options),
        with_normalize(stream_erlang, fun() ->
            {ok, gun:request(ConnPid, MethodBin, PathBin, HeadersOut, BodyOut, GunOptions)}
        end)
    catch
        error:{invalid_payload, Reason}:_Stack ->
            {error, gleam_error({invalid_options, {payload, Reason}})};
        error:{invalid_options, Reason}:_Stack -> {error, gleam_error({invalid_options, Reason})};
        Class:Reason:_Stack -> {error, gleam_error({erlang_error, {Class, Reason}})}
    end.

headers(ConnPid, Method, Path, Headers, Options) ->
    try
        MethodBin = validate_request_method(Method),
        PathBin = validate_request_path(Path),
        HeadersOut = validate_request_headers(Headers),
        case lists:keymember(<<"content-length">>, 1, HeadersOut) of
            true -> error({invalid_options, {request, streaming_content_length}});
            false -> ok
        end,
        GunOptions = request_options_to_gun(Options),
        with_normalize(stream_erlang, fun() ->
            {ok, gun:headers(ConnPid, MethodBin, PathBin, HeadersOut, GunOptions)}
        end)
    catch
        error:{invalid_options, Reason}:_Stack -> {error, gleam_error({invalid_options, Reason})};
        Class:Reason:_Stack -> {error, gleam_error({erlang_error, {Class, Reason}})}
    end.

data(ConnPid, StreamRef, Fin, Data) ->
    try
        DataOut = validate_byte_payload(Data),
        with_normalize(stream, fun() ->
            gun:data(ConnPid, StreamRef, fin_to_gun(Fin), DataOut)
        end)
    catch
        error:{invalid_payload, Reason}:_Stack ->
            {error, gleam_error({invalid_options, {payload, Reason}})}
    end.

await(ConnPid, StreamRef, Timeout) ->
    case await_raw(ConnPid, StreamRef, Timeout) of
        {ok, Message} -> safe_decode_message(Message);
        {error, _} = Error -> Error
    end.

%% The collecting client ignores valid pushes and cleans their streams.
%% Preserve malformed pushes' handles before decoding returns only an error.
%% Low-level await deliberately leaves lifecycle decisions to its caller.
client_await(ConnPid, StreamRef, Timeout) ->
    case await_raw(ConnPid, StreamRef, Timeout) of
        {ok, {push, Child, _, _, _} = Message} ->
            Decoded = safe_decode_message(Message),
            case Decoded of
                {error, _} ->
                    case valid_stream_ref(Child) of
                        true -> cleanup_stream(ConnPid, Child);
                        false -> ok
                    end;
                {ok, _} -> ok
            end,
            Decoded;
        {ok, Message} -> safe_decode_message(Message);
        {error, _} = Error -> Error
    end.

await_raw(ConnPid, StreamRef, Timeout) ->
    with_normalize(stream_erlang, fun() ->
        {ok, gun:await(ConnPid, StreamRef, timeout_to_gun(Timeout))}
    end).

await_body(ConnPid, StreamRef, Timeout) ->
    with_normalize(stream_erlang, fun() ->
        {Deadline, PollAtZero} = case timeout_to_gun(Timeout) of
            infinity -> {infinity, false};
            Milliseconds -> {monotonic_milliseconds() + Milliseconds, Milliseconds =:= 0}
        end,
        Monitor = erlang:monitor(process, ConnPid),
        try await_body_receive(ConnPid, StreamRef, Monitor, Deadline, [], PollAtZero)
        after erlang:demonitor(Monitor, [flush])
        end
    end).

await_body_receive(ConnPid, StreamRef, Monitor, Deadline, Chunks, PollAtZero) ->
    Remaining = lifecycle_remaining(Deadline),
    case {PollAtZero, Remaining} of
        {false, 0} -> {error, timeout};
        _ -> await_body_message(ConnPid, StreamRef, Monitor, Deadline, Chunks, PollAtZero)
    end.

await_body_message(ConnPid, StreamRef, Monitor, Deadline, Chunks, PollAtZero) ->
    receive
        {gun_data, ConnPid, StreamRef, nofin, Data} ->
            Chunk = <<Data/binary>>,
            await_body_receive(ConnPid, StreamRef, Monitor, Deadline, [Chunk | Chunks], false);
        {gun_data, ConnPid, StreamRef, fin, Data} ->
            body_result(Deadline, PollAtZero,
                fun() -> {ok, iolist_to_binary(lists:reverse([<<Data/binary>> | Chunks]))} end);
        {gun_trailers, ConnPid, StreamRef, _Trailers} ->
            body_result(Deadline, PollAtZero,
                fun() -> {ok, iolist_to_binary(lists:reverse(Chunks))} end);
        {gun_error, ConnPid, StreamRef, Reason} ->
            body_result(Deadline, PollAtZero, fun() -> {error, {stream_error, Reason}} end);
        {gun_error, ConnPid, Reason} ->
            body_result(Deadline, PollAtZero, fun() -> {error, {connection_error, Reason}} end);
        {'DOWN', Monitor, process, ConnPid, Reason} ->
            body_result(Deadline, PollAtZero, fun() -> {error, {down, Reason}} end)
    after lifecycle_remaining(Deadline) ->
        {error, timeout}
    end.

body_result(Deadline, PollAtZero, Result) ->
    case {PollAtZero, lifecycle_remaining(Deadline)} of
        {false, 0} -> {error, timeout};
        _ -> Result()
    end.

cancel(ConnPid, StreamRef) ->
    with_normalize(stream, fun() ->
        gun:cancel(ConnPid, StreamRef)
    end).

cleanup_stream(ConnPid, StreamRef) ->
    cleanup_streams(ConnPid, [StreamRef], #{}, {ok, nil}).

%% Result(Nil, GluegunError). After successful collection, cancel only queued
%% promises and their descendants, never the parent (even through a cycle).
%% Preserve parent response messages, other streams and application mail.
%% Like drain_stream, this immediate scan is not a barrier for late promises.
cleanup_promises(ConnPid, StreamRef) ->
    Promised = drain_promises(StreamRef, []),
    cleanup_streams(ConnPid, Promised, #{StreamRef => true}, {ok, nil}).

drain_promises(StreamRef, Promised) ->
    receive
        {gun_push, _, StreamRef, Child, _, _, _} ->
            drain_promises(StreamRef, promised_stream(Child, Promised));
        {gun_push, _, StreamRef, Child, _, _, _, _} ->
            drain_promises(StreamRef, promised_stream(Child, Promised))
    after 0 -> lists:reverse(Promised)
    end.

promised_stream(Child, Promised) ->
    case valid_stream_ref(Child) of
        true -> [Child | Promised];
        false -> Promised
    end.

cleanup_streams(_ConnPid, [], _Seen, Result) -> Result;
cleanup_streams(ConnPid, [StreamRef | Rest], Seen, Result) ->
    case is_map_key(StreamRef, Seen) of
        true -> cleanup_streams(ConnPid, Rest, Seen, Result);
        false ->
            {Current, Promised} = cleanup_one_stream(ConnPid, StreamRef),
            cleanup_streams(ConnPid, Promised ++ Rest,
                Seen#{StreamRef => true}, first_cleanup_error(Result, Current))
    end.

cleanup_one_stream(ConnPid, StreamRef) ->
    Cancel = cancel(ConnPid, StreamRef),
    Drain = with_normalize(stream, fun() -> {ok, drain_stream(StreamRef, [])} end),
    lists:foreach(fun
        ({error, Reason}) ->
            logger:warning("Gluegun HTTP failed-stream cleanup failed: ~p", [Reason]);
        ({ok, _}) -> ok
    end, [Cancel, Drain]),
    case Drain of
        {ok, Promised} -> {Cancel, Promised};
        {error, _} -> {first_cleanup_error(Cancel, Drain), []}
    end.

first_cleanup_error({error, _} = Error, _) -> Error;
first_cleanup_error({ok, nil}, Result) -> Result.

%% Do not call gun:flush here: versions that match PUSH_PROMISE discard the
%% only handle with which we can cancel its unfinished response. Gun 2.2 also
%% mismatches the emitted seven-field push with an eight-field flush pattern.
%% Like Gun's stream flush, this is a caller-mailbox, zero-time drain, not a
%% barrier against future messages. Stream refs are unique; matching by ref
%% preserves connection events and other streams even when cancellation fails.
drain_stream(StreamRef, Promised) ->
    receive
        {gun_push, _, StreamRef, Child, _, _, _} ->
            drain_stream(StreamRef, promised_stream(Child, Promised));
        {gun_push, _, StreamRef, Child, _, _, _, _} ->
            drain_stream(StreamRef, promised_stream(Child, Promised));
        {gun_inform, _, StreamRef, _, _} -> drain_stream(StreamRef, Promised);
        {gun_response, _, StreamRef, _, _, _} -> drain_stream(StreamRef, Promised);
        {gun_data, _, StreamRef, _, _} -> drain_stream(StreamRef, Promised);
        {gun_trailers, _, StreamRef, _} -> drain_stream(StreamRef, Promised);
        {gun_error, _, StreamRef, _} -> drain_stream(StreamRef, Promised);
        {gun_tunnel_up, _, StreamRef, _} -> drain_stream(StreamRef, Promised);
        {gun_upgrade, _, StreamRef, _, _} -> drain_stream(StreamRef, Promised);
        {gun_ws, _, StreamRef, _} -> drain_stream(StreamRef, Promised)
    after 0 -> lists:reverse(Promised)
    end.

update_flow(ConnPid, StreamRef, Increment) ->
    with_normalize(stream, fun() ->
        gun:update_flow(ConnPid, StreamRef, Increment)
    end).

flush(ConnPid) -> with_normalize(connection_error, fun() ->
    gun:flush(ConnPid),
    flush_connection_pushes(ConnPid)
end).

%% Unlike gun:await, observe gun_down even when Gun remains alive to retry.
%% Only the selected connection/stream is consumed. The temporary monitor is
%% always removed, including its raced DOWN message.
ws_await(ConnPid, StreamRef, Timeout) ->
    try ws_await_message(ConnPid, StreamRef, timeout_to_gun(Timeout))
    catch
        error:{invalid_options, Reason}:_Stack ->
            {error, gleam_error({invalid_options, Reason})};
        Class:Reason:_Stack ->
            {error, gleam_error({erlang_error, {Class, Reason}})}
    end.

ws_await_message(ConnPid, StreamRef, Timeout) ->
    Monitor = erlang:monitor(process, ConnPid),
    try
        receive
            {gun_ws, ConnPid, StreamRef, Frame} -> safe_decode_message({ws, Frame});
            {gun_upgrade, ConnPid, StreamRef, Protocols, Headers} ->
                safe_decode_message({upgrade, Protocols, Headers});
            {gun_inform, ConnPid, StreamRef, Status, Headers} ->
                safe_decode_message({inform, Status, Headers});
            {gun_response, ConnPid, StreamRef, Fin, Status, Headers} ->
                safe_decode_message({response, Fin, Status, Headers});
            {gun_data, ConnPid, StreamRef, Fin, Data} ->
                safe_decode_message({data, Fin, Data});
            {gun_trailers, ConnPid, StreamRef, Headers} ->
                safe_decode_message({trailers, Headers});
            {gun_push, ConnPid, StreamRef, NewStreamRef, Method, URI, Headers} ->
                safe_decode_message({push, NewStreamRef, Method, URI, Headers});
            {gun_error, ConnPid, StreamRef, Reason} ->
                {error, gleam_error({stream_error, Reason})};
            {gun_error, ConnPid, Reason} ->
                {error, gleam_error({connection_error, Reason})};
            {gun_down, ConnPid, _, Reason, _} ->
                {error, gleam_error({connection_down, Reason})};
            {'DOWN', Monitor, process, ConnPid, Reason} ->
                {error, gleam_error({connection_down, Reason})}
        after Timeout ->
            {error, timeout}
        end
    after erlang:demonitor(Monitor, [flush])
    end.

%% Gun 2.8 stores an upgrade stream as a WebSocket record, so cancellation and
%% update_flow cannot reliably find it by its public reference. Wait for the
%% actual response terminal instead; the stream_info call only orders Gun's
%% sends after that terminal, it does not establish terminality.
ws_cleanup_rejection(ConnPid, StreamRef, Fin) ->
    with_normalize(stream_erlang, fun() ->
        Deadline = monotonic_milliseconds() + 1000,
        Monitor = erlang:monitor(process, ConnPid),
        try
            Result = case ws_rejection_terminal(ConnPid, StreamRef, Fin, Monitor, Deadline) of
                ok -> ws_rejection_barrier(ConnPid, StreamRef, Deadline);
                {error, _} = Error -> Error
            end,
            ws_rejection_first_error(Result,
                ws_rejection_drain(ConnPid, StreamRef, Deadline, ok))
        after erlang:demonitor(Monitor, [flush])
        end
    end).

ws_rejection_terminal(_, _, fin, _, _) -> ok;
ws_rejection_terminal(ConnPid, StreamRef, no_fin, Monitor, Deadline) ->
    case lifecycle_remaining(Deadline) of
        0 -> {error, timeout};
        Remaining ->
            receive
                {gun_data, ConnPid, StreamRef, fin, _} -> ok;
                {gun_data, ConnPid, StreamRef, nofin, _} ->
                    ws_rejection_terminal(ConnPid, StreamRef, no_fin, Monitor, Deadline);
                {gun_trailers, ConnPid, StreamRef, _} -> ok;
                {gun_error, ConnPid, StreamRef, Reason} -> {error, {stream_error, Reason}};
                {'DOWN', Monitor, process, ConnPid, Reason} -> {error, {connection_down, Reason}}
            after Remaining -> {error, timeout}
            end
    end.

ws_rejection_barrier(ConnPid, StreamRef, Deadline) ->
    case lifecycle_remaining(Deadline) of
        0 -> {error, timeout};
        Remaining ->
            try gen_statem:call(ConnPid, {stream_info, StreamRef}, Remaining) of
                {ok, _} -> ok;
                {error, Reason} -> {error, {connection_down, Reason}}
            catch
                exit:{timeout, _} -> {error, timeout};
                exit:{calling_self, _} -> {error, {erlang_error, calling_self}};
                exit:{Reason, {gen_statem, call, _}} -> {error, {connection_down, Reason}}
            end
    end.

ws_rejection_drain(ConnPid, StreamRef, Deadline, Result) ->
    case lifecycle_remaining(Deadline) of
        0 -> ws_rejection_first_error(Result, {error, timeout});
        _ ->
            receive
                {gun_data, ConnPid, StreamRef, _, _} ->
                    ws_rejection_drain(ConnPid, StreamRef, Deadline, Result);
                {gun_trailers, ConnPid, StreamRef, _} ->
                    ws_rejection_drain(ConnPid, StreamRef, Deadline, Result);
                {gun_response, ConnPid, StreamRef, _, _, _} ->
                    ws_rejection_drain(ConnPid, StreamRef, Deadline, Result);
                {gun_inform, ConnPid, StreamRef, _, _} ->
                    ws_rejection_drain(ConnPid, StreamRef, Deadline, Result);
                {gun_error, ConnPid, StreamRef, Reason} ->
                    ws_rejection_drain(ConnPid, StreamRef, Deadline,
                        ws_rejection_first_error(Result, {error, {stream_error, Reason}}))
            after 0 -> Result
            end
    end.

ws_rejection_first_error({error, _} = Error, _) -> Error;
ws_rejection_first_error(ok, Result) -> Result.

ws_upgrade(ConnPid, Path, Headers, WsOptions) ->
    try
        GunOpts = ws_options_to_gun(WsOptions),
        PathBin = validate_request_path(Path),
        HeadersOut = validate_request_headers(Headers, websocket),
        with_normalize(stream_erlang, fun() ->
            try
                case gun:ws_upgrade(ConnPid, PathBin, HeadersOut, GunOpts) of
                    {error, {options, {ws, Opt}}} ->
                        {error, {invalid_options, {ws, invalid_ws_opt_name(Opt)}}};
                    {error, {options, Reason}} ->
                        {error, {invalid_options, Reason}};
                    StreamRef ->
                        {ok, StreamRef}
                end
            catch
                error:{options, {ws, Opt1}}:_Stack ->
                    {error, {invalid_options, {ws, invalid_ws_opt_name(Opt1)}}};
                error:{badmatch, {error, {options, {ws, Opt2}}}}:_Stack ->
                    {error, {invalid_options, {ws, invalid_ws_opt_name(Opt2)}}}
            end
        end)
    catch
        error:{invalid_options, Reason}:_Stack -> {error, gleam_error({invalid_options, Reason})};
        Class:Reason:_Stack -> {error, gleam_error({erlang_error, {Class, Reason}})}
    end.

ws_send(ConnPid, StreamRef, Frames) ->
    try
        GunFrames = [gleam_frame_to_gun(Frame) || Frame <- Frames],
        validate_ws_frame_order(GunFrames),
        with_normalize(stream_erlang, fun() ->
            gun:ws_send(ConnPid, StreamRef, GunFrames)
        end)
    catch
        error:{invalid_payload, non_byte_aligned}:_Stack ->
            {error, gleam_error({invalid_message, {invalid_frame, non_byte_aligned_payload}})};
        error:{invalid_frame, Reason}:_Stack ->
            {error, gleam_error({invalid_message, {invalid_frame, Reason}})};
        Class:Reason:_Stack -> {error, gleam_error({erlang_error, {Class, Reason}})}
    end.

validate_ws_frame_order([]) -> ok;
validate_ws_frame_order([_]) -> ok;
validate_ws_frame_order([close | _]) ->
    error({invalid_frame, close_not_last});
validate_ws_frame_order([{close, _, _} | _]) ->
    error({invalid_frame, close_not_last});
validate_ws_frame_order([_ | Rest]) ->
    validate_ws_frame_order(Rest).

%% Forward a value unchanged. Used to build the opaque `HandlerOptions` term
%% Gun passes to a WebSocket protocol handler module as `user_opts`.
identity(Value) -> Value.

%% Receiver-owned state: peer-close flag and delivered default-handler frames.
%% gun_ws_h decrements credit exactly once for each delivered gun_ws message,
%% including completed fragmented messages and visible ping/pong frames.
ws_peer_close() -> atomics:new(2, []).

ws_record_peer_close({ok, Frame} = Result, PeerClose)
    when Frame =:= close; element(1, Frame) =:= close_with_reason ->
    atomics:add(PeerClose, 2, 1),
    atomics:put(PeerClose, 1, 1),
    Result;
ws_record_peer_close({ok, _} = Result, PeerClose) ->
    atomics:add(PeerClose, 2, 1),
    Result;
ws_record_peer_close(Result, _) -> Result.

%% Only a frame belonging to this receiver contributes delivered-frame credit
%% or peer-close state. The Envelope is already a typed, decoded Gleam value.
ws_record_envelope({envelope, ConnPid, StreamRef, {web_socket, Frame}},
        ConnPid, StreamRef, PeerClose) ->
    ws_record_peer_close({ok, Frame}, PeerClose);
ws_record_envelope(_, _, _, _) ->
    {error, gleam_error({invalid_message, websocket_envelope_source_or_message})}.

%% Both callbacks are receiver-owned, zero-argument Gleam functions. Keep the
%% normal cleanup outside the protected expression: only callback exceptions
%% trigger best-effort cleanup, never a second attempt after cleanup itself fails.
ws_with_cleanup(Callback, Cleanup) ->
    Result = try Callback()
    catch Class:Reason:Stack ->
        try Cleanup()
        catch _:_ -> ok
        end,
        erlang:raise(Class, Reason, Stack)
    end,
    {Result, Cleanup()}.

ws_close(ConnPid, StreamRef, Timeout, PeerClose)
    when is_pid(ConnPid), ConnPid =/= self(), node(ConnPid) =:= node() ->
    try ws_close_validated(ConnPid, StreamRef, ws_close_timeout(Timeout), PeerClose)
    catch
        error:{invalid_options, Reason}:_Stack ->
            {error, gleam_error({invalid_options, Reason})}
    end;
ws_close(_, _, _, _) ->
    {error, gleam_error({invalid_options, terminate_requires_local_connection})}.

ws_close_validated(ConnPid, StreamRef, Timeout, PeerClose) ->
    Handshake = with_normalize(connection_error, fun() ->
        case is_process_alive(ConnPid) of
            false -> ok;
            true ->
                Monitor = erlang:monitor(process, ConnPid),
                try
                    Deadline = erlang:monotonic_time(millisecond) + Timeout,
                    %% Reimburse all frames already consumed by this receiver.
                    %% Coalesced input can drive Gun's credit below zero, so a
                    %% single wake-up credit is not sufficient.
                    ws_restore_credit(ConnPid, StreamRef, atomics:exchange(PeerClose, 2, 0)),
                    case ws_send(ConnPid, StreamRef, [close]) of
                        {ok, nil} ->
                            ws_await_close(ConnPid, StreamRef, Monitor, Deadline, PeerClose);
                        {error, Error} -> {typed_error, Error}
                    end
                after
                    erlang:demonitor(Monitor, [flush])
                end
        end
    end),
    Cleanup = terminate(ConnPid),
    case Handshake of
        {ok, nil} -> Cleanup;
        {error, _} -> Handshake
    end.

ws_close_timeout(infinity) -> 5000;
ws_close_timeout(Timeout) -> timeout_to_gun(Timeout).

ws_restore_credit(_, _, 0) -> ok;
ws_restore_credit(ConnPid, StreamRef, Count) ->
    gun:update_flow(ConnPid, StreamRef, Count).

ws_await_close(ConnPid, StreamRef, Monitor, Deadline, PeerClose) ->
    Remaining = max(0, Deadline - erlang:monotonic_time(millisecond)),
    receive
        {gun_ws, ConnPid, StreamRef, Frame} ->
            %% Every drained message represents one consumed credit. Restore
            %% each one, even when many came from the same transport packet.
            ws_restore_credit(ConnPid, StreamRef, 1),
            case safe_decode_message({ws, Frame}) of
                {ok, {web_socket, Close}} when Close =:= close;
                    element(1, Close) =:= close_with_reason ->
                    atomics:put(PeerClose, 1, 1),
                    ws_continue_close(ConnPid, StreamRef, Monitor, Deadline, PeerClose);
                {ok, {web_socket, _}} ->
                    ws_continue_close(ConnPid, StreamRef, Monitor, Deadline, PeerClose);
                {error, Error} -> {typed_error, Error}
            end;
        {gun_down, ConnPid, _, normal, _} ->
            %% Gun also uses 'normal' for its own closing timeout.
            case atomics:get(PeerClose, 1) of
                1 -> ok;
                0 -> {error, timeout}
            end;
        {gun_down, ConnPid, _, Reason, _} ->
            {error, {connection_down, Reason}};
        {gun_error, ConnPid, StreamRef, Reason} ->
            {error, {stream_error, Reason}};
        {gun_error, ConnPid, Reason} ->
            {error, {connection_error, Reason}};
        {'DOWN', Monitor, process, ConnPid, Reason} ->
            {error, {connection_down, Reason}}
    after Remaining ->
        {error, timeout}
    end.

ws_continue_close(ConnPid, StreamRef, Monitor, Deadline, PeerClose) ->
    case erlang:monotonic_time(millisecond) >= Deadline of
        true -> {error, timeout};
        false -> ws_await_close(ConnPid, StreamRef, Monitor, Deadline, PeerClose)
    end.

with_normalize(Tag, Fun) ->
    try Fun() of
        ok -> {ok, nil};
        {ok, _} = Result -> Result;
        {typed_error, Error} -> {error, Error};
        {error, timeout} -> {error, timeout};
        {error, Reason} -> {error, gleam_error(normalize_error(Tag, Reason))};
        Other -> {error, gleam_error(normalize_error(Tag, Other))}
    catch
        Class:Reason:_Stack -> {error, gleam_error(caught_error(Tag, Class, Reason))}
    end.

caught_error(_Tag, error, {invalid_options, _} = Reason) -> Reason;
caught_error(connection, Class, Reason) -> {erlang_error, {Class, Reason}};
caught_error(connection_error, Class, Reason) -> {connection_error, {Class, Reason}};
caught_error(stream, Class, Reason) -> {stream_error, {Class, Reason}};
caught_error(stream_erlang, Class, Reason) -> {erlang_error, {Class, Reason}}.

normalize_error(_Tag, {options, Reason}) -> {invalid_options, Reason};
normalize_error(_Tag, {down, Reason}) -> {connection_down, Reason};
normalize_error(_Tag, {invalid_options, _} = Error) -> Error;
normalize_error(_Tag, {connection_down, _} = Error) -> Error;
normalize_error(_Tag, {connection_error, _} = Error) -> Error;
normalize_error(_Tag, {stream_error, _} = Error) -> Error;
normalize_error(_Tag, {invalid_message, _} = Error) -> Error;
normalize_error(_Tag, {decode_error, _} = Error) -> Error;
normalize_error(_Tag, {erlang_error, _} = Error) -> Error;
normalize_error(connection, Reason) -> normalize_connection_error(Reason);
normalize_error(connection_error, Reason) -> normalize_connection_error(Reason);
normalize_error(stream, Reason) -> normalize_stream_error(Reason);
normalize_error(stream_erlang, Reason) -> normalize_stream_error(Reason).

%% Build the Erlang representation of a Gleam `gluegun/error.GluegunError`.
%% Reasons are rendered with the same `gleam/string.inspect` used everywhere
%% else in the package, so error text is identical on both sides.
gleam_error(timeout) -> timeout;
gleam_error({connection_down, Reason}) -> {connection_down, inspect(Reason)};
gleam_error({connection_error, Reason}) -> {connection_error, inspect(Reason)};
gleam_error({stream_error, Reason}) -> {stream_error, inspect(Reason)};
gleam_error({invalid_options, Reason}) -> {invalid_options, inspect(Reason)};
gleam_error({invalid_message, Reason}) -> {invalid_message, inspect(Reason)};
gleam_error({decode_error, Reason}) -> {decode_error, inspect(Reason)};
gleam_error({unsupported_feature, Reason}) -> {unsupported_feature, inspect(Reason)};
gleam_error({erlang_error, Reason}) -> {erlang_error, inspect(Reason)};
gleam_error(Other) -> {erlang_error, inspect(Other)}.

inspect(Reason) -> gleam@string:inspect(Reason).

%% Convert a Gleam Frame (compiled Erlang tagged tuple) to a Gun frame term.
%% Gleam compiles:
%%   Text(S)               -> {text, S}
%%   Binary(B)             -> {binary, B}
%%   Close                 -> close  (zero-arg atom)
%%   CloseWithReason(C, R) -> {close_with_reason, C, R}
%%   Ping(B)               -> {ping, B}
%%   Pong(B)               -> {pong, B}
gleam_frame_to_gun({text, Data}) -> {text, validate_text_frame_data(Data)};
gleam_frame_to_gun({binary, Data}) -> {binary, validate_byte_payload(Data)};
gleam_frame_to_gun(close) -> close;
gleam_frame_to_gun({close_with_reason, Code, Reason}) ->
    validate_close_code(Code),
    ValidReason = validate_control_frame_data(close, validate_byte_payload(Reason), 123),
    case validate_utf8(ValidReason) of
        {ok, Text} -> {close, Code, Text};
        {error, invalid_utf8} -> error({invalid_frame, {close, invalid_utf8}})
    end;
gleam_frame_to_gun({ping, Data}) ->
    {ping, validate_control_frame_data(ping, validate_byte_payload(Data), 125)};
gleam_frame_to_gun({pong, Data}) ->
    {pong, validate_control_frame_data(pong, validate_byte_payload(Data), 125)};
gleam_frame_to_gun(Other) -> error({invalid_frame, Other}).

validate_byte_payload(Data) when is_binary(Data) -> Data;
validate_byte_payload(_Data) -> error({invalid_payload, non_byte_aligned}).

validate_control_frame_data(_Tag, Data, Limit) when is_binary(Data), byte_size(Data) =< Limit ->
    Data;
validate_control_frame_data(Tag, Data, Limit) when is_binary(Data) ->
    error({invalid_frame, {Tag, {payload_too_large, byte_size(Data), Limit}}});
validate_control_frame_data(Tag, _Data, _Limit) ->
    error({invalid_frame, {Tag, non_byte_aligned_payload}}).

validate_close_code(Code) when is_integer(Code),
    ((Code >= 1000 andalso Code =< 1003) orelse
     (Code >= 1007 andalso Code =< 1014) orelse
     (Code >= 3000 andalso Code =< 4999)) ->
    ok;
validate_close_code(Code) ->
    error({invalid_frame, {close, {invalid_code, Code}}}).

validate_text_frame_data(Data) ->
    case validate_utf8(Data) of
        {ok, ValidText} -> ValidText;
        {error, invalid_utf8} -> error({invalid_frame, {text, invalid_utf8}})
    end.

validate_utf8(IoData) ->
    case unicode:characters_to_binary(IoData, utf8, utf8) of
        ValidText when is_binary(ValidText) -> {ok, ValidText};
        {error, _Encoded, _Rest} -> {error, invalid_utf8};
        {incomplete, _Encoded, _Rest} -> {error, invalid_utf8}
    end.

normalize_host(Host) when is_binary(Host) ->
    normalize_host(unicode:characters_to_list(Host));
normalize_host(Host) when is_list(Host) ->
    %% Gun recognizes IP origins by their tuple representation. Leaving text
    %% here would reintroduce numeric SNI and leave IPv6 authorities unbracketed.
    case inet:parse_address(strip_ipv6_brackets(Host)) of
        {ok, Address} -> Address;
        {error, _} -> Host
    end;
normalize_host(Host) -> Host.

%% --- Connection options -----------------------------------------------------
%%
%% `Options` is a Gleam `List(gluegun/connection.ConnectOption)`.

connect_options_to_gun(Options) when is_list(Options) ->
    resolve_auto_transport(lists:foldl(fun connect_option_to_gun/2, #{}, Options));
connect_options_to_gun(Options) ->
    error({invalid_options, Options}).

%% Resolve Auto before consulting TLS dependencies. Explicit TLS options,
%% including an empty list, are already resolved by option-only conversion.
prepare_connect_options(Host, Port, Options) ->
    prepare_connect_options(Host, Port, Options, #{}).

prepare_connect_options(Host, Port, Options, Deps) ->
    GunOptions = connect_options_to_gun(Options),
    Resolved = case maps:is_key(transport, GunOptions) of
        true -> GunOptions;
        false when Port =:= 443 -> GunOptions#{transport => tls};
        false -> GunOptions#{transport => tcp}
    end,
    Prepared = case {maps:get(transport, Resolved), maps:find(protocols, Resolved)} of
        {_, {ok, []}} ->
            error({invalid_options, {protocols, []}});
        {tcp, {ok, [First | _]}} ->
            %% TCP has no negotiation: Gun requires exactly one protocol.
            %% Keep omission intact so Gun retains its default HTTP/1 path.
            Resolved#{protocols => [First]};
        _ ->
            %% TLS needs the complete preference list for negotiation.
            Resolved
    end,
    apply_secure_tls_defaults(Host, preserve_tls_protocol_order(Prepared), Deps).

%% Gun 2.1 through the locked 2.8 builds ALPN with a prepending fold in
%% ensure_tls_opts/3. Compensate only for explicit lists after resolving TLS:
%% TCP protocol selection and Gun's omitted-protocol defaults stay untouched.
preserve_tls_protocol_order(#{transport := tls, protocols := Protocols} = GunOptions) ->
    GunOptions#{protocols => lists:reverse(Protocols)};
preserve_tls_protocol_order(GunOptions) ->
    GunOptions.

%% Option-only conversion leaves Auto (`transport_option, auto`) unresolved.
%% Port-aware preparation then selects TLS on 443 and TCP elsewhere, matching
%% Gun's default. Leaving configured `tls_opts` unresolved would silently
%% discard the caller's TLS intent on non-443 ports.
%%
%% When TLS options were explicitly configured (`tls_opts` present) and the
%% transport is still unresolved, the caller has stated TLS intent, so force
%% `transport => tls` regardless of port. Auto connections without TLS
%% options remain unresolved until port-aware preparation, which preserves
%% Gun's ordinary Auto behavior before applying secure TLS defaults.
resolve_auto_transport(GunOptions) ->
    case {maps:is_key(transport, GunOptions), maps:is_key(tls_opts, GunOptions)} of
        {false, true} -> GunOptions#{transport => tls};
        _ -> GunOptions
    end.

connect_option_to_gun({transport_option, auto}, GunOptions) -> GunOptions;
connect_option_to_gun({transport_option, tcp}, GunOptions) -> GunOptions#{transport => tcp};
connect_option_to_gun({transport_option, tls}, GunOptions) -> GunOptions#{transport => tls};
connect_option_to_gun({protocols_option, Protocols}, GunOptions) ->
    GunOptions#{protocols => [protocol_to_gun(Protocol) || Protocol <- Protocols]};
connect_option_to_gun({retry_option, {retry_count, Count}}, GunOptions)
    when is_integer(Count), Count >= 0 ->
    GunOptions#{retry => Count};
connect_option_to_gun({retry_option, Value}, _GunOptions) ->
    error({invalid_options, {retry, Value}});
connect_option_to_gun({connect_timeout_option, Timeout}, GunOptions) ->
    GunOptions#{connect_timeout => timeout_to_gun(Timeout)};
connect_option_to_gun({address_family_option, Family}, GunOptions) ->
    %% Keep Gun's socket defaults when adding the family selection.
    GunOptions#{tcp_opts => [address_family_to_gun(Family),
        {send_timeout, 15000}, {send_timeout_close, true}]};
connect_option_to_gun({domain_lookup_timeout_option, Timeout}, GunOptions) ->
    GunOptions#{domain_lookup_timeout => timeout_to_gun(Timeout)};
connect_option_to_gun({tls_handshake_timeout_option, Timeout}, GunOptions) ->
    GunOptions#{tls_handshake_timeout => timeout_to_gun(Timeout)};
connect_option_to_gun({websocket_keepalive_option, Timeout}, GunOptions) ->
    %% Gun starts protocol timers from the original connection options, not
    %% the map passed to ws_upgrade. Preserve any other WebSocket defaults.
    WsOptions = maps:get(ws_opts, GunOptions, #{}),
    GunOptions#{ws_opts => WsOptions#{keepalive => timeout_to_gun(Timeout)}};
connect_option_to_gun({tls_option, TlsSettings}, GunOptions) ->
    GunOptions#{tls_opts => tls_settings_to_gun(TlsSettings)}.

address_family_to_gun(ipv4) -> inet;
address_family_to_gun(ipv6) -> inet6;
address_family_to_gun(Value) -> error({invalid_options, {address_family, Value}}).

request_options_to_gun(Options) ->
    lists:foldl(fun
        ({initial_flow, Credit}, Acc) when is_integer(Credit), Credit > 0 ->
            Acc#{flow => Credit};
        (Value, _) ->
            error({invalid_options, {request_option, Value}})
    end, #{}, Options).

%% --- TLS options ------------------------------------------------------------
%%
%% `TlsSettings` is a Gleam `List(gluegun/tls.TlsSetting)`.

tls_settings_to_gun(TlsSettings) when is_list(TlsSettings) ->
    [tls_setting_to_gun(Setting) || Setting <- TlsSettings].

tls_setting_to_gun({verify_setting, Verify}) -> {verify, Verify};
tls_setting_to_gun({versions_setting, Versions}) ->
    {versions, [tls_version_to_gun(Version) || Version <- Versions]};
tls_setting_to_gun({ciphers_setting, Ciphers}) ->
    {ciphers, [unicode_value_to_list(Cipher) || Cipher <- Ciphers]};
tls_setting_to_gun({cacerts_setting, CACerts}) ->
    {cacerts, [iolist_to_binary(CACert) || CACert <- CACerts]};
tls_setting_to_gun({cacertfile_setting, Path}) -> {cacertfile, file_name_to_gun(Path)};
tls_setting_to_gun({certfile_setting, Path}) -> {certfile, file_name_to_gun(Path)};
tls_setting_to_gun({keyfile_setting, Path}) -> {keyfile, file_name_to_gun(Path)};
tls_setting_to_gun({server_name_indication_setting, Value}) ->
    {server_name_indication, server_name_indication_to_gun(Value)};
tls_setting_to_gun({depth_setting, Depth}) -> {depth, Depth}.

tls_version_to_gun(tls_v12) -> 'tlsv1.2';
tls_version_to_gun(tls_v13) -> 'tlsv1.3'.

server_name_indication_to_gun(disable) -> disable;
server_name_indication_to_gun({server_name, Hostname}) -> unicode_value_to_list(Hostname).

%% --- Secure TLS defaults ----------------------------------------------------
%%
%% When a connection uses resolved TLS (transport `tls`), fill in any TLS
%% option fields the caller did not set with a secure baseline: peer +
%% hostname verification, the OS trust store, SNI from the target host,
%% TLS 1.2/1.3, and a hostname match function.
%%
%% User-supplied `tls_opts` always win — the merge is "add only missing
%% keys". If the caller explicitly sets `verify => verify_none` we skip the
%% rest of the baseline (no system roots, no hostname checks).

apply_secure_tls_defaults(Host, GunOptions) ->
    apply_secure_tls_defaults(Host, GunOptions, #{}).

apply_secure_tls_defaults(_Host, GunOptions, _Deps) when not is_map(GunOptions) ->
    GunOptions;
apply_secure_tls_defaults(Host, GunOptions, Deps) ->
    case tls_defaults_apply_to_transport(GunOptions) of
        false -> GunOptions;
        true ->
            TlsOpts0 = maps:get(tls_opts, GunOptions, []),
            validate_tls_versions(TlsOpts0),
            TlsOpts = merge_secure_tls_defaults(Host, TlsOpts0, Deps),
            validate_tls_ciphers(TlsOpts),
            GunOptions#{tls_opts => TlsOpts}
    end.

validate_tls_versions(TlsOpts) ->
    case proplists:lookup(versions, TlsOpts) of
        {versions, []} -> error({invalid_options, {tls, empty_versions}});
        _ -> ok
    end.

%% OTP can silently replace an empty compatible cipher set with its defaults.
%% Validate explicit lists before Gun starts, but preserve the caller's list:
%% only one suite needs to be usable with one of the effective versions.
validate_tls_ciphers(TlsOpts) ->
    case proplists:lookup(ciphers, TlsOpts) of
        none -> ok;
        {ciphers, []} ->
            error({invalid_options, {tls, no_usable_ciphers}});
        {ciphers, Ciphers} ->
            Suites = [tls_cipher_suite(Name) || Name <- Ciphers],
            VersionInfo = ssl:versions(),
            Versions = proplists:get_value(
                versions, TlsOpts, proplists:get_value(supported, VersionInfo)
            ),
            Available = proplists:get_value(available, VersionInfo),
            Permitted = lists:append([
                tls_version_cipher_suites(Version)
                || Version <- Versions, lists:member(Version, Available)
            ]),
            Usable = ssl:filter_cipher_suites(Permitted, []),
            case lists:any(fun(Suite) -> lists:member(Suite, Usable) end, Suites) of
                true -> ok;
                false -> error({invalid_options, {tls, no_usable_ciphers}})
            end
    end.

tls_cipher_suite(Name) ->
    case ssl:str_to_suite(Name) of
        Suite when is_map(Suite) -> Suite;
        {error, Reason} -> error({invalid_options, {tls, {cipher, Reason}}})
    end.

%% `all` is inclusive of earlier versions, which is correct before TLS 1.3.
%% TLS 1.3 has a disjoint suite set, so its list must be exclusive.
tls_version_cipher_suites('tlsv1.3') ->
    ssl:cipher_suites(exclusive, 'tlsv1.3');
tls_version_cipher_suites(Version) ->
    ssl:cipher_suites(all, Version) ++ ssl:cipher_suites(anonymous, Version).

tls_defaults_apply_to_transport(GunOptions) ->
    case maps:get(transport, GunOptions, undefined) of
        tls -> true;
        _ -> false
    end.

merge_secure_tls_defaults(Host, TlsOpts, Deps) when is_list(TlsOpts) ->
    case proplists:get_value(verify, TlsOpts) of
        undefined -> add_verify_peer_defaults(Host, [{verify, verify_peer} | TlsOpts], Deps);
        verify_peer -> add_verify_peer_defaults(Host, TlsOpts, Deps);
        verify_none ->
            %% Gun fills absent CA sources even with verification disabled.
            case proplists:is_defined(cacerts, TlsOpts) orelse proplists:is_defined(cacertfile, TlsOpts) of
                true -> TlsOpts;
                false -> [{cacerts, []} | TlsOpts]
            end;
        _ -> TlsOpts
    end.

add_verify_peer_defaults(Host, TlsOpts, Deps) ->
    case proplists:get_value(server_name_indication, TlsOpts) of
        disable -> error({invalid_options, {tls, verify_peer_requires_sni}});
        _ -> ok
    end,
    TlsOptsWithCACerts = maybe_add_cacerts(TlsOpts, Deps),
    TlsOptsWithVersions = maybe_add(versions, ['tlsv1.3', 'tlsv1.2'], TlsOptsWithCACerts),
    TlsOptsWithDepth = maybe_add(depth, 10, TlsOptsWithVersions),
    TlsOptsWithSni = maybe_add_sni(Host, TlsOptsWithDepth),
    maybe_add_hostname_match(TlsOptsWithSni, Deps).

maybe_add(Key, Value, TlsOpts) ->
    case proplists:is_defined(Key, TlsOpts) of
        true -> TlsOpts;
        false -> [{Key, Value} | TlsOpts]
    end.

maybe_add_cacerts(TlsOpts, Deps) ->
    case proplists:is_defined(cacerts, TlsOpts) orelse proplists:is_defined(cacertfile, TlsOpts) of
        true -> TlsOpts;
        false ->
            case system_cacerts(Deps) of
                {ok, CACerts} -> [{cacerts, CACerts} | TlsOpts];
                {error, Reason} -> error({invalid_options, {tls, {no_system_cacerts, Reason}}})
            end
    end.

system_cacerts(Deps) ->
    CACertsFun = maps:get(cacerts_fun, Deps, fun public_key:cacerts_get/0),
    CacheKey = maps:get(cacerts_cache_key, Deps, gluegun_system_cacerts),
    try cached_system_cacerts(CacheKey, CACertsFun) of
        CACerts when is_list(CACerts), CACerts =/= [] -> {ok, CACerts};
        [] -> {error, empty};
        Other -> {error, {unexpected_return, Other}}
    catch
        Class:Reason:_Stack -> {error, {Class, Reason}}
    end.

cached_system_cacerts(CacheKey, CACertsFun) ->
    case persistent_term:get(CacheKey, undefined) of
        undefined ->
            CACerts = CACertsFun(),
            case CACerts of
                List when is_list(List), List =/= [] ->
                    persistent_term:put(CacheKey, List),
                    List;
                _ ->
                    CACerts
            end;
        CACerts ->
            CACerts
    end.

maybe_add_sni(Host, TlsOpts) ->
    case proplists:is_defined(server_name_indication, TlsOpts) of
        true -> TlsOpts;
        false ->
            case sni_for_host(Host) of
                {ok, Sni} -> [{server_name_indication, Sni} | TlsOpts];
                skip -> TlsOpts
            end
    end.

sni_for_host(Host) ->
    HostStr = host_to_charlist(Host),
    case HostStr of
        [] -> skip;
        _ ->
            case inet:parse_address(strip_ipv6_brackets(HostStr)) of
                {ok, _IP} -> skip;
                {error, _} ->
                    %% Preserve the DNS lookup spelling; only derived SNI
                    %% omits the terminal root dot. Explicit SNI bypasses this.
                    case lists:reverse(HostStr) of
                        [$. | Rest] -> {ok, lists:reverse(Rest)};
                        _ -> {ok, HostStr}
                    end
            end
    end.

strip_ipv6_brackets([$[ | Rest]) ->
    case lists:reverse(Rest) of
        [$] | RevInner] -> lists:reverse(RevInner);
        _ -> [$[ | Rest]
    end;
strip_ipv6_brackets(Host) -> Host.

host_to_charlist(Host) when is_binary(Host) -> unicode:characters_to_list(Host);
host_to_charlist(Host) when is_list(Host) -> Host;
host_to_charlist(_) -> [].

maybe_add_hostname_match(TlsOpts, Deps) ->
    case proplists:is_defined(customize_hostname_check, TlsOpts) of
        true -> TlsOpts;
        false ->
            HostnameMatchFun =
                maps:get(
                    hostname_match_fun,
                    Deps,
                    fun public_key:pkix_verify_hostname_match_fun/1
                ),
            try HostnameMatchFun(https) of
                MatchFun ->
                    [{customize_hostname_check, [{match_fun, MatchFun}]} | TlsOpts]
            catch
                Class:Reason:_Stack ->
                    error({invalid_options, {tls, {hostname_match_fun_unavailable, {Class, Reason}}}})
            end
    end.

%% ---------------------------------------------------------------------------

file_name_to_gun(Value) -> unicode_value_to_list(Value).

unicode_value_to_list(Value) when is_binary(Value) -> unicode:characters_to_list(Value);
unicode_value_to_list(Value) when is_list(Value) -> Value;
unicode_value_to_list(Value) -> Value.

%% --- WebSocket upgrade options ----------------------------------------------
%%
%% `WsOptions` is a Gleam `List(gluegun/websocket.UpgradeOption)`.

ws_options_to_gun(WsOptions) when is_list(WsOptions) ->
    %% Preflight the complete list before callback-module conversion or cast.
    lists:foreach(fun
        ({keepalive, _Timeout}) ->
            error({invalid_options,
                <<"WebSocket keepalive must be set when opening the connection; "
                  "use connection.with_websocket_keepalive">>});
        ({protocols, Protocols}) ->
            lists:foreach(fun({Protocol, _}) ->
                case is_valid_token(to_binary(Protocol)) of
                    true -> ok;
                    false -> error({invalid_options, {ws, invalid_subprotocol}})
                end
            end, Protocols),
            Names = [to_binary(Protocol) || {Protocol, _} <- Protocols],
            case length(Names) =:= length(lists:usort(Names)) of
                true -> ok;
                false -> error({invalid_options, {ws, duplicate_subprotocol}})
            end;
        (_) -> ok
    end, WsOptions),
    maps:from_list([ws_option_to_gun(Option) || Option <- WsOptions]).

ws_option_to_gun({closing_timeout, Timeout}) -> {closing_timeout, timeout_to_gun(Timeout)};
ws_option_to_gun({compress, Compress}) -> {compress, Compress};
ws_option_to_gun({default_protocol, Module}) -> {default_protocol, module_name_to_atom(Module)};
ws_option_to_gun({flow, Flow}) when is_integer(Flow), Flow > 0 -> {flow, Flow};
ws_option_to_gun({flow, Flow}) -> error({invalid_options, {ws, {flow, Flow}}});
ws_option_to_gun({protocols, Protocols}) ->
    {protocols, [ws_protocol_to_gun(Protocol) || Protocol <- Protocols]};
ws_option_to_gun({reply_to, ReplyTo}) -> {reply_to, ReplyTo};
ws_option_to_gun({silence_pings, SilencePings}) -> {silence_pings, SilencePings};
ws_option_to_gun({tunnel, StreamRef}) -> {tunnel, StreamRef};
ws_option_to_gun({user_options, HandlerOptions}) -> {user_opts, HandlerOptions}.

ws_protocol_to_gun({Protocol, Module}) -> {to_binary(Protocol), module_name_to_atom(Module)}.

module_name_to_atom(Module) when is_atom(Module) -> Module;
module_name_to_atom(<<"gun_ws_h">>) -> gun_ws_h;
module_name_to_atom(Module) when is_binary(Module) ->
    try binary_to_existing_atom(Module, utf8) of
        Atom -> Atom
    catch
        error:badarg:_Stack -> error({invalid_options, {ws, {unknown_module, Module}}})
    end;
module_name_to_atom(Module) when is_list(Module) ->
    try list_to_existing_atom(Module) of
        Atom -> Atom
    catch
        error:badarg:_Stack -> error({invalid_options, {ws, {unknown_module, Module}}})
    end.

invalid_ws_opt_name({Key, _Value}) -> Key;
invalid_ws_opt_name(Key) -> Key.

%% --- Shared value conversions -----------------------------------------------

timeout_to_gun(infinity) -> infinity;
timeout_to_gun({milliseconds, Timeout})
    when is_integer(Timeout), Timeout >= 0, Timeout =< 4294967295 -> Timeout;
timeout_to_gun(Value) -> error({invalid_options, {timeout, Value}}).

protocol_to_gun(http1) -> http;
protocol_to_gun(http2) -> http2.

%% Gun reports the negotiated protocol as `http` or `http2`; Gleam models them
%% as `gluegun/connection.Http1` and `Http2`.
protocol_result(http) -> {ok, http1};
protocol_result(http2) -> {ok, http2};
protocol_result(_Other) -> {error, {decode_error, <<"Invalid protocol"/utf8>>}}.

fin_to_gun(fin) -> fin;
fin_to_gun(no_fin) -> nofin.

fin_from_gun(fin) -> fin;
fin_from_gun(nofin) -> no_fin;
fin_from_gun(Other) -> error({invalid_message, {invalid_fin, Other}}).

normalize_connection_error(timeout) -> timeout;
normalize_connection_error({down, _Protocol, Reason, _KilledStreams, _UnprocessedStreams}) ->
    {connection_down, Reason};
normalize_connection_error(Reason) -> {connection_error, Reason}.

normalize_stream_error(timeout) -> timeout;
normalize_stream_error({stream_error, Reason}) -> {stream_error, Reason};
normalize_stream_error({connection_error, Reason}) -> {connection_error, Reason};
normalize_stream_error(Reason) -> {stream_error, Reason}.

%% --- Gun message decoding ---------------------------------------------------

%% Register only Gun mailbox records, preserving application subjects and
%% monitor handlers on the supplied selector. gleam_erlang's public Erlang
%% registration API has supported {tag, total tuple arity} since 1.0.0.
%% Its typed select_record API describes a fixed tuple, not the opaque
%% heterogeneous GunMessage boundary decoded here. Mapping receives only a
%% Result(Event, GluegunError); mapping exceptions remain process failures.
select_messages(Selector, Mapping) ->
    Handler = fun(Raw) -> Mapping(decode_event(Raw)) end,
    lists:foldl(fun(Key, Acc) ->
        gleam_erlang_ffi:insert_selector_handler(Acc, Key, Handler)
    end, Selector, [
        {gun_inform, 5}, {gun_response, 6}, {gun_data, 5},
        {gun_trailers, 4}, {gun_push, 7}, {gun_upgrade, 5},
        {gun_ws, 4}, {gun_error, 3}, {gun_error, 4},
        {gun_up, 3}, {gun_down, 5}, {gun_tunnel_up, 4}
    ]).

%% Unlike decode_message/1, lifecycle and error messages are successful
%% Events with their source intact. No monitor messages are decoded or
%% registered: receiving, timeouts and mailbox ownership stay with Selector.
decode_event({gun_up, ConnPid, Protocol}) when is_pid(ConnPid) ->
    case event_protocol(Protocol) of
        {ok, Decoded} -> {ok, {connection_up, ConnPid, Decoded}};
        {error, _} = Error -> Error
    end;
decode_event({gun_down, ConnPid, Protocol, Reason, KilledStreams})
        when is_pid(ConnPid), is_list(KilledStreams) ->
    case {event_protocol(Protocol), lists:all(fun valid_stream_ref/1, KilledStreams)} of
        {{ok, Decoded}, true} ->
            {ok, {connection_down, ConnPid, Decoded,
                gleam_error({connection_down, Reason}), KilledStreams}};
        _ -> invalid_event()
    end;
decode_event({gun_tunnel_up, ConnPid, StreamRef, Protocol}) when is_pid(ConnPid) ->
    case {valid_stream_ref(StreamRef), event_protocol(Protocol)} of
        {true, {ok, Decoded}} -> {ok, {tunnel_up, ConnPid, StreamRef, Decoded}};
        _ -> invalid_event()
    end;
decode_event({gun_error, ConnPid, StreamRef, Reason}) when is_pid(ConnPid) ->
    case valid_stream_ref(StreamRef) of
        true -> {ok, {stream_failure, ConnPid, StreamRef, gleam_error({stream_error, Reason})}};
        false -> invalid_event()
    end;
decode_event({gun_error, ConnPid, Reason}) when is_pid(ConnPid) ->
    {ok, {connection_failure, ConnPid, gleam_error({connection_error, Reason})}};
decode_event({gun_inform, ConnPid, StreamRef, _, _} = Raw) ->
    decode_stream_event(ConnPid, StreamRef, Raw);
decode_event({gun_response, ConnPid, StreamRef, _, _, _} = Raw) ->
    decode_stream_event(ConnPid, StreamRef, Raw);
decode_event({gun_data, ConnPid, StreamRef, _, _} = Raw) ->
    decode_stream_event(ConnPid, StreamRef, Raw);
decode_event({gun_trailers, ConnPid, StreamRef, _} = Raw) ->
    decode_stream_event(ConnPid, StreamRef, Raw);
decode_event({gun_push, ConnPid, StreamRef, _, _, _, _} = Raw) ->
    decode_stream_event(ConnPid, StreamRef, Raw);
decode_event({gun_upgrade, ConnPid, StreamRef, _, _} = Raw) ->
    decode_stream_event(ConnPid, StreamRef, Raw);
decode_event({gun_ws, ConnPid, StreamRef, _} = Raw) ->
    decode_stream_event(ConnPid, StreamRef, Raw);
decode_event(_) ->
    invalid_event().

decode_stream_event(ConnPid, StreamRef, Raw) when is_pid(ConnPid) ->
    case valid_stream_ref(StreamRef) of
        true ->
            case decode_message(Raw) of
                {ok, Envelope} -> {ok, {stream_message, Envelope}};
                {error, Error} -> {ok, {stream_failure, ConnPid, StreamRef, Error}}
            end;
        false -> invalid_event()
    end;
decode_stream_event(_, _, _) ->
    invalid_event().

event_protocol(http) -> {ok, http1};
event_protocol(http2) -> {ok, http2};
event_protocol(ws) -> {ok, web_socket_protocol};
event_protocol(raw) -> {ok, raw};
event_protocol(socks) -> {ok, socks};
event_protocol(_) -> invalid_event().

invalid_event() ->
    {error, gleam_error({decode_error, invalid_gun_event})}.

%%
%% Builds Gleam `gluegun/message.Message` values directly, so the Gleam side
%% never has to inspect an untyped Gun term. Two shapes exist: the raw
%% mailbox tuples Gun sends to the stream owner (`{gun_response, ConnPid,
%% StreamRef, ...}`), which carry the connection and stream a message came
%% from, and the shorter terms `gun:await/3` returns (`{response, ...}`),
%% which do not. `decode_message/1` (`gluegun/message.decode`) only accepts
%% the former, so it can pair every decoded message with that identity; the
%% latter is decoded by `safe_decode_message/1` for `gluegun/message.await`,
%% whose caller already supplies the connection and stream explicitly.

%% `gluegun/message.decode`: only the raw mailbox tuples Gun sends to the
%% stream owner are accepted, because only those carry the connection pid and
%% stream reference a message came from. A process that owns several
%% concurrent streams (HTTP/2 requests, server pushes) cannot otherwise tell
%% which stream a decoded message belongs to. Every successful shape is paired
%% with that identity as a Gleam `gluegun/message.Envelope`
%% (`{envelope, ConnPid, StreamRef, Message}`). Mailbox errors return typed
%% errors without an envelope. Any other shape, including a
%% `gun:await/3`-style term with no embedded identity, is a decode failure.
decode_message({gun_inform, ConnPid, StreamRef, Status, Headers}) ->
    envelope(ConnPid, StreamRef, safe_decode_message({inform, Status, Headers}));
decode_message({gun_response, ConnPid, StreamRef, Fin, Status, Headers}) ->
    envelope(ConnPid, StreamRef, safe_decode_message({response, Fin, Status, Headers}));
decode_message({gun_data, ConnPid, StreamRef, Fin, Data}) ->
    envelope(ConnPid, StreamRef, safe_decode_message({data, Fin, Data}));
decode_message({gun_trailers, ConnPid, StreamRef, Headers}) ->
    envelope(ConnPid, StreamRef, safe_decode_message({trailers, Headers}));
decode_message({gun_push, ConnPid, StreamRef, NewStreamRef, Method, URI, Headers}) ->
    envelope(ConnPid, StreamRef, safe_decode_message({push, NewStreamRef, Method, URI, Headers}));
decode_message({gun_upgrade, ConnPid, StreamRef, Protocols, Headers}) ->
    envelope(ConnPid, StreamRef, safe_decode_message({upgrade, Protocols, Headers}));
decode_message({gun_ws, ConnPid, StreamRef, Frame}) ->
    envelope(ConnPid, StreamRef, safe_decode_message({ws, Frame}));
decode_message({gun_error, ConnPid, StreamRef, _Reason} = Message)
    when is_pid(ConnPid), is_reference(StreamRef) ->
    safe_decode_message(Message);
decode_message({gun_error, ConnPid, StreamRef, _Reason} = Message)
    when is_pid(ConnPid), is_list(StreamRef) ->
    %% Gun also uses reference lists for streams inside CONNECT tunnels.
    case lists:all(fun erlang:is_reference/1, StreamRef) of
        true -> safe_decode_message(Message);
        false -> {error, {decode_error, <<"Invalid Gun message"/utf8>>}}
    end;
decode_message({gun_error, ConnPid, _Reason} = Message) when is_pid(ConnPid) ->
    safe_decode_message(Message);
decode_message({gun_down, ConnPid, Protocol, _Reason, KilledStreams} = Message)
    when is_pid(ConnPid), is_atom(Protocol), is_list(KilledStreams) ->
    safe_decode_message(Message);
decode_message(_Other) ->
    %% Covers unrecognized Gun mailbox messages, including bare
    %% `gun:await/3`-style terms, which carry no identity to preserve.
    {error, {decode_error, <<"Invalid Gun message"/utf8>>}}.

%% Pairs a successfully decoded `Message` with the connection and stream Gun
%% named for it. `StreamRef` is the stream that delivered the message; for
%% `gun_push` that is the existing stream the server pushed on, not the new
%% stream carried inside the decoded `Push` message. A malformed payload
%% inside a recognized mailbox tuple still returns DecodeError. External
%% connection/stream identity is checked before constructing an Envelope.
envelope(ConnPid, StreamRef, {ok, Decoded}) when is_pid(ConnPid) ->
    case valid_stream_ref(StreamRef) of
        true -> {ok, {envelope, ConnPid, StreamRef, Decoded}};
        false -> {error, {decode_error, <<"Invalid Gun message"/utf8>>}}
    end;
envelope(_ConnPid, _StreamRef, _) -> {error, {decode_error, <<"Invalid Gun message"/utf8>>}}.

valid_stream_ref(Ref) when is_reference(Ref) -> true;
valid_stream_ref([_ | _] = Refs) when is_list(Refs) -> lists:all(fun erlang:is_reference/1, Refs);
valid_stream_ref(_) -> false.

%% Both raw decode and await use DecodeError for malformed inbound values.
%% Gun failures retain their connection/stream categories; unexpected runtime
%% exceptions remain ErlangError rather than being hidden as input failures.
safe_decode_message(Message) ->
    try message_to_gleam(Message) of
        Decoded -> {ok, Decoded}
    catch
        error:{invalid_message, Reason}:_Stack -> {error, gleam_error({decode_error, Reason})};
        error:{decode_error, Reason}:_Stack -> {error, gleam_error({decode_error, Reason})};
        error:{stream_error, Reason}:_Stack -> {error, gleam_error({stream_error, Reason})};
        error:{connection_error, Reason}:_Stack ->
            {error, gleam_error({connection_error, Reason})};
        error:{connection_down, Reason}:_Stack ->
            {error, gleam_error({connection_down, Reason})};
        error:timeout:_Stack -> {error, timeout};
        Class:Reason:_Stack -> {error, gleam_error({erlang_error, {Class, Reason}})}
    end.

%% Mailbox error tuples: the connection pid and stream reference are not
%% preserved here because there is no successfully decoded `Message` to pair
%% them with; the typed error variant (`StreamError` / `ConnectionError`) is
%% enough context on its own. `decode_message/1` extracts identity for the
%% other mailbox tuples before reaching this function; see above.
message_to_gleam({gun_error, _ConnPid, _StreamRef, Reason}) ->
    error({stream_error, Reason});
message_to_gleam({gun_error, _ConnPid, Reason}) ->
    error({connection_error, Reason});
message_to_gleam({gun_down, _ConnPid, _Protocol, Reason, _KilledStreams}) ->
    error({connection_down, Reason});
%% Await shapes: what `gun:await/3` returns after it strips the envelope.
message_to_gleam({inform, Status, Headers}) when is_integer(Status), Status >= 100, Status =< 999 ->
    {inform, Status, normalize_headers(Headers)};
message_to_gleam({response, Fin, Status, Headers}) when is_integer(Status), Status >= 100, Status =< 999 ->
    {response, fin_from_gun(Fin), Status, normalize_headers(Headers)};
message_to_gleam({data, Fin, Data}) ->
    {data, fin_from_gun(Fin), inbound_bytes(Data)};
message_to_gleam({trailers, Headers}) ->
    {trailers, normalize_headers(Headers)};
message_to_gleam({push, NewStreamRef, Method, URI, Headers}) ->
    case valid_stream_ref(NewStreamRef) of
        true ->
            {push, NewStreamRef, method_from_gun(Method), inbound_text(URI), normalize_headers(Headers)};
        false -> error({decode_error, invalid_stream})
    end;
message_to_gleam({upgrade, Protocols, Headers}) ->
    {upgrade, inbound_protocols(Protocols), normalize_headers(Headers)};
message_to_gleam({ws, Frame}) ->
    {web_socket, frame_from_gun(Frame)};
message_to_gleam({error, timeout}) ->
    error(timeout);
message_to_gleam({error, Reason}) ->
    error(normalize_error(stream, Reason));
message_to_gleam(Other) ->
    error({invalid_message, Other}).

frame_from_gun({text, Data}) -> {text, inbound_text(Data)};
frame_from_gun({binary, Data}) -> {binary, inbound_bytes(Data)};
frame_from_gun({close, Code, Reason}) when is_integer(Code) ->
    {close_with_reason, Code, inbound_bytes(Reason)};
frame_from_gun(ping) -> {ping, <<>>};
frame_from_gun(pong) -> {pong, <<>>};
frame_from_gun({ping, Data}) -> {ping, inbound_bytes(Data)};
frame_from_gun({pong, Data}) -> {pong, inbound_bytes(Data)};
frame_from_gun(close) -> close;
frame_from_gun(Other) -> error({invalid_message, {ws, Other}}).

%% Gun reports pushed request methods as binaries. Exact, case-sensitive matches
%% map onto the `gleam/http.Method` constructors; anything else keeps its
%% original casing inside `Other`.
method_from_gun(Method) ->
    Binary = inbound_text(Method),
    case Binary of
        <<"GET">> -> get;
        <<"HEAD">> -> head;
        <<"POST">> -> post;
        <<"PUT">> -> put;
        <<"PATCH">> -> patch;
        <<"DELETE">> -> delete;
        <<"OPTIONS">> -> options;
        <<"TRACE">> -> trace;
        <<"CONNECT">> -> connect;
        _ -> {other, Binary}
    end.

%% Header names are lowercased on both directions of the boundary; values are
%% preserved exactly after UTF-8 validation. This form only decodes messages
%% Gun accepted from the wire (responses, pushes, trailers, upgrades); it must
%% never build an outgoing request. Use `validate_request_headers/1` for the
%% request direction.
normalize_headers(Headers) ->
    normalize_inbound_headers(Headers).

normalize_inbound_headers([]) -> [];
normalize_inbound_headers([{Name, Value} | Rest]) ->
    [{string:lowercase(inbound_text(Name)), inbound_text(Value)}
        | normalize_inbound_headers(Rest)];
normalize_inbound_headers(_) -> error({decode_error, invalid_headers}).

%% HTTP obs-text is legal on the wire, but cannot become an invalid Gleam
%% String. Accept UTF-8 bytes only; never transcode or replace invalid input.
inbound_text(Value) when is_binary(Value); is_list(Value) ->
    Binary = inbound_bytes(Value),
    case validate_utf8(Binary) of
        {ok, Text} -> Text;
        {error, invalid_utf8} -> error({decode_error, invalid_utf8})
    end;
inbound_text(_) -> error({decode_error, invalid_text}).

inbound_bytes(Value) ->
    try iolist_to_binary(Value)
    catch error:badarg -> error({decode_error, invalid_bytes}) end.

inbound_protocols([]) -> [];
inbound_protocols([Protocol | Rest]) ->
    [inbound_text(Protocol) | inbound_protocols(Rest)];
inbound_protocols(_) -> error({decode_error, invalid_protocols}).

to_binary(Value) when is_binary(Value) -> Value;
to_binary(Value) when is_atom(Value) -> atom_to_binary(Value, utf8);
to_binary(Value) when is_list(Value) -> iolist_to_binary(Value);
to_binary(Value) when is_integer(Value) -> integer_to_binary(Value);
to_binary(Value) -> error({invalid_binary, Value}).

%% --- Outgoing request validation --------------------------------------------
%%
%% `request/5`, `headers/4`, and `ws_upgrade/4` are the only places attacker-
%% or caller-controlled bytes reach Gun's request-line and header encoder.
%% Everything here rejects bytes that could split an HTTP/1.1 request into
%% more than one request (CR, LF), desync a header/request line with a SP or
%% other C0 control byte, truncate a header at a NUL, or let a caller
%% override framing (`Transfer-Encoding`, conflicting `Content-Length`) that
%% Gluegun itself is responsible for. Validation raises
%% `error({invalid_options, {request, Reason}})`, caught by the
%% `try`/`catch` in each caller and turned into `{error, InvalidOptions}`.

%% The HTTP method is sent verbatim on the request line, so it must be a
%% valid HTTP token just like a header name.
validate_request_method(Method) ->
    MethodBin = to_binary(Method),
    case is_valid_token(MethodBin) of
        true -> MethodBin;
        false -> error({invalid_options, {request, invalid_method}})
    end.

%% The path is sent verbatim on the request line. Gluegun does not parse or
%% encode URLs, so this only rejects bytes that are never valid there: C0
%% control characters (including CR/LF), SP, and DEL. Gun's HTTP/1.1 encoder
%% (cow_http) would otherwise happily emit `GET  HTTP/1.1` or a request line
%% with an embedded literal space, either of which downstream servers can
%% parse ambiguously. An empty path is also rejected; it does not validate
%% percent-encoding or reserved characters.
validate_request_path(Path) ->
    PathBin = to_binary(Path),
    case PathBin of
        <<>> -> error({invalid_options, {request, invalid_path}});
        _ ->
            case has_invalid_path_byte(PathBin) of
                true -> error({invalid_options, {request, invalid_path}});
                false -> PathBin
            end
    end.

%% Validate and ASCII-normalize outgoing request headers. Names must be RFC
%% 7230 tokens, values must not contain a C0 control byte (other than HTAB)
%% or DEL, and callers cannot supply framing headers (`Transfer-Encoding`,
%% duplicate or malformed `Content-Length`) that would let a request be
%% interpreted differently by Gluegun and a downstream proxy or origin
%% server.
validate_request_headers(Headers) ->
    Normalized = [
        {ascii_lowercase(validate_header_name(Name)), validate_header_value(Value)}
     || {Name, Value} <- Headers
    ],
    reject_transfer_encoding(Normalized),
    validate_content_length(Normalized),
    Normalized.

%% Upgrades have no request body. Check validated decimal bytes rather than
%% converting to an integer, so arbitrarily long lengths remain safe to inspect.
validate_request_headers(Headers, websocket) ->
    Normalized = validate_request_headers(Headers),
    lists:foreach(fun reject_websocket_handshake_header/1, Normalized),
    case lists:keyfind(<<"content-length">>, 1, Normalized) of
        false -> ok;
        {_, Value} ->
            case lists:all(fun(Byte) -> Byte =:= $0 end, binary_to_list(Value)) of
                true -> ok;
                false -> error({invalid_options, {request, websocket_content_length}})
            end
    end,
    Normalized.

reject_websocket_handshake_header({Name, _}) ->
    case Name of
        <<"sec-websocket-protocol">> ->
            error({invalid_options, {request, {forbidden_websocket_header, Name,
                <<"Use websocket.with_subprotocols">>}}});
        <<"sec-websocket-extensions">> ->
            error({invalid_options, {request, {forbidden_websocket_header, Name,
                <<"Use websocket.with_compress">>}}});
        <<"connection">> -> forbidden_websocket_header(Name);
        <<"upgrade">> -> forbidden_websocket_header(Name);
        <<"sec-websocket-key">> -> forbidden_websocket_header(Name);
        <<"sec-websocket-version">> -> forbidden_websocket_header(Name);
        _ -> ok
    end.

forbidden_websocket_header(Name) ->
    error({invalid_options, {request, {forbidden_websocket_header, Name}}}).

validate_header_name(Name) ->
    NameBin = to_binary(Name),
    case is_valid_token(NameBin) of
        true -> NameBin;
        false -> error({invalid_options, {request, invalid_header_name}})
    end.

validate_header_value(Value) ->
    ValueBin = to_binary(Value),
    case has_forbidden_value_byte(ValueBin) of
        true -> error({invalid_options, {request, invalid_header_value}});
        false -> ValueBin
    end.

reject_transfer_encoding(Headers) ->
    case lists:keymember(<<"transfer-encoding">>, 1, Headers) of
        true -> error({invalid_options, {request, forbidden_transfer_encoding_header}});
        false -> ok
    end.

validate_content_length(Headers) ->
    case [Value || {<<"content-length">>, Value} <- Headers] of
        [] ->
            ok;
        [Value] ->
            case is_valid_content_length(Value) of
                true -> ok;
                false -> error({invalid_options, {request, invalid_content_length_header}})
            end;
        [_ | _] ->
            error({invalid_options, {request, duplicate_content_length_header}})
    end.

is_valid_content_length(Value) ->
    byte_size(Value) > 0 andalso
        lists:all(fun(Byte) -> Byte >= $0 andalso Byte =< $9 end, binary_to_list(Value)).

%% RFC 7230 `tchar`: DIGIT / ALPHA / one of "!#$%&'*+-.^_`|~". Method and
%% header names are both HTTP tokens, so this is shared between the two.
is_valid_token(Bin) ->
    byte_size(Bin) > 0 andalso lists:all(fun is_token_byte/1, binary_to_list(Bin)).

is_token_byte(Byte) ->
    (Byte >= $A andalso Byte =< $Z) orelse
        (Byte >= $a andalso Byte =< $z) orelse
        (Byte >= $0 andalso Byte =< $9) orelse
        lists:member(Byte, "!#$%&'*+-.^_`|~").

%% C0 controls (0x00-0x1F), SP (0x20), and DEL (0x7F). A request path is
%% sent verbatim between the method and the HTTP version on the request
%% line, so besides CR/LF splitting, a literal space would let cow_http1
%% (Gun's HTTP/1.1 encoder) emit a request line with more than the expected
%% three space-separated fields, which some intermediaries parse
%% ambiguously.
has_invalid_path_byte(Bin) ->
    lists:any(fun(Byte) -> Byte =< 16#20 orelse Byte =:= 16#7F end, binary_to_list(Bin)).

%% Every C0 control byte (0x00-0x1F) except HTAB, plus DEL (0x7F). This
%% matches the RFC 7230 `field-value` grammar: SP, HTAB, VCHAR, and
%% obs-text (0x80-0xFF) are valid; every other control byte either splits
%% a message into extra header/request lines (CR, LF), truncates a header
%% early (NUL), or otherwise has no valid meaning in a header value (e.g.
%% VT, FF).
has_forbidden_value_byte(Bin) ->
    lists:any(fun is_forbidden_value_byte/1, binary_to_list(Bin)).

is_forbidden_value_byte(16#09) -> false;
is_forbidden_value_byte(Byte) when Byte < 16#20 -> true;
is_forbidden_value_byte(16#7F) -> true;
is_forbidden_value_byte(_Byte) -> false.

%% Lowercase using the ASCII range only. Header names are already validated
%% as HTTP tokens (ASCII-only) by the time this runs, so this avoids relying
%% on Unicode-aware case folding for a security-relevant comparison.
ascii_lowercase(Bin) ->
    <<<<(ascii_lower_byte(Byte))>> || <<Byte>> <= Bin>>.

ascii_lower_byte(Byte) when Byte >= $A andalso Byte =< $Z -> Byte + 32;
ascii_lower_byte(Byte) -> Byte.
