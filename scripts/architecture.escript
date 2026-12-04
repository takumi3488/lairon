#!/usr/bin/env escript

main(["source", Package]) ->
    Main = "src/" ++ Package ++ ".gleam",
    App = "src/application/classify.gleam",
    Save = "src/application/save_positive.gleam",
    Routes = "src/transport/routes.gleam",
    Socket = "src/transport/socket.gleam",
    Db = "src/app_db.erl",
    Expected = [Main, App, Save, Routes, Socket, Db],
    expect(lists:sort(Expected), files("src"), gleam_inventory),
    expect(["bridge/cure_abi.erl"], files("bridge"), bridge_inventory),
    expect(["domain/positive.cure"], files("domain"), domain_inventory),
    gleam(Main, ["application/save_positive", "gleam/erlang/process",
                 "gleam/http/request", "gleam/int", "gleam/io", "mist",
                 "transport/routes", "transport/socket", "wisp", "wisp/wisp_mist"], []),
    gleam(Routes, ["application/classify", "application/save_positive",
                   "gleam/http", "gleam/http/request", "gleam/http/response",
                   "gleam/int", "gleam/json", "gleam/list",
                   "gleam/string", "wisp"], []),
    gleam(Socket, ["application/save_positive", "gleam/erlang/process",
                   "gleam/int", "gleam/option", "mist"], []),
    gleam(App, ["gleam/dynamic", "gleam/dynamic/decode", "gleam/result"],
          [<<"@external(erlang, \"cure_abi\", \"classify\")">>]),
    gleam(Save, ["application/classify"],
          [<<"@external(erlang, \"app_db\", \"start\")">>,
           <<"@external(erlang, \"app_db\", \"role\")">>,
           <<"@external(erlang, \"app_db\", \"save_positive\")">>]),
    erlang_source(Db),
    {ok, Domain} = file:read_file("domain/positive.cure"),
    % Closed source profile for this one starter decision, not a Cure parser.
    Pattern = "\\A\\s*mod Domain\\.Positive\\s+fn classify\\(value: Int\\) -> Atom = pickup"
              "\\s+value > 0 -> :positive\\s+else -> :nonpositive\\s*\\z",
    expect(match, re:run(Domain, Pattern, [{capture, none}]), pure_cure_profile);
main(["beam", Package, Ship]) ->
    Ebin = filename:join([Ship, Package, "ebin"]),
    Roles = [{Package, main}, {Package ++ "@@main", gleam_boot},
             {"transport@routes", routes}, {"transport@socket", socket},
             {"application@classify", app}, {"application@save_positive", save},
             {"app_db", db}, {"cure_abi", bridge},
             {"Cure.Domain.Positive", domain}],
    expect(lists:sort([Name ++ ".beam" || {Name, _} <- Roles]),
           lists:sort([filename:basename(F) || F <- filelib:wildcard(Ebin ++ "/*.beam")]), beam_inventory),
    lists:foreach(fun({Name, Role}) -> beam(Ebin, Name, Role) end, Roles),
    {ok, Lock} = file:read_file("manifest.toml"),
    {match, Apps} = re:run(Lock, "otp_app = \"([a-z0-9_]+)\"", [global, {capture, [1], list}]),
    %% gleeunit is dev-only and must not be included in the Erlang shipment.
    RuntimeApps = lists:sort([Package | lists:append(Apps)] -- ["gleeunit"]),
    expect(RuntimeApps,
           lists:sort([filename:basename(F, ".app") || F <- filelib:wildcard(Ship ++ "/*/ebin/*.app")]),
           runtime_dependency_closure),
    expect([], [P || P <- files(Ship), lists:member(filename:extension(P), [".so", ".dylib", ".nif"])],
           native_runtime_files).

files(Dir) ->
    lists:sort(filelib:fold_files(Dir, ".*", true, fun(P, Acc) -> [P | Acc] end, [])).

gleam(Path, Allowed, Externals) ->
    {ok, Text} = file:read_file(Path),
    Imports = captures(Text, "^\\s*import\\s+([a-z0-9_/]+)"),
    expect([], Imports -- [list_to_binary(M) || M <- Allowed], {imports, Path}),
    expect(Externals, captures(Text, "(@[^\\r\\n]+)"), {externals, Path}).

erlang_source(Path) ->
    {ok, Text} = file:read_file(Path),
    expect([<<"app_db">>], captures(Text, "^-module\\(([^)]+)\\)\\."), {module, Path}),
    expect([<<"epgsql/include/epgsql.hrl">>],
           captures(Text, "^-include_lib\\(\"([^\"]+)\"\\)"), {includes, Path}).

captures(Text, Pattern) ->
    case re:run(Text, Pattern, [global, multiline, {capture, [1], binary}]) of
        {match, Captures} -> lists:append(Captures);
        nomatch -> []
    end.

