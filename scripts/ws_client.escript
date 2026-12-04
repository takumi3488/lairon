#!/usr/bin/env escript

main(["positive", PortText, Token]) ->
    Socket = connect(PortText),
    authenticate(Socket, Token),
    send_text(Socket, "seq 2"),
    silence(Socket, 250),
    send_text(Socket, "seq 1"),
    text(Socket, <<"accepted:1">>),
    send_text(Socket, "seq 1"),
    silence(Socket, 250),
    send_text(Socket, "seq 2"),
    text(Socket, <<"accepted:2">>),
    gen_tcp:close(Socket),
    io:format("WS ordered delivery; gap and duplicate withheld~n");
main(["denied", PortText, Token]) ->
    Socket = connect(PortText),
    send_text(Socket, "auth " ++ Token),
    closed_without_frames(Socket, 2000),
    io:format("WS reader closed without frames~n");
main(["unauthenticated", PortText]) ->
    Socket = connect(PortText),
    send_text(Socket, "seq 1"),
    closed_without_frames(Socket, 2000),
    io:format("WS message before authentication rejected~n");
main(["timeout", PortText]) ->
    Socket = connect(PortText),
    closed_without_frames(Socket, 6500),
    io:format("WS unauthenticated timeout closed without frames~n");
main(["trace-disconnect", PortText]) ->
    Socket = connect(PortText),
    io:format("TRACE connect AwaitingAuth~n"),
    gen_tcp:close(Socket),
    io:format("TRACE disconnect Closed~n");
main(["trace-denied", PortText, Token]) ->
    Socket = connect(PortText),
    io:format("TRACE connect AwaitingAuth~n"),
    send_text(Socket, "auth " ++ Token),
    closed_without_frames(Socket, 2000),
    io:format("TRACE authenticate Closed~n");
main(["trace-expire", PortText, Token]) ->
    Socket = connect(PortText),
    io:format("TRACE connect AwaitingAuth~n"),
    authenticate(Socket, Token),
    io:format("TRACE authenticate Ready~n"),
    send_text(Socket, "seq 1"),
    text(Socket, <<"accepted:1">>),
    io:format("TRACE message(1) nextSeq=2~n"),
    send_text(Socket, "seq 2"),
    text(Socket, <<"accepted:2">>),
    io:format("TRACE message(2) nextSeq=3~nREADY~n"),
    closed_without_frames(Socket, 20000),
    io:format("TRACE invalidate(Expired) Closed~n");
main(["trace-revoke", PortText, Token]) ->
    Socket = connect(PortText),
    io:format("TRACE connect AwaitingAuth~n"),
    authenticate(Socket, Token),
    io:format("TRACE authenticate Ready~nREADY~n"),
    closed_without_frames(Socket, 3000),
    io:format("TRACE invalidate(Revoked) Closed~nCLOSED~n");
main(Args) -> erlang:error({usage, Args}).

connect(PortText) ->
    Port = list_to_integer(PortText),
    {ok, Socket} = gen_tcp:connect({127,0,0,1}, Port, [binary, {active,false}], 3000),
    Key = "dGhlIHNhbXBsZSBub25jZQ==",
    Request = io_lib:format(
        "GET /ws HTTP/1.1\r\nHost: 127.0.0.1:~B\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: ~s\r\nSec-WebSocket-Version: 13\r\n\r\n",
        [Port, Key]),
    ok = gen_tcp:send(Socket, Request),
    {Headers, _Rest} = headers(Socket, <<>>),
    <<"HTTP/1.1 101 ", _/binary>> = Headers,
    Socket.

headers(Socket, Buffer) ->
    case binary:match(Buffer, <<"\r\n\r\n">>) of
        {End, 4} ->
            Split = End + 4,
            {binary:part(Buffer, 0, Split), binary:part(Buffer, Split, byte_size(Buffer) - Split)};
        nomatch ->
            {ok, Bytes} = gen_tcp:recv(Socket, 0, 3000),
            headers(Socket, <<Buffer/binary, Bytes/binary>>)
    end.

authenticate(Socket, Token) ->
    send_text(Socket, "auth " ++ Token),
    text(Socket, <<"ready">>).

send_text(Socket, Text) ->
    Payload = unicode:characters_to_binary(Text),
    Mask = <<17,34,51,68>>,
    Masked = list_to_binary([
        binary:at(Payload, I) bxor binary:at(Mask, I rem 4)
        || I <- lists:seq(0, byte_size(Payload) - 1)
    ]),
    Len = byte_size(Payload),
    true = Len < 126,
    gen_tcp:send(Socket, <<1:1,0:3,1:4,1:1,Len:7,Mask/binary,Masked/binary>>).

text(Socket, Expected) ->
    case frame(Socket, 2000) of
        {1, Expected} -> ok;
        Other -> erlang:error({unexpected_websocket_frame, Other})
    end.

silence(Socket, Timeout) ->
    case gen_tcp:recv(Socket, 2, Timeout) of
        {error, timeout} -> ok;
        Other -> erlang:error({unexpected_websocket_data, Other})
    end.

closed_without_frames(Socket, Timeout) ->
    case frame(Socket, Timeout) of
        {8, _} -> ok;
        {error, closed} -> ok;
        Other -> erlang:error({unexpected_websocket_frame, Other})
    end.

frame(Socket, Timeout) ->
    case gen_tcp:recv(Socket, 2, Timeout) of
        {ok, <<_Fin:1,_Rsv:3,Opcode:4,Masked:1,Len0:7>>} ->
            0 = Masked,
            Len = case Len0 of
                126 -> <<N:16>> = receive_exact(Socket, 2, Timeout), N;
                127 -> <<N:64>> = receive_exact(Socket, 8, Timeout), N;
                _ -> Len0
            end,
            {Opcode, receive_exact(Socket, Len, Timeout)};
        {error, _} = Error -> Error;
        Other -> erlang:error({bad_websocket_frame, Other})
    end.

receive_exact(_Socket, 0, _Timeout) -> <<>>;
receive_exact(Socket, Length, Timeout) ->
    {ok, Bytes} = gen_tcp:recv(Socket, Length, Timeout),
    Bytes.
