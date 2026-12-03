-module(db_cases).
-export([run/1]).

run(Port) ->
    {ok, _} = application:ensure_all_started(epgsql),
    {ok, Observer} = epgsql:connect(opts(Port, "observer")),
    {ok, _} = app_db:start_link(normal, opts(Port, "normal")),
    {ok, Lease, Backend} = app_db:checkout(normal),
    {ok, 1} = write(normal, Lease),
    Parent = self(),
    spawn(fun() -> Parent ! {foreign, app_db:checkout(normal), app_db:finish(normal, Lease, commit)} end),
    receive {foreign, busy, invalid_lease} -> ok after 1500 -> error(owner_not_enforced) end,
    commit = app_db:finish(normal, Lease, commit),
    reject_terminal(normal, Lease),
    1 = count(Observer),
    {ok, Failed, Backend} = app_db:checkout(normal),
    {error, _} = app_db:query(normal, Failed, "INSERT INTO scoped_events(value) VALUES (NULL)", []),
    rollback = app_db:finish(normal, Failed, rollback),
    {ok, Cancelled, Backend} = app_db:checkout(normal),
    {ok, 1} = write(normal, Cancelled),
    rollback = app_db:finish(normal, Cancelled, rollback),
    1 = count(Observer),
    io:format("DB commit and rollback returned backend ~p; duplicate and foreign finish rejected~n", [Backend]),

    {ok, Slow, Backend} = app_db:checkout(normal),
    {error, timeout} = bounded(fun() -> app_db:query(normal, Slow, "SELECT pg_sleep(5)", []) end),
    reject_terminal(normal, Slow),
    {ok, Fresh, AfterTimeout} = app_db:checkout(normal),
    true = Backend =/= AfterTimeout,
    rollback = app_db:finish(normal, Fresh, rollback),

    {Owner, Monitor} = spawn_monitor(fun() ->
        {ok, R, AfterTimeout} = app_db:checkout(normal),
        {ok, 1} = write(normal, R),
        Parent ! owning,
        app_db:query(normal, R, "SELECT pg_sleep(5)", [])
    end),
    receive owning -> ok after 1500 -> error(no_owner) end,
    wait_active(Observer, AfterTimeout, 40),
    exit(Owner, kill),
    receive {'DOWN', Monitor, process, Owner, killed} -> ok after 1000 -> error(owner_alive) end,
    {ok, PostKill, AfterKill} = await_checkout(normal, 50),
    true = AfterKill =/= AfterTimeout,
    rollback = app_db:finish(normal, PostKill, rollback),
    1 = count(Observer),
    io:format("DB timed-out query and dead owner discarded and replaced ~p -> ~p -> ~p~n", [Backend, AfterTimeout, AfterKill]),

    {ok, Idle, AfterKill} = app_db:checkout(normal),
    {ok, 1} = write(normal, Idle),
    wait_gone(Observer, AfterKill, 120),
    reject_terminal(normal, Idle),
    {ok, AfterDeadline, Reopened} = app_db:checkout(normal),
    true = AfterKill =/= Reopened,
    rollback = app_db:finish(normal, AfterDeadline, rollback),
    1 = count(Observer),
    io:format("DB idle lease deadline discarded the backend and rolled back~n"),

    check_timeout(Port, connect_timeout, startup),
    check_timeout(Port, begin_timeout, <<"BEGIN",0>>),
    Proxy = ack_proxy:start(Port, self(), <<"COMMIT",0>>),
    {ok, _} = app_db:start_link(ackloss, opts(Proxy, "ackloss")),
    {ok, Lost, OldFault} = app_db:checkout(ackloss),
    {ok, 1} = write(ackloss, Lost),
    unknown = bounded(fun() -> app_db:finish(ackloss, Lost, commit) end),
    receive {withheld, <<"COMMIT",0>>} -> ok after 1000 -> error(no_commit_ack) end,
    reject_terminal(ackloss, Lost),
    2 = count(Observer),
    {ok, Replaced, NewFault} = app_db:checkout(ackloss),
    true = OldFault =/= NewFault,
    rollback = app_db:finish(ackloss, Replaced, rollback),
    RollbackPort = ack_proxy:start(Port, self(), <<"ROLLBACK",0>>),
    {ok, _} = app_db:start_link(rollbackloss, opts(RollbackPort, "rollbackloss")),
    {ok, Rolled, OldRollback} = app_db:checkout(rollbackloss),
    {ok, 1} = write(rollbackloss, Rolled),
    discarded = bounded(fun() -> app_db:finish(rollbackloss, Rolled, rollback) end),
    reject_terminal(rollbackloss, Rolled),
    lists:foreach(fun(Pid) -> wait_gone(Observer, Pid, 100) end,
                  [Backend, AfterTimeout, OldFault, OldRollback]),
    io:format("DB discarded backends disappeared from pg_stat_activity~n"),
    {ok, AfterRollback, NewRollback} = app_db:checkout(rollbackloss),
    true = OldRollback =/= NewRollback,
    rollback = app_db:finish(rollbackloss, AfterRollback, rollback),
    2 = count(Observer),
    io:format("DB lost COMMIT ACK is unknown with one committed row; lost ROLLBACK ACK discarded and recovered~n"),
    ok.

