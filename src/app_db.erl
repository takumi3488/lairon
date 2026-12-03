-module(app_db).
-behaviour(gen_server).
-export([start/0, start_link/2, role/1, save_positive/1, checkout/1, query/4, finish/3]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, format_status/1]).
-include_lib("epgsql/include/epgsql.hrl").

-define(STEP, 1200).
-define(LEASE, 4500).

start() ->
    Opts = #{host => required("PGHOST"), port => list_to_integer(required("PGPORT")),
             username => required("PGUSER"), password => optional("PGPASSWORD"),
             database => required("PGDATABASE"), application_name => "temple_t_app"},
    {ok, _} = start_link(app_db, Opts),
    nil.
required(Key) ->
    case os:getenv(Key) of false -> error({missing_environment, Key}); "" -> error({missing_environment, Key}); V -> V end.
optional(Key) -> case os:getenv(Key) of false -> ""; V -> V end.

start_link(Name, Opts) -> gen_server:start_link({local, Name}, ?MODULE, Opts, []).
checkout(Pool) -> gen_server:call(Pool, checkout, 3500).
query(Pool, Lease, Sql, Args) -> gen_server:call(Pool, {query, Lease, Sql, Args}, 3500).
finish(Pool, Lease, Action) -> gen_server:call(Pool, {finish, Lease, Action}, 3500).

role(Token) when is_binary(Token), byte_size(Token) =:= 64 ->
    case re:run(Token, <<"\\A[A-Za-z0-9_-]{64}\\z">>, [{capture, none}]) of
        match ->
            case scoped(app_db, fun(Ref) ->
                query(app_db, Ref,
                      "SELECT role FROM app_sessions WHERE token_digest = $1 AND revoked_at IS NULL AND expires_at > clock_timestamp()",
                      [crypto:hash(sha256, Token)])
            end) of
                {ok, _, [{<<"writer">>}]} -> <<"writer">>;
                {ok, _, [{<<"reader">>}]} -> <<"reader">>;
                {ok, _, []} -> <<"invalid">>;
                _ -> <<"unavailable">>
            end;
        nomatch -> <<"invalid">>
    end;
role(_) -> <<"invalid">>.

save_positive(Value) ->
    case scoped(app_db, fun(Ref) ->
        query(app_db, Ref, "INSERT INTO positives (value) VALUES ($1)", [Value])
    end) of
        {ok, 1} -> <<"saved">>;
        {error, unknown} -> <<"unknown">>;
        _ -> <<"unavailable">>
    end.

scoped(Pool, Work) ->
    try scoped_transaction(Pool, Work) catch exit:_ -> {error, unavailable} end.

scoped_transaction(Pool, Work) ->
    case acquire(Pool, 10) of
        {ok, Ref, _} ->
            case Work(Ref) of
                {error, _} = WorkError ->
                    _ = finish(Pool, Ref, rollback),
                    WorkError;
                Value ->
                    Terminal = try finish(Pool, Ref, commit) catch exit:_ -> unknown end,
                    case Terminal of
                        commit -> Value;
                        unknown -> {error, unknown};
                        _ -> {error, unavailable}
                    end
            end;
        _ -> {error, unavailable}
    end.

% Capacity wait only; no command is repeated after a lease is acquired.
acquire(Pool, Wait) ->
    case checkout(Pool) of
        busy when Wait > 0 -> timer:sleep(10), acquire(Pool, Wait - 1);
        Result -> Result
    end.

