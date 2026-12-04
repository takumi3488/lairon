-module(ack_proxy).
-export([start/3]).

start(Port, Observer, Policy) ->
    {ok, Listen} = gen_tcp:listen(0, [binary, {active,false}, {ip,{127,0,0,1}}]),
    {ok, {_, LocalPort}} = inet:sockname(Listen),
    spawn(fun() -> accept(Listen, Port, Observer, Policy) end),
    LocalPort.
accept(Listen, Port, Observer, Policy) ->
    {ok, Client} = gen_tcp:accept(Listen),
    case Policy of
        startup ->
            Worker = spawn(fun() -> receive {hold, C} -> hold(C) end end),
            ok = gen_tcp:controlling_process(Client, Worker),
            Worker ! {hold, Client},
            Observer ! {withheld, startup};
        _ ->
            {ok, Server} = gen_tcp:connect({127,0,0,1}, Port, [binary,{active,false}], 1000),
            Worker = spawn(fun() -> receive {relay, C, S} -> relay(C, S, Observer, Policy, <<>>) end end),
            ok = gen_tcp:controlling_process(Client, Worker),
            ok = gen_tcp:controlling_process(Server, Worker),
            Worker ! {relay, Client, Server}
    end,
    accept(Listen, Port, Observer, none).

hold(Client) ->
    case gen_tcp:recv(Client, 0, 4000) of {ok,_} -> hold(Client); _ -> ok end.

relay(Client, Server, Observer, Policy, Pending) ->
    ok = inet:setopts(Client, [{active,once}]),
    ok = inet:setopts(Server, [{active,once}]),
    receive
        {tcp, Client, Bytes} ->
            ok = gen_tcp:send(Server, Bytes), relay(Client, Server, Observer, Policy, Pending);
        {tcp, Server, Bytes} when Policy =:= none ->
            ok = gen_tcp:send(Client, Bytes), relay(Client, Server, Observer, Policy, <<>>);
        {tcp, Server, Bytes} ->
            case frames(<<Pending/binary,Bytes/binary>>, Client, Policy) of
                withheld ->
                    Observer ! {withheld, Policy},
                    ok = inet:setopts(Client, [{active,false}]), hold(Client);
                {Rest, NextPolicy} -> relay(Client, Server, Observer, NextPolicy, Rest)
            end;
        {tcp_closed, _} -> ok;
        {tcp_error, _, _} -> ok
    end.

% Withhold the selected CommandComplete and subsequent replies on this connection only.
frames(<<Type,Length:32,Rest/binary>> = Bytes, Socket, Policy) when Length >= 4 ->
    Size = Length - 4,
    case Rest of
        <<Body:Size/binary,Tail/binary>> ->
            case frame_policy(Type, Body, Policy) of
                withheld -> withheld;
                {send, NextPolicy} ->
                    ok = gen_tcp:send(Socket, <<Type,Length:32,Body/binary>>),
                    frames(Tail, Socket, NextPolicy)
            end;
        _ -> {Bytes, Policy}
    end;
frames(Bytes, _, Policy) -> {Bytes, Policy}.

frame_policy($C, Body, {Body, 0}) -> withheld;
frame_policy($C, Body, {Body, Skip}) when Skip > 0 -> {send, {Body, Skip - 1}};
frame_policy($C, Body, Body) -> withheld;
frame_policy(_, _, Policy) -> {send, Policy}.