check_timeout(Port, Name, Policy) ->
    Proxy = ack_proxy:start(Port, self(), Policy),
    {ok, _} = app_db:start_link(Name, opts(Proxy, atom_to_list(Name))),
    {error, timeout} = bounded(fun() -> app_db:checkout(Name) end),
    receive {withheld, Policy} -> ok after 1000 -> error(fault_not_reached) end,
    {ok, Ref, _} = app_db:checkout(Name),
    rollback = app_db:finish(Name, Ref, rollback),
    io:format("DB ~p bounded and next checkout succeeded~n", [Name]).

bounded(Fun) ->
    Start = erlang:monotonic_time(millisecond),
    Value = Fun(),
    true = erlang:monotonic_time(millisecond) - Start < 3000,
    Value.

reject_terminal(Pool, Lease) ->
    invalid_lease = app_db:finish(Pool, Lease, commit),
    invalid_lease = app_db:finish(Pool, Lease, rollback).
write(Pool, Lease) -> app_db:query(Pool, Lease, "INSERT INTO scoped_events(value) VALUES (1)", []).
opts(Port, Name) -> #{host=>{127,0,0,1}, port=>Port, username=>os:getenv("PGUSER"),
    password=>os:getenv("PGPASSWORD"), database=>os:getenv("PGDATABASE"), ssl=>false,
    timeout=>2000, application_name=>Name}.
count(Connection) ->
    {ok, [_], [{N}]} = epgsql:squery(Connection, "SELECT count(*) FROM scoped_events"),
    binary_to_integer(N).
await_checkout(_, 0) -> error(pool_never_recovered);
await_checkout(Pool, Attempts) ->
    case app_db:checkout(Pool) of
        busy -> timer:sleep(10), await_checkout(Pool, Attempts-1);
        Reply -> Reply
    end.
wait_active(_, _, 0) -> error(query_not_active);
wait_active(Connection, Backend, Attempts) ->
    Sql = "SELECT count(*) FROM pg_stat_activity WHERE pid = " ++ integer_to_list(Backend)
        ++ " AND state = 'active' AND query = 'SELECT pg_sleep(5)'",
    case epgsql:squery(Connection, Sql) of
        {ok, [_], [{<<"1">>}]} -> ok;
        {ok, [_], [{<<"0">>}]} -> timer:sleep(10), wait_active(Connection, Backend, Attempts-1)
    end.
wait_gone(_, _, 0) -> error(discarded_backend_still_present);
wait_gone(Connection, Backend, Attempts) ->
    Sql = "SELECT count(*) FROM pg_stat_activity WHERE pid = " ++ integer_to_list(Backend),
    case epgsql:squery(Connection, Sql) of
        {ok, [_], [{<<"0">>}]} -> ok;
        {ok, [_], [{<<"1">>}]} -> timer:sleep(50), wait_gone(Connection, Backend, Attempts-1)
    end.
