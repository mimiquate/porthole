defmodule Porthole.Query do
  @moduledoc """
  Runs SQL over a throwaway, in-memory SQLite database.

  SQLite is not a replica of the node. For every query Porthole:

    1. finds which tables the SQL mentions,
    2. collects those tables right now, on every requested node,
    3. loads the rows into a new in-memory database (with a `node` column),
    4. runs the query with a time budget and a row cap, and
    5. discards the database.

  SQLite brings the query language: joins, `GROUP BY`, aggregates, subqueries
  and `ORDER BY ... LIMIT`, so agents compose questions instead of calling
  one narrow tool per question.

  Read-only access is enforced by a SQLite authorizer, installed after the
  data is loaded, that denies every write, `ATTACH`, `PRAGMA` and schema
  change.

  Every query emits `[:porthole, :query, :start | :stop | :exception]`
  telemetry events with the SQL and outcome, for audit logging.
  """

  # exqlite is optional: only the querying node needs it.
  @compile {:no_warn_undefined, Exqlite.Sqlite3}

  alias Exqlite.Sqlite3
  alias Porthole.{Collector, Error, Limiter, Policy, Result, Table, Term, Trace}

  @deny ~w(attach detach pragma insert update delete create_table drop_table create_index
           drop_index create_trigger drop_trigger create_view drop_view alter_table reindex
           analyze savepoint transaction create_temp_table create_temp_index create_temp_trigger
           create_temp_view drop_temp_table drop_temp_index drop_temp_trigger drop_temp_view
           create_vtable drop_vtable)a

  @max_cell_bytes 1_024

  @doc """
  Runs `sql`. Options:

    * `:window_ms` - sample over a window, adding `_delta` columns.
    * `:nodes` - `nil` (this node), `:all` (this node and every connected
      one), a list of node names, or a zero-arity function returning one of
      those, called for every query (e.g. a sidecar's current cluster).
    * `:only_nodes` - a subset of those, requested by a client (the MCP
      tool's `nodes` argument). It can only narrow `:nodes` (with no `:nodes`,
      this node and the connected ones); any other node is refused.
    * `:policy` - the session `Porthole.Policy`.
    * `:client` - who is asking (e.g. a token id). Identified clients are
      subject to the policy's `:queries_per_minute`; every query is subject
      to `:max_concurrent`. See `Porthole.Limiter`.
    * `:max_result_rows`, `:max_result_bytes`, `:max_rows`, `:timeout_ms` -
      narrow the policy for this request.
    * `:all_supervisors` - find supervisors by scanning every process,
      instead of walking the applications' supervision trees. Also finds
      supervisors outside those trees, at a cost proportional to the number
      of processes. Default `false`.
    * `:trace` - trace during the window, filling a trace table (see
      `Porthole.Trace`). Needs `:window_ms` and the `:trace` tier.
  """
  @spec run(String.t(), keyword()) :: {:ok, Result.t()} | {:error, Error.t()}
  def run(sql, opts \\ []) do
    :telemetry.span([:porthole, :query], %{sql: sql}, fn ->
      # In a process of its own: a query briefly holds a lot of data, and a
      # long-lived caller (an HTTP connection) would otherwise keep the heap
      # it grew to.
      result = fn -> do_run(sql, opts) end |> Task.async() |> Task.await(:infinity)
      {result, %{sql: sql, result: result}}
    end)
  end

  @doc "Whether this node can run queries (i.e. the SQLite NIF is available)."
  @spec available?() :: boolean()
  def available?, do: Code.ensure_loaded?(Sqlite3)

  defp do_run(sql, opts) do
    policy =
      Policy.environment()
      |> Policy.intersect(opts[:policy] || Policy.new())
      |> Policy.intersect(
        Policy.new(
          Keyword.take(opts, [:max_rows, :max_result_rows, :max_result_bytes, :timeout_ms])
        )
      )

    window = opts[:window_ms]

    with :ok <- Policy.authorize(policy, :observe),
         :ok <- check_window(window, policy),
         {:ok, trace} <- Trace.parse(opts[:trace]),
         :ok <- check_trace(trace, window, policy),
         {:ok, nodes} <- nodes(opts[:nodes]),
         {:ok, nodes} <- only(nodes, opts[:only_nodes], opts[:nodes]),
         :ok <- check_trace_nodes(trace, nodes),
         :ok <- Policy.authorize_nodes(policy, nodes),
         {:ok, ticket} <- Limiter.acquire(opts[:client], policy, trace != nil) do
      try do
        run_admitted(sql, nodes, window, policy, opts[:all_supervisors] == true, trace)
      after
        Limiter.release(ticket)
      end
    end
  end

  defp run_admitted(sql, nodes, window, policy, all_supervisors, trace) do
    tables =
      for table <- Table.all() ++ Table.traces(), sql =~ ~r/\b#{table.name()}\b/i, do: table

    # A query on the schema lists every table (agents check what they can
    # query), but only the tables a query names are collected: the others
    # are created empty.
    listed = if sql =~ ~r/\bsqlite_(master|schema)\b/i, do: Table.all() -- tables, else: []

    # A window only adds _delta columns (and runs a trace): a query that
    # selects none of them, not even through *, runs on one snapshot instead
    # of waiting for nothing.
    {window, info} =
      if window && trace == nil && not (sql =~ ~r/_delta\b/i or sql =~ "*"),
        do:
          {nil,
           [
             "window_ms was not used: the query selects no _delta column, so it ran " <>
               "on one snapshot, without waiting"
           ]},
        else: {window, []}

    # Invalid SQL and writes fail before any node is touched.
    with :ok <- check_trace_tables(tables, trace),
         :ok <- validate(sql, tables ++ listed, window) do
      load_and_run(sql, tables, listed, nodes, window, policy, {all_supervisors, trace, info})
    end
  end

  defp check_trace(nil, _window, _policy), do: :ok

  defp check_trace(_trace, nil, _policy),
    do:
      {:error,
       Error.new(
         :window_required,
         "a trace runs during the window: pass window_ms too (e.g. 5000)"
       )}

  defp check_trace(_trace, window, policy) when window > policy.max_trace_window_ms,
    do:
      {:error,
       Error.new(
         :bad_request,
         "a trace's window_ms must be at most #{policy.max_trace_window_ms} (a trace costs " <>
           "for as long as it runs; a few seconds usually answers), got #{window}"
       )}

  defp check_trace(trace, _window, policy) do
    with :ok <- Policy.authorize(policy, :trace), do: check_shapes(trace, policy)
  end

  # Shapes show map keys as they are, and keys can be personal data: only
  # where an operator turned them on.
  defp check_shapes({:shapes, _}, %Policy{trace_shapes: false}),
    do:
      {:error,
       Error.new(
         :not_allowed,
         "shapes are off on this server: they show map keys as they are, and keys can be " <>
           "personal data, so an operator must enable them (trace_shapes: true). The other " <>
           "traces are available"
       )}

  defp check_shapes(_trace, _policy), do: :ok

  # A pid is <0.X.Y> on every node: it names a process on one node only.
  defp check_trace_nodes(trace, nodes) do
    if trace != nil and Trace.pid?(trace) and length(nodes) > 1,
      do:
        {:error,
         Error.new(
           :bad_request,
           "a pid names a process on one node: pass nodes with only that node " <>
             "(processes.node), or trace a registered name"
         )},
      else: :ok
  end

  # Trace tables are filled only by the trace that matches them, and a trace
  # is only worth running if its table is queried.
  defp check_trace_tables(tables, trace) do
    expected = if trace, do: Trace.table(trace)

    case Enum.find(tables, &(Table.traced?(&1) and &1 != expected)) do
      nil ->
        check_trace_queried(tables, expected)

      table ->
        {:error,
         Error.new(
           :bad_request,
           "#{table.name()} holds the results of a trace: pass #{Trace.usage(table)} and window_ms"
         )}
    end
  end

  defp check_trace_queried(_tables, nil), do: :ok

  defp check_trace_queried(tables, expected) when is_atom(expected) do
    if expected in tables,
      do: :ok,
      else:
        {:error,
         Error.new(
           :bad_request,
           "the trace's results are in #{expected.name()}: query that table " <>
             "(e.g. SELECT * FROM #{expected.name()})"
         )}
  end

  # Prepares the SQL against the tables' (empty) definitions, with the same
  # authorizer as the real query: agents retry after typos, and each attempt
  # would otherwise collect every table it names from the nodes first.
  defp validate(sql, tables, window) do
    {:ok, conn} = Sqlite3.open(":memory:")

    try do
      for table <- tables do
        {statement, _columns} = create_table(conn, table, window != nil)
        Sqlite3.release(conn, statement)
      end

      :ok = Sqlite3.set_authorizer(conn, @deny)

      case Sqlite3.prepare(conn, sql) do
        {:ok, statement} ->
          Sqlite3.release(conn, statement)
          :ok

        {:error, message} ->
          {:error, sql_error(message, window)}
      end
    after
      Sqlite3.close(conn)
    end
  end

  defp load_and_run(sql, tables, listed, nodes, window, policy, {all_supervisors, trace, info}) do
    {:ok, conn} = Sqlite3.open(":memory:")
    :ok = Sqlite3.execute(conn, "PRAGMA hard_heap_limit = #{sqlite_heap_limit()}")

    try do
      {cuts, errors} =
        load(conn, tables, listed, nodes, window, policy, {all_supervisors, trace})

      with {:ok, columns, rows, more?} <- execute(conn, sql, window, policy) do
        {rows, shortened} = shorten_cells(rows)
        {rows, over_bytes?} = within_bytes(rows, policy.max_result_bytes)

        notes =
          List.flatten([
            info,
            if(more?, do: "only the first #{policy.max_result_rows} rows are returned", else: []),
            if(over_bytes?,
              do:
                "only the first #{length(rows)} rows are returned: the result is limited to " <>
                  "#{policy.max_result_bytes} bytes (max_result_bytes); select fewer columns " <>
                  "or rows (WHERE, GROUP BY, LIMIT)",
              else: []
            ),
            if(listed != [],
              do:
                "the schema lists every table, but only the tables a query names are " <>
                  "collected: #{Enum.map_join(listed, ", ", & &1.name())} are empty here " <>
                  "(name a table in a query to collect it)",
              else: []
            ),
            if(shortened > 0,
              do: "#{shortened} cells were cut to #{@max_cell_bytes} bytes",
              else: []
            ),
            for({name, node, cut} <- Enum.reverse(cuts), do: cut_note(name, node, cut, policy))
          ])

        # Notes that only inform (a trace found nothing to trace on a node)
        # do not make the result truncated.
        informative =
          length(info) + Enum.count(cuts, &match?({_name, _node, {:note, :info, _}}, &1))

        {:ok,
         %Result{
           columns: columns,
           rows: rows,
           truncated: length(notes) > informative,
           notes: notes,
           errors: for({node, message} <- errors, do: %{node: to_string(node), message: message}),
           nodes: Enum.map(nodes, &to_string/1),
           window_ms: window
         }}
      end
    catch
      # SQLite reached its heap limit while loading the rows.
      {:sqlite, message} -> {:error, sql_error(message, window)}
    after
      Sqlite3.close(conn)
    end
  end

  # SQL functions (zeroblob, hex, printf, string concatenation in a recursive
  # CTE...) can build values of any size inside SQLite, outside every
  # Porthole limit: one query could take gigabytes and get the querying node
  # killed. SQLite's heap is capped instead (process-wide, set by Porthole;
  # agents cannot run PRAGMA), at what the environment policy lets queries
  # load at once, with room for SQLite's own overhead. Past it, the query
  # fails with "out of memory".
  @doc false
  @spec sqlite_heap_limit() :: pos_integer()
  def sqlite_heap_limit do
    policy = Policy.environment()
    policy.max_concurrent * 2 * policy.max_bytes + 64 * 1_048_576
  end

  defp cut_note(name, node, {:rows, loaded}, policy),
    do:
      "#{name} on #{node}: collection stopped at #{policy.max_rows} rows (max_rows), " <>
        "#{loaded} loaded; aggregates are incomplete"

  defp cut_note(name, node, {:note, _kind, note}, _policy), do: "#{name} on #{node}: #{note}"

  defp cut_note(name, node, {:bytes, loaded}, policy),
    do:
      "#{name} on #{node}: only #{loaded} rows were loaded, this node's share of the " <>
        "query's #{policy.max_bytes}-byte budget (max_bytes); aggregates are incomplete"

  # Collects the tables and loads them into SQLite node by node, as each node
  # answers, so the rows of only one node are held at a time. Every node and
  # table gets an equal share of the policy's max_bytes; rows beyond a share
  # are not loaded. Returns the cuts and the nodes that failed.
  defp load(conn, tables, listed, nodes, window, policy, {all_supervisors, trace}) do
    :ok = Sqlite3.execute(conn, "BEGIN")
    inserts = Map.new(tables, &{&1, create_table(conn, &1, window != nil)})

    for table <- listed do
      {statement, _columns} = create_table(conn, table, window != nil)
      Sqlite3.release(conn, statement)
    end

    share = div(policy.max_bytes, max(length(nodes) * length(tables), 1))

    limits = %{
      max_rows: policy.max_rows,
      all_supervisors: all_supervisors,
      trace: trace,
      max_events: policy.max_trace_events
    }

    {cuts, errors} =
      Collector.reduce(
        nodes,
        Enum.map(tables, & &1.name()),
        window,
        limits,
        policy.timeout_ms,
        [],
        fn
          node, table, rows, truncated, cuts ->
            {statement, columns} = inserts[table]

            notes =
              case truncated do
                {:trace, report} ->
                  for {kind, note} <- Trace.notes(report, trace, window, policy.max_rows),
                      do: {table.name(), node, {:note, kind, note}}

                _other ->
                  []
              end

            cuts = Enum.reverse(notes, cuts)

            case insert(conn, statement, columns, Atom.to_string(node), rows, share) do
              {:all, loaded} when truncated == :rows ->
                [{table.name(), node, {:rows, loaded}} | cuts]

              {:all, _loaded} ->
                cuts

              {:cut, loaded} ->
                [{table.name(), node, {:bytes, loaded}} | cuts]
            end
        end
      )

    Enum.each(inserts, fn {_table, {statement, _}} -> Sqlite3.release(conn, statement) end)
    :ok = Sqlite3.execute(conn, "COMMIT")
    :ok = Sqlite3.set_authorizer(conn, @deny)
    {cuts, errors}
  end

  defp create_table(conn, table, sampled?) do
    columns = [{:node, :text, ""} | Table.columns(table, sampled?)]

    definitions =
      Enum.map_join(columns, ", ", fn {name, type, _doc} -> ~s("#{name}" #{sql_type(type)}) end)

    placeholders = Enum.map_join(columns, ", ", fn _ -> "?" end)
    :ok = Sqlite3.execute(conn, ~s[CREATE TABLE "#{table.name()}" (#{definitions})])

    {:ok, statement} =
      Sqlite3.prepare(conn, ~s[INSERT INTO "#{table.name()}" VALUES (#{placeholders})])

    {statement, for({name, _, _} <- tl(columns), do: name)}
  end

  # Inserts rows until `budget` bytes are loaded.
  defp insert(conn, statement, columns, node, rows, budget) do
    Enum.reduce_while(rows, {:all, 0, 0}, fn row, {:all, loaded, bytes} ->
      values = [node | Enum.map(columns, &sql_value(row[&1]))]
      bytes = bytes + Enum.reduce(values, 0, &(value_bytes(&1) + &2))

      if bytes > budget do
        {:halt, {:cut, loaded, bytes}}
      else
        :ok = Sqlite3.bind(statement, values)

        case Sqlite3.step(conn, statement) do
          :done -> {:cont, {:all, loaded + 1, bytes}}
          {:error, message} -> throw({:sqlite, message})
        end
      end
    end)
    |> then(fn {status, loaded, _bytes} -> {status, loaded} end)
  end

  defp value_bytes(value) when is_binary(value), do: byte_size(value)
  defp value_bytes(_number_or_nil), do: 8

  defp check_window(nil, _policy), do: :ok

  defp check_window(window, policy)
       when is_integer(window) and window > 0 and window <= policy.max_window_ms,
       do: :ok

  defp check_window(window, policy),
    do:
      {:error,
       Error.new(
         :bad_request,
         "window_ms must be between 1 and #{policy.max_window_ms}, got #{inspect(window)}"
       )}

  defp nodes(nil), do: {:ok, [node()]}
  defp nodes(:all), do: {:ok, [node() | Node.list()]}
  defp nodes(fun) when is_function(fun, 0), do: nodes(fun.())

  defp nodes([]),
    do:
      {:error,
       Error.new(:bad_request, "there are no nodes to query (none connected or none requested)")}

  defp nodes(names) when is_list(names) do
    # Never create atoms from request input: unknown nodes have no atom yet.
    {:ok, Enum.map(names, &if(is_atom(&1), do: &1, else: String.to_existing_atom(&1)))}
  rescue
    ArgumentError -> {:error, Error.new(:bad_request, "unknown node in #{inspect(names)}")}
  end

  defp nodes(other),
    do:
      {:error,
       Error.new(:bad_request, "nodes must be a list of node names, got #{inspect(other)}")}

  # A request (e.g. the MCP tool's `nodes` argument) can only narrow the nodes
  # the server queries (its discovered cluster), never reach other ones. With
  # no server-side setting, those are this node and the connected ones.
  defp only(nodes, nil, _server), do: {:ok, nodes}

  defp only(nodes, requested, server) do
    allowed = if server == nil, do: [node() | Node.list()], else: nodes

    with {:ok, requested} <- nodes(requested) do
      case requested -- allowed do
        [] ->
          {:ok, requested}

        other ->
          {:error,
           Error.new(
             :not_allowed,
             "#{Enum.join(other, ", ")}: not among the nodes this server queries " <>
               "(#{Enum.join(allowed, ", ")})"
           )}
      end
    end
  end

  defp execute(conn, sql, window, policy) do
    case Sqlite3.prepare(conn, sql) do
      {:ok, statement} -> fetch(conn, statement, policy)
      {:error, message} -> {:error, sql_error(message, window)}
    end
  end

  defp fetch(conn, statement, policy) do
    # Cancel the query if it runs past its budget (e.g. an accidental
    # cartesian product or an unbounded recursive CTE).
    case Sqlite3.columns(conn, statement) do
      {:ok, columns} ->
        {:ok, timer} = :timer.apply_after(policy.timeout_ms, Sqlite3, :cancel, [conn])
        fetched = fetch_rows(conn, statement, policy.max_result_rows + 1, [])
        :timer.cancel(timer)
        fetched(fetched, columns, policy)

      # Empty SQL, or only a comment, prepares to no statement at all.
      {:error, _} ->
        {:error, Error.new(:bad_request, "the SQL holds no statement: send one SELECT")}
    end
  end

  defp fetched(fetched, columns, policy) do
    case fetched do
      {:ok, rows} ->
        {rows, rest} = Enum.split(rows, policy.max_result_rows)
        {:ok, columns, rows, rest != []}

      {:error, message} ->
        if message =~ "interrupt",
          do:
            {:error,
             Error.new(
               :timeout,
               "the query ran longer than #{policy.timeout_ms}ms and was cancelled"
             )},
          else: {:error, sql_error(message, nil)}
    end
  end

  # Stops stepping once `limit` rows are in.
  defp fetch_rows(conn, statement, limit, acc) do
    case Sqlite3.multi_step(conn, statement, 200) do
      {:rows, rows} when length(acc) + length(rows) < limit ->
        fetch_rows(conn, statement, limit, acc ++ rows)

      {_rows_or_done, rows} when is_list(rows) ->
        {:ok, acc ++ rows}

      {:error, message} ->
        {:error, message}

      :busy ->
        {:error, "database busy"}
    end
  end

  defp sql_error(message, window) do
    cond do
      message =~ "out of memory" ->
        Error.new(
          :sql_error,
          "the query needed more memory than Porthole lets SQLite use " <>
            "(#{div(sqlite_heap_limit(), 1_048_576)} MB): it builds very large values or " <>
            "intermediate results. Aggregate, or select fewer or shorter columns"
        )

      message =~ "not authorized" ->
        Error.new(:read_only, "Porthole is read-only: only SELECT queries are allowed")

      window == nil and message =~ ~r/no such column: \S*_delta/ ->
        Error.new(
          :window_required,
          "#{message}: _delta columns only exist when sampling, pass window_ms (e.g. 5000)"
        )

      message =~ "no such table" ->
        Error.new(
          :sql_error,
          "#{message}. Tables: #{Enum.map_join(Table.all(), ", ", & &1.name())}"
        )

      true ->
        Error.new(:sql_error, message)
    end
  end

  defp sql_type(:text), do: "TEXT"
  defp sql_type(_integer_or_boolean), do: "INTEGER"

  defp sql_value(true), do: 1
  defp sql_value(false), do: 0
  defp sql_value(value), do: value

  # The rows that fit in `max` bytes, as they are sent (JSON arrays), and
  # whether any was left out.
  defp within_bytes(rows, :infinity), do: {rows, false}

  defp within_bytes(rows, max) do
    {kept, _bytes} =
      Enum.reduce_while(rows, {[], 0}, fn row, {kept, bytes} ->
        bytes = bytes + byte_size(JSON.encode!(row)) + 1
        if bytes > max, do: {:halt, {kept, bytes}}, else: {:cont, {[row | kept], bytes}}
      end)

    {Enum.reverse(kept), length(kept) < length(rows)}
  end

  defp shorten_cells(rows) do
    Enum.map_reduce(rows, 0, fn row, count ->
      Enum.map_reduce(row, count, fn
        text, count when is_binary(text) and byte_size(text) > @max_cell_bytes ->
          {Term.truncate(text, @max_cell_bytes), count + 1}

        value, count ->
          {value, count}
      end)
    end)
  end
end