beam(Ebin, Name, Role) ->
    {ok, {Module, [{imports, Imports}, {exports, Exports}]}} =
        beam_lib:chunks(filename:join(Ebin, Name ++ ".beam"), [imports, exports]),
    expect(Name, atom_to_list(Module), module_name),
    case Role of
        bridge -> check_abi_exports(Exports);
        domain -> check_abi_exports(Exports);
        _ -> ok
    end,
    expect([], [Import || Import <- Imports, not allowed(Role, Import)], {beam_imports, Name}).

check_abi_exports(Exports) ->
    expect([{classify, 1}, {module_info, 0}, {module_info, 1}], lists:sort(Exports), abi_exports).

allowed(_, {erlang, get_module_info, A}) when A =:= 1; A =:= 2 -> true;
allowed(domain, _) -> false;
allowed(bridge, {'Cure.Domain.Positive', classify, 1}) -> true;
allowed(bridge, _) -> false;
allowed(app, {cure_abi, classify, 1}) -> true;
allowed(save, {'application@classify', positive, 1}) -> true;
allowed(save, {app_db, F, A}) ->
    lists:member({F, A}, [{start, 0}, {role, 1}, {save_positive, 1}]);
allowed(routes, {'application@classify', positive, 1}) -> true;
allowed(routes, {'application@save_positive', F, A}) ->
    lists:member({F, A}, [{role, 1}, {run, 1}]);
allowed(socket, {'application@save_positive', role, 1}) -> true;
allowed(main, {'application@save_positive', start, 0}) -> true;
allowed(main, {'transport@routes', F, A}) -> lists:member({F, A}, [{handle, 2}, {openapi, 0}]);
allowed(main, {'transport@socket', handle, 1}) -> true;
allowed(gleam_boot, {application, ensure_all_started, 1}) -> true;
allowed(gleam_boot, {init, stop, 1}) -> true;
allowed(gleam_boot, {'gleam@string', inspect, 1}) -> true;
allowed(gleam_boot, {io, F, A}) -> lists:member({F, A}, [{format, 3}, {setopts, 2}]);
allowed(gleam_boot, {io_lib, format, 2}) -> true;
allowed(gleam_boot, {string, replace, 4}) -> true;
allowed(gleam_boot, {erlang, F, A}) ->
    lists:member({F, A}, [{atom_to_binary, 1}, {error, 1}, {integer_to_binary, 1},
                          {process_flag, 2}, {spawn_link, 1}]);
allowed(gleam_boot, _) -> false;
allowed(main, {gleam_erlang_ffi, sleep_forever, 0}) -> true;
allowed(main, {gleam_stdlib, println, 1}) -> true;
allowed(main, {erlang, F, A}) -> lists:member({F, A}, [{error, 1}, {integer_to_binary, 1}]);
allowed(routes, {gleam_stdlib, parse_int, 1}) -> true;
allowed(routes, {string, lowercase, 1}) -> true;
allowed(routes, {erlang, F, A}) -> lists:member({F, A}, [{element, 2}, {integer_to_binary, 1}]);
allowed(socket, {gleam_stdlib, parse_int, 1}) -> true;
allowed(socket, {gleam_erlang_ffi, new_selector, 0}) -> true;
allowed(socket, {erlang, F, A}) ->
    lists:member({F, A}, [{'+', 2}, {element, 2}, {integer_to_binary, 1}]);
allowed(db, {erlang, F, A}) ->
    lists:member({F, A}, [{'-', 2}, {byte_size, 1}, {cancel_timer, 2}, {demonitor, 2},
                          {element, 2}, {error, 1}, {exit, 2}, {length, 1},
                          {list_to_integer, 1}, {map_get, 2}, {monitor, 2},
                          {process_flag, 2}, {self, 0}, {start_timer, 3}]);
allowed(db, {Module, _, _}) ->
    lists:member(Module, [crypto, epgsql_cmd_connect, epgsql_sock, epgsqla,
                          gen_server, lists, maps, os, re, timer]);
allowed(Role, {Module, _, _}) ->
    lists:member(Module, modules(Role)).

modules(main) -> [mist, wisp, 'wisp@wisp_mist', 'gleam@http@request'];
modules(routes) -> ['gleam@http', 'gleam@http@request', 'gleam@http@response',
                    'gleam@int', 'gleam@json', 'gleam@list', 'gleam@string',
                    gleam_stdlib, wisp];
modules(socket) -> ['gleam@erlang@process', 'gleam@int', 'gleam@option',
                    gleam_stdlib, mist];
modules(app) -> ['gleam@dynamic@decode', 'gleam@result'];
modules(save) -> [].

expect(Expected, Expected, _) -> ok;
expect(Expected, Actual, Label) ->
    io:format(standard_error, "~p: expected ~p, got ~p~n", [Label, Expected, Actual]),
    halt(1).
