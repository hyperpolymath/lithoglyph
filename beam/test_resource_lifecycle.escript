#!/usr/bin/env escript
%% SPDX-License-Identifier: MPL-2.0
%% Pass the directory containing lith_nif.beam, and atom (Zig) or binary (Rustler).

main([Ebin, ModeEncoding]) when ModeEncoding =:= "atom"; ModeEncoding =:= "binary" ->
    true = code:add_patha(filename:absname(Ebin)),
    {module, lith_nif} = code:load_file(lith_nif),
    Mode = fun(M) when ModeEncoding =:= "atom" -> M; (M) -> atom_to_binary(M, utf8) end,
    Temp = case os:getenv("TMPDIR") of false -> "/tmp"; Value -> Value end,
    Dir = filename:join(Temp, "lith-nif-" ++ os:getpid() ++ "-" ++ integer_to_list(erlang:unique_integer([positive]))),
    ok = file:make_dir(Dir),
    DbFile = filename:join(Dir, "lifecycle.lith"),
    try
        {ok, Db} = lith_nif:db_open(list_to_binary(DbFile)),
        {ok, Txn} = lith_nif:txn_begin(Db, Mode(read_write)),
        ok = success(lith_nif:txn_abort(Txn)),
        ok = success(lith_nif:txn_abort(Txn)),
        {ok, Read} = lith_nif:txn_begin(Db, Mode(read_only)),
        ok = success(lith_nif:txn_commit(Read)),
        {ok, _} = lith_nif:schema(Db),
        {ok, Pending} = lith_nif:txn_begin(Db, Mode(read_write)),
        ok = success(lith_nif:db_close(Db)),
        {error, invalid_handle} = lith_nif:txn_commit(Pending),
        ok = success(lith_nif:db_close(Db)),
        Parent = self(),
        {Owner, Monitor} = spawn_monitor(fun() ->
            {ok, Transient} = lith_nif:db_open(list_to_binary(filename:join(Dir, "retained.lith"))),
            {ok, Retained} = lith_nif:txn_begin(Transient, Mode(read_write)),
            Parent ! {self(), Retained}
        end),
        receive
            {Owner, RetainedTxn} ->
                receive {'DOWN', Monitor, process, Owner, normal} -> ok after 5000 -> error(owner_exit_timeout) end,
                erlang:garbage_collect(),
                ok = success(lith_nif:txn_abort(RetainedTxn));
            {'DOWN', Monitor, process, Owner, Reason} -> error({owner_exit, Reason})
        after 5000 -> error(transaction_transfer_timeout)
        end
    after
        file:del_dir_r(Dir)
    end;
main(_) -> halt(2).

success(ok) -> ok;
success({ok, ok}) -> ok.
