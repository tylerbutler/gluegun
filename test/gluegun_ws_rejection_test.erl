-module(gluegun_ws_rejection_test).

-export([with_server/3, assert_clean/2, queue_unrelated/1, assert_unrelated/2,
    probe_barrier/1]).

probe_barrier(Mode) ->
    Parent = self(),
    Stream = make_ref(),
    Server = spawn(fun() ->
        receive
            {'$gen_call', From, {stream_info, Stream}} ->
                case Mode of
                    <<"stream_error">> ->
                        Parent ! {gun_error, self(), Stream, closed},
                        gen_statem:reply(From, {ok, undefined});
                    <<"not_connected">> ->
                        gen_statem:reply(From, {error, not_connected});
                    <<"late">> ->
                        timer:sleep(1200),
                        gen_statem:reply(From, {ok, undefined}),
                        Parent ! {barrier_done, self()}
                end
        end
    end),
    self() ! {gun_error, Server, lifecycle_marker},
    Result = gluegun_ffi:ws_cleanup_rejection(Server, Stream, fin),
    receive {gun_error, Server, lifecycle_marker} -> ok
    after 0 -> error(connection_mail_lost)
    end,
    case Mode of
        <<"late">> ->
            receive {barrier_done, Server} -> ok after 1000 -> error(late_barrier) end;
        _ -> ok
    end,
    Result.

with_server(Status, Mode, Callback) ->
    {ok, Listener} = gen_tcp:listen(0, [binary, {active, false},
        {ip, {127, 0, 0, 1}}, {reuseaddr, true}]),
    {ok, {_, Port}} = inet:sockname(Listener),
    Parent = self(),
    {Server, Monitor} = spawn_monitor(fun() -> serve(Listener, Status, Mode, Parent) end),
    try
        Result = Callback(Port),
        receive
            {served, Server} -> Result;
            {'DOWN', Monitor, process, Server, Reason} -> error({peer_failed, Reason})
        after 2000 -> error(peer_timeout)
        end
    after
        gen_tcp:close(Listener),
        case is_process_alive(Server) of
            true ->
                exit(Server, kill),
                receive {'DOWN', Monitor, process, Server, _} -> ok end;
            false -> erlang:demonitor(Monitor, [flush])
        end,
        receive {served, Server} -> ok after 0 -> ok end
    end.

serve(Listener, Status, Mode, Parent) ->
    {ok, Socket} = gen_tcp:accept(Listener, 2000),
    try
        read_headers(Socket, <<>>),
        Head = [<<"HTTP/1.1 ">>, integer_to_binary(Status),
            <<" Rejected\r\nWWW-Authenticate: Bearer\r\n">>],
        case Mode of
            <<"empty">> ->
                ok = gen_tcp:send(Socket, [Head, <<"Content-Length: 0\r\n\r\n">>]);
            <<"body">> ->
                ok = gen_tcp:send(Socket, [Head, <<"Content-Length: 6\r\n\r\none">>]),
                timer:sleep(30),
                ok = gen_tcp:send(Socket, <<"two">>);
            <<"trailers">> ->
                ok = gen_tcp:send(Socket, [Head, <<"Transfer-Encoding: chunked\r\n\r\n",
                    "3\r\none\r\n">>]),
                timer:sleep(30),
                ok = gen_tcp:send(Socket, <<"3\r\ntwo\r\n0\r\nX-End: yes\r\n\r\n">>);
            <<"stall">> ->
                ok = gen_tcp:send(Socket, [Head, <<"Content-Length: 6\r\n\r\none">>]);
            <<"flow">> ->
                ok = gen_tcp:send(Socket, [Head, <<"Content-Length: 6\r\n\r\none">>]),
                timer:sleep(200),
                ok = gen_tcp:send(Socket, <<"two">>);
            <<"close_fin">> ->
                ok = gen_tcp:send(Socket,
                    [Head, <<"Connection: close\r\nContent-Length: 0\r\n\r\n">>]),
                ok = gen_tcp:shutdown(Socket, write);
            <<"close_body">> ->
                ok = gen_tcp:send(Socket,
                    [Head, <<"Connection: close\r\n\r\nbody">>]),
                ok = gen_tcp:shutdown(Socket, write)
        end,
        Parent ! {served, self()},
        receive stop -> ok end
    after gen_tcp:close(Socket)
    end.

read_headers(Socket, Buffer) ->
    case binary:match(Buffer, <<"\r\n\r\n">>) of
        nomatch ->
            {ok, Data} = gen_tcp:recv(Socket, 0, 2000),
            read_headers(Socket, <<Buffer/binary, Data/binary>>);
        _ -> ok
    end.

assert_clean(Connection, Stream) ->
    timer:sleep(100),
    {messages, Messages} = process_info(self(), messages),
    case [Message || Message <- Messages, is_tuple(Message),
            tuple_size(Message) >= 3, element(2, Message) =:= Connection,
            element(3, Message) =:= Stream,
            lists:member(element(1, Message),
                [gun_data, gun_trailers, gun_error, gun_response, gun_inform])] of
        [] -> {ok, nil};
        _ -> {error, {invalid_message, <<"rejected stream residue">>}}
    end.

queue_unrelated(Connection) ->
    Other = make_ref(),
    self() ! {gun_data, Connection, Other, fin, <<"other">>},
    self() ! {unrelated_rejection_test, Other},
    Other.

assert_unrelated(Connection, Other) ->
    receive {gun_data, Connection, Other, fin, <<"other">>} -> ok
    after 0 -> error(other_stream_lost)
    end,
    receive {unrelated_rejection_test, Other} -> ok
    after 0 -> error(application_mail_lost)
    end,
    nil.