init(Opts) ->
    process_flag(trap_exit, true),
    {ok, #{opts => Opts#{timeout => 2 * ?STEP, ssl => false, codecs => []}, conn => none, lease => none, pending => none}}.

% OTP crash/status reports must not expose credentials, query arguments, or tokens.
format_status(Status) -> maps:without([log, message, reason], Status#{state => redacted}).

handle_call(checkout, {Caller, _} = From, #{lease := none, pending := none} = S) ->
    Lease = monitor(process, Caller),
    LeaseTimer = erlang:start_timer(?LEASE, self(), {lease, Lease}),
    Next = S#{lease => {Caller, Lease, LeaseTimer}},
    case maps:get(conn, S) of
        none ->
            {ok, Conn} = epgsql_sock:start_link(),
            Opts = epgsql_cmd_connect:opts_hide_password(maps:get(opts, S)),
            Cmd = epgsql_sock:async_command(Conn, cast, epgsql_cmd_connect, Opts),
            pending(connect, From, Cmd, Next#{conn => Conn});
        Conn -> pending(begin_tx, From, epgsqla:squery(Conn, "BEGIN"), Next)
    end;
handle_call(checkout, _, S) -> {reply, busy, S};
handle_call({query, Lease, Sql, Args}, {Caller, _} = From,
            #{lease := {Caller, Lease, _}, pending := none, conn := Conn} = S) ->
    pending({parse, Args}, From, epgsqla:parse(Conn, Sql), S);
handle_call({finish, Lease, Action}, {Caller, _} = From,
            #{lease := {Caller, Lease, _}, pending := none, conn := Conn} = S)
  when Action =:= commit; Action =:= rollback ->
    Sql = case Action of commit -> "COMMIT"; rollback -> "ROLLBACK" end,
    pending(Action, From, epgsqla:squery(Conn, Sql), S);
handle_call(_, _, S) -> {reply, invalid_lease, S}.

pending(Stage, From, Cmd, S) ->
    Timer = erlang:start_timer(?STEP, self(), {step, Cmd}),
    {noreply, S#{pending => {Stage, From, Cmd, Timer}}}.
handle_cast(_, S) -> {noreply, S}.

handle_info({Conn, Cmd, Reply}, #{conn := Conn, pending := {Stage, From, Cmd, Timer}} = S) ->
    cancel(Timer),
    finish_step(Stage, From, Reply, S#{pending => none});
handle_info({timeout, Timer, {step, Cmd}}, #{pending := {_, _, Cmd, Timer}} = S) -> discard(timeout, S);
handle_info({timeout, Timer, {lease, Ref}}, #{lease := {_, Ref, Timer}} = S) -> discard(timeout, S);
handle_info({'DOWN', Ref, process, Owner, _}, #{lease := {Owner, Ref, _}} = S) -> discard(owner_down, S);
handle_info({'EXIT', Conn, _}, #{conn := Conn} = S) -> discard(connection_lost, S);
handle_info(_, S) -> {noreply, S}.

finish_step(connect, From, connected, #{conn := Conn} = S) ->
    pending(begin_tx, From, epgsqla:squery(Conn, "BEGIN"), S);
finish_step(begin_tx, From, {ok, [], []}, #{conn := Conn, lease := {_, Ref, _}} = S) ->
    case driver(Conn, get_backend_pid) of
        Pid when is_integer(Pid) -> gen_server:reply(From, {ok, Ref, Pid}), {noreply, S};
        _ -> fail_step(begin_tx, From, S)
    end;
finish_step({parse, Args}, From, {ok, #statement{types = Types} = Statement},
            #{conn := Conn} = S) when length(Types) =:= length(Args) ->
    pending(query, From, epgsqla:equery(Conn, Statement, lists:zip(Types, Args)), S);
finish_step({parse, _}, From, {error, _} = Error, #{conn := Conn} = S) ->
    pending({sync, Error}, From, epgsqla:sync(Conn), S);
finish_step({sync, Error}, From, ok, S) ->
    gen_server:reply(From, Error), {noreply, S};
finish_step(query, From, {error, #error{}} = Reply, S) ->
    gen_server:reply(From, Reply), {noreply, S};
finish_step(query, From, Reply, S) when is_tuple(Reply), element(1, Reply) =:= ok ->
    gen_server:reply(From, Reply), {noreply, S};
finish_step(Stage, From, {ok, [], []}, #{conn := Conn} = S) when Stage =:= commit; Stage =:= rollback ->
    case driver(Conn, get_cmd_status) of
        {ok, Stage} -> gen_server:reply(From, Stage), {noreply, clear_lease(S)};
        _ -> fail_step(Stage, From, S)
    end;
finish_step(Stage, From, _, S) -> fail_step(Stage, From, S).

fail_step(Stage, From, S) ->
    gen_server:reply(From, failure(Stage, unavailable)),
    discard(unavailable, S).
failure(commit, _) -> unknown;
failure(rollback, _) -> discarded;
failure(_, Reason) -> {error, Reason}.

discard(Reason, #{conn := Conn, pending := Pending} = S) ->
    case Pending of
        none -> ok;
        {Stage, From, _, Timer} -> cancel(Timer), gen_server:reply(From, failure(Stage, Reason))
    end,
    case Conn of none -> ok; _ -> exit(Conn, kill) end,
    {noreply, clear_lease(S#{conn => none, pending => none})}.
clear_lease(#{lease := {_, Ref, Timer}} = S) ->
    demonitor(Ref, [flush]), cancel(Timer), S#{lease => none};
clear_lease(S) -> S.
cancel(Timer) -> erlang:cancel_timer(Timer, [{async, true}, {info, false}]), ok.
driver(Conn, Request) ->
    try gen_server:call(Conn, Request, 100) catch exit:_ -> unavailable end.
