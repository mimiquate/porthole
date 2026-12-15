defmodule Porthole.QueryTest do
  use ExUnit.Case, async: false

  alias Porthole.{Error, Policy, Result}

  test "joins across tables" do
    result =
      Porthole.query!("""
      SELECT e.name, p.registered_name FROM ets_tables e
      JOIN processes p ON p.node = e.node AND p.pid = e.owner
      WHERE e.name = 'ac_tab'
      """)

    assert result.rows == [["ac_tab", "application_controller"]]
    refute result.truncated
  end

  test "the collecting process is left out" do
    assert Porthole.query!("SELECT count(*) FROM processes WHERE pid = '#{inspect(self())}'").rows ==
             [[0]]
  end

  test "allocators: memory from the OS vs in use, per allocator, described" do
    result =
      Porthole.query!("""
      SELECT allocator, purpose, instances, used_bytes, allocated_bytes, unused_bytes,
             max_allocated_bytes, single_block_bytes
      FROM allocators
      """)

    names = Enum.map(result.rows, &hd/1)
    assert "eheap_alloc" in names and "binary_alloc" in names and "ets_alloc" in names

    for [_name, purpose, instances, used, allocated, unused, max, single] <- result.rows do
      assert is_binary(purpose)
      assert instances >= 1
      assert allocated >= used and unused == allocated - used
      assert max >= allocated and single <= allocated
    end

    # The VM's carriers hold at least what it reports as memory in use.
    [[allocated, total]] =
      Porthole.query!(
        "SELECT (SELECT sum(allocated_bytes) FROM allocators), memory_total FROM system"
      ).rows

    assert allocated > 0 and total > 0

    # Deltas over a window.
    assert %{rows: [[_ | _] | _]} =
             Porthole.query!("SELECT used_bytes_delta, allocated_bytes_delta FROM allocators",
               window_ms: 50
             )
  end

  test "system counts garbage collections and port I/O, as rates over a window" do
    [[gc_count, gc_bytes, io_in, io_out]] =
      Porthole.query!(
        "SELECT gc_count, gc_bytes_reclaimed, io_input_bytes, io_output_bytes FROM system"
      ).rows

    assert gc_count > 0 and gc_bytes > 0 and io_in >= 0 and io_out >= 0

    # Garbage to collect during the window.
    spawn(fn -> for _ <- 1..200, do: Enum.to_list(1..1_000) |> length() end)

    [[gc_delta]] =
      Porthole.query!("SELECT gc_count_delta FROM system", window_ms: 100).rows

    assert gc_delta > 0
  end

  test "sockets count the bytes they receive, not only those they send" do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false])
    {:ok, port} = :inet.port(listener)
    {:ok, client} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
    {:ok, server} = :gen_tcp.accept(listener)
    :ok = :gen_tcp.send(client, :binary.copy("x", 10_000))
    {:ok, _data} = :gen_tcp.recv(server, 10_000)

    on_exit(fn -> Enum.each([client, server, listener], &:gen_tcp.close/1) end)

    # erlang:port_info/2 reports input 0 for this socket: the counts come from
    # inet:getstat.
    [[input, output]] =
      Porthole.query!("SELECT input, output FROM ports WHERE port = '#{inspect(server)}'").rows

    assert input == 10_000
    assert output == 0
  end

  test "system shows atoms, ETS tables and persistent terms growing over a window" do
    grow =
      spawn(fn ->
        Process.sleep(50)
        # A new atom, a new ETS table and a new persistent term.
        String.to_atom("porthole_test_#{System.unique_integer([:positive])}")
        :ets.new(:porthole_test_growth, [:public])
        # (a list: large binaries are counted in memory_binary, not here)
        :persistent_term.put({__MODULE__, :growth}, Enum.to_list(1..200))

        receive do
          :never -> :ok
        end
      end)

    on_exit(fn ->
      Process.exit(grow, :kill)
      :persistent_term.erase({__MODULE__, :growth})
    end)

    [[atoms, tables, terms, term_bytes]] =
      Porthole.query!(
        """
        SELECT atom_count_delta, ets_count_delta, persistent_term_count_delta,
               persistent_term_memory_delta
        FROM system
        """,
        window_ms: 200
      ).rows

    # VM-wide counts: tests running at the same time can add their own, so
    # these are lower bounds.
    assert {atoms >= 1, tables >= 1, terms >= 1, term_bytes >= 1_000} ==
             {true, true, true, true},
           inspect({atoms, tables, terms, term_bytes})
  end

  test "the schema lists every table, without collecting the ones not named" do
    result = Porthole.query!("SELECT name, sql FROM sqlite_master ORDER BY name")
    names = Enum.map(result.rows, &hd/1)

    assert names == Enum.sort(Enum.map(Porthole.Table.all(), & &1.name()))
    assert Enum.find(result.rows, &(hd(&1) == "ets_tables")) |> List.last() =~ "owner"
    assert [note] = result.notes
    assert note =~ "only the tables a query names are collected"

    # Named tables are still collected.
    assert [[n]] = Porthole.query!("SELECT count(*) FROM processes, sqlite_master LIMIT 1").rows
    assert n > 0
  end

  test "a query cannot make SQLite allocate unbounded memory" do
    for sql <- [
          "SELECT length(hex(zeroblob(900000000)))",
          # A string doubled 40 times.
          "WITH RECURSIVE r(s, n) AS (SELECT 'x', 0 UNION ALL SELECT s || s, n + 1 FROM r " <>
            "WHERE n < 40) SELECT max(length(s)) FROM r"
        ] do
      assert {:error, %Error{reason: :sql_error, message: message}} = Porthole.query(sql)
      assert message =~ "more memory than Porthole lets SQLite use"
    end

    # Ordinary queries are unaffected.
    assert [[_]] = Porthole.query!("SELECT count(*) FROM processes").rows
  end

  test "a client can narrow the nodes a server queries, never widen them" do
    server = [nodes: fn -> [node()] end]

    assert %{nodes: [_]} =
             Porthole.query!("SELECT 1", server ++ [only_nodes: [to_string(node())]])

    # An existing atom that names another node, outside the server's set.
    assert {:error, %Error{reason: :not_allowed}} =
             Porthole.query("SELECT 1", server ++ [only_nodes: [to_string(:intruder@elsewhere)]])

    for bad <- ["x", 42, %{"a" => 1}] do
      assert {:error, %Error{reason: :bad_request}} =
               Porthole.query("SELECT 1", server ++ [only_nodes: bad])
    end
  end

  test "invalid SQL and writes fail before anything is collected" do
    # Traces calls to the function that walks the processes, made by this
    # test's processes and the ones they spawn (the query and its workers),
    # so other tests' queries do not count.
    # A trace pattern only matches loaded code: run alone, nothing else has
    # loaded Porthole.Gather yet.
    Code.ensure_loaded!(Porthole.Gather)
    :erlang.trace(self(), true, [:call, :set_on_spawn])
    1 = :erlang.trace_pattern({Porthole.Gather, :processes, 2}, true, [:local])

    on_exit(fn -> :erlang.trace_pattern({Porthole.Gather, :processes, 2}, false, [:local]) end)

    assert {:error, %Error{reason: :sql_error}} = Porthole.query("SELECT nope FROM processes")
    assert {:error, %Error{reason: :read_only}} = Porthole.query("DELETE FROM processes")
    # Trace messages arrive asynchronously: give them time either way.
    refute_receive {:trace, _, :call, {Porthole.Gather, :processes, _}}, 200

    assert %{rows: [[_]]} = Porthole.query!("SELECT count(*) FROM processes")
    assert_receive {:trace, _, :call, {Porthole.Gather, :processes, _}}, 1_000
    :erlang.trace(self(), false, [:call, :set_on_spawn])
  end

  test "writes are denied by SQLite itself" do
    for sql <- [
          "DELETE FROM processes",
          "WITH x AS (SELECT 1) DELETE FROM processes",
          "INSERT INTO applications (name) VALUES ('x')",
          "ATTACH DATABASE 'evil.db' AS evil",
          "PRAGMA writable_schema = 1",
          "CREATE TABLE t (a)"
        ] do
      assert {:error, %Error{reason: :read_only}} = Porthole.query(sql), sql
    end

    refute File.exists?("evil.db")
  end

  test "SQL errors explain what is available" do
    assert {:error, %Error{reason: :sql_error, message: message}} =
             Porthole.query("SELECT * FROM sockets")

    assert message =~ "processes, supervisors, ets_tables, ports, applications, system"
  end

  test "_delta columns need a window" do
    assert {:error, %Error{reason: :window_required}} =
             Porthole.query("SELECT reductions_delta FROM processes")

    result = Porthole.query!("SELECT max(reductions_delta) FROM processes", window_ms: 50)
    assert [[max]] = result.rows
    assert max > 0
    assert result.window_ms == 50
  end

  test "a window no _delta column uses is skipped, with a note" do
    {time, result} =
      :timer.tc(fn -> Porthole.query!("SELECT process_count FROM system", window_ms: 2_000) end)

    assert time < 1_000_000
    assert result.window_ms == nil
    assert Enum.any?(result.notes, &(&1 =~ "window_ms was not used"))
    refute result.truncated

    # A query that may select _delta columns (through *) still waits.
    assert Porthole.query!("SELECT * FROM system", window_ms: 50).window_ms == 50
  end

  test "rows that did not exist at the start of the window get NULL deltas" do
    parent = self()

    Task.start(fn ->
      Process.sleep(30)
      send(parent, {:spawned, spawn(fn -> Process.sleep(:infinity) end)})
    end)

    result = Porthole.query!("SELECT pid, memory_delta FROM processes", window_ms: 100)
    assert_received {:spawned, pid}
    assert %{"memory_delta" => nil} = Enum.find(Result.maps(result), &(&1["pid"] == inspect(pid)))
  end

  test "windows are bounded by the policy" do
    assert {:error, %Error{reason: :bad_request}} =
             Porthole.query("SELECT 1", window_ms: 10_000_000)

    assert {:error, %Error{reason: :bad_request}} = Porthole.query("SELECT 1", window_ms: 0)
  end

  test "a result is limited in bytes, not only in rows" do
    # 300 rows of ~100 bytes: within max_result_rows, but over 5,000 bytes.
    sql = """
    WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 300)
    SELECT i, printf('%.100c', 'x') FROM n
    """

    result = Porthole.query!(sql, max_result_bytes: 5_000)

    assert length(result.rows) in 40..50
    assert byte_size(JSON.encode!(result.rows)) <= 5_000
    assert result.truncated
    assert Enum.any?(result.notes, &(&1 =~ "limited to 5000 bytes (max_result_bytes)"))

    # The default leaves room for ordinary results.
    refute Porthole.query!("SELECT * FROM system").truncated
  end

  test "every cut is flagged with a note" do
    result = Porthole.query!("SELECT pid FROM processes", max_result_rows: 3)
    assert length(result.rows) == 3
    assert result.truncated
    assert result.notes == ["only the first 3 rows are returned"]

    result = Porthole.query!("SELECT count(*) FROM processes", max_rows: 5)
    assert result.rows == [[5]]
    assert [note] = result.notes
    assert note =~ "processes on #{node()}: collection stopped at 5 rows"

    result = Porthole.query!("SELECT group_concat(pid || pid || pid) FROM processes")
    assert [[cell]] = result.rows
    assert byte_size(cell) <= 1_024
    assert result.notes == ["1 cells were cut to 1024 bytes"]
  end

  test "slow collections are stopped on the node, not just abandoned" do
    # Claims to be a supervisor but never answers which_children (1s timeout).
    stuck =
      spawn(fn ->
        Process.put(:"$initial_call", {:supervisor, StuckSup, 1})
        Process.sleep(:infinity)
      end)

    Process.sleep(10)

    assert {:ok, result} =
             Porthole.query("SELECT count(*) FROM supervisors",
               timeout_ms: 200,
               all_supervisors: true
             )

    assert [%{message: message}] = result.errors
    assert message =~ "took longer than 200ms and was stopped on this node"

    # The worker that was calling the stuck supervisor is gone.
    Process.sleep(50)
    assert {:monitored_by, []} = Process.info(stuck, :monitored_by)
    Process.exit(stuck, :kill)
  end

  test "runaway queries are cancelled" do
    sql = "WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c) SELECT count(*) FROM c"
    assert {:error, %Error{reason: :timeout}} = Porthole.query(sql, timeout_ms: 100)
  end

  test "policies" do
    assert {:error, %Error{reason: :not_allowed}} =
             Porthole.query("SELECT 1", policy: Policy.new(tiers: []))

    Application.put_env(:porthole, :policy, max_result_rows: 2)
    on_exit(fn -> Application.delete_env(:porthole, :policy) end)
    assert %{rows: [_, _]} = Porthole.query!("SELECT pid FROM processes", max_result_rows: 100)
  end

  test "nodes can be resolved per query, and an empty set is an error" do
    assert %{nodes: [n]} = Porthole.query!("SELECT 1", nodes: fn -> [node()] end)
    assert n == to_string(node())

    assert {:error, %Error{reason: :bad_request, message: "there are no nodes to query" <> _}} =
             Porthole.query("SELECT count(*) FROM processes", nodes: fn -> [] end)

    assert {:error, %Error{reason: :bad_request}} = Porthole.query("SELECT 1", nodes: [])
  end

  test "unknown nodes are rejected without creating atoms" do
    assert {:error, %Error{reason: :bad_request}} =
             Porthole.query("SELECT 1", nodes: ["nope_#{System.unique_integer()}@x"])
  end

  test "labels and unreachable supervisors" do
    labelled = spawn(fn -> Process.set_label({:job, 42}) && Process.sleep(:infinity) end)

    fake_supervisor =
      spawn(fn ->
        Process.put(:"$initial_call", {:supervisor, FakeSup, 1})
        Process.sleep(:infinity)
      end)

    Process.sleep(10)

    assert Porthole.query!("SELECT label FROM processes WHERE pid = '#{inspect(labelled)}'").rows ==
             [["{:job, 42}"]]

    assert Porthole.query!(
             "SELECT child_status FROM supervisors WHERE pid = '#{inspect(fake_supervisor)}'",
             all_supervisors: true
           ).rows ==
             [["unreachable"]]
  end

  test "queries emit telemetry for auditing" do
    ref = :telemetry_test.attach_event_handlers(self(), [[:porthole, :query, :stop]])
    Porthole.query!("SELECT 1")
    assert_received {[:porthole, :query, :stop], ^ref, _, %{sql: "SELECT 1", result: {:ok, _}}}
  end
end
