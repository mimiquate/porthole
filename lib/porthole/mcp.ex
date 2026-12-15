defmodule Porthole.MCP do
  @moduledoc """
  The MCP protocol, exposing one tool, `query`, whose description embeds the
  schema.

  `handle/2` is the transport-independent protocol. Two transports use it:
  `serve/1` (stdio, newline-delimited JSON-RPC, for local use) and
  `Porthole.MCP.Plug` (Streamable HTTP, for a sidecar in production).

  Every query is recorded with `Porthole.Audit`.
  """

  alias Porthole.Audit

  @typedoc """
  Who is asking and with which defaults:

    * `:client` - the client id recorded in the audit log.
    * `:remote_ip` - the client address, when known.
    * `:opts` - query options applied to every query (nodes, window,
      policy); request arguments are merged on top and can only narrow the
      policy.
  """
  @type context :: %{
          required(:client) => String.t(),
          required(:opts) => keyword(),
          optional(:remote_ip) => String.t()
        }

  @doc "Serves MCP on stdio until stdin closes. `query_opts` apply to every query."
  @spec serve(keyword()) :: :ok
  def serve(query_opts \\ []) do
    {:ok, config} = :logger.get_handler_config(:default)
    :ok = :logger.remove_handler(:default)

    :ok =
      :logger.add_handler(
        :default,
        :logger_std_h,
        put_in(config, [:config, :type], :standard_error)
      )

    loop(%{client: "stdio", opts: query_opts})
  end

  defp loop(context) do
    case IO.read(:stdio, :line) do
      line when is_binary(line) ->
        reply =
          case JSON.decode(line) do
            {:ok, message} -> handle(message, context)
            {:error, _} -> error(nil, -32700, "parse error")
          end

        if reply, do: IO.write([JSON.encode!(reply), ?\n])
        loop(context)

      _eof_or_error ->
        :ok
    end
  end

  @doc "Handles one JSON-RPC message. Returns the reply, or `nil` for notifications."
  @spec handle(term(), context()) :: map() | nil
  def handle(%{"id" => id, "method" => method} = message, context) do
    case request(method, message["params"] || %{}, context) do
      {:ok, result} -> %{jsonrpc: "2.0", id: id, result: result}
      {:error, code, text} -> error(id, code, text)
    end
  end

  def handle(%{"method" => _notification}, _context), do: nil
  def handle(_other, _context), do: error(nil, -32600, "invalid request")

  @doc false
  @spec error(term(), integer(), String.t()) :: map()
  def error(id, code, message),
    do: %{jsonrpc: "2.0", id: id, error: %{code: code, message: message}}

  # Protocol versions this server implements: it uses only tools, ping and
  # notifications, which are the same in all of them. A client asking for
  # another version gets the latest; per the spec, it may then disconnect.
  @protocol_versions ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

  defp request("initialize", params, _context) do
    requested = is_map(params) && params["protocolVersion"]
    version = if requested in @protocol_versions, do: requested, else: hd(@protocol_versions)

    {:ok,
     %{
       protocolVersion: version,
       capabilities: %{tools: %{}},
       serverInfo: %{name: "porthole", version: to_string(Application.spec(:porthole, :vsn))}
     }}
  end

  defp request("ping", _params, _context), do: {:ok, %{}}
  # Described as this client may use it: the environment policy narrowed by
  # the client's own (a token's), so an agent is not told about traces or
  # shapes it would be refused.
  defp request("tools/list", _params, context) do
    policy =
      Porthole.Policy.intersect(
        Porthole.Policy.environment(),
        context.opts[:policy] || Porthole.Policy.new()
      )

    tool =
      if :trace in policy.tiers,
        do: tool(policy),
        else: update_in(tool(policy), [:inputSchema, :properties], &Map.delete(&1, :trace))

    {:ok, %{tools: [tool]}}
  end

  defp request("tools/call", %{"name" => "query", "arguments" => %{"sql" => sql} = args}, context)
       when is_binary(sql) do
    request_opts =
      for {key, value} <- [
            window_ms: args["window_ms"],
            only_nodes: args["nodes"],
            all_supervisors: args["all_supervisors"],
            trace: args["trace"]
          ],
          value != nil,
          do: {key, value}

    opts = context.opts |> Keyword.merge(request_opts) |> Keyword.put(:client, context.client)
    started = System.monotonic_time(:millisecond)
    outcome = Porthole.query(sql, opts)
    Audit.record(context, sql, opts, outcome, System.monotonic_time(:millisecond) - started)

    {:ok,
     case outcome do
       {:ok, result} ->
         %{content: [%{type: "text", text: JSON.encode!(result)}], isError: false}

       # Query errors are tool results, so the agent reads them and retries.
       {:error, error} ->
         %{content: [%{type: "text", text: Porthole.format({:error, error})}], isError: true}
     end}
  end

  defp request("tools/call", _params, _context),
    do: {:error, -32602, "unknown tool or missing sql"}

  defp request(method, _params, _context), do: {:error, -32601, "method not found: #{method}"}

  defp tool(policy) do
    %{
      name: "query",
      description: description(policy),
      inputSchema: %{
        type: "object",
        properties: %{
          sql: %{type: "string", description: "One read-only SQLite SELECT."},
          window_ms: %{
            type: "integer",
            description: "Sample over this window to get _delta columns, e.g. 5000."
          },
          nodes: %{
            type: "array",
            items: %{type: "string"},
            description:
              "Nodes to query, among those this server queries by default. Default: all of them."
          },
          all_supervisors: %{
            type: "boolean",
            description:
              "supervisors table: scan every process instead of the applications' " <>
                "supervision trees, to also find supervisors outside them. Slow on large " <>
                "or overloaded nodes. Default false."
          },
          trace: %{
            type: "object",
            description:
              "Trace during window_ms (required) and query the results in a trace_* table. " <>
                "One key, among those below. Only if the server enables tracing.",
            properties:
              %{
                messages_to: %{
                  type: "string",
                  description: "Registered name or pid: who sends to it (trace_messages)."
                },
                calls: %{
                  type: "string",
                  description:
                    "Module or Module.function/arity of the application: calls and time " <>
                      "per process (trace_calls)."
                },
                exits: %{
                  type: "string",
                  description:
                    "Registered name or pid, e.g. a supervisor: exits of it and of the " <>
                      "processes it starts, with reasons (trace_exits)."
                }
              }
              |> Map.merge(
                if shapes?(policy),
                  do: %{
                    shapes: %{
                      type: "string",
                      description:
                        "Module.function/arity of the application: each call's argument and " <>
                          "result shapes, outcome and duration (trace_shapes)."
                    }
                  },
                  else: %{}
              ),
            minProperties: 1,
            maxProperties: 1
          }
        },
        required: ["sql"]
      },
      annotations: %{readOnlyHint: true}
    }
  end

  defp description(policy) do
    """
    Read-only SQL (SQLite) over the live Erlang/Elixir system. Tables are collected fresh for every \
    query; this is not an atomic snapshot. Every table has a `node` column: join on it as well as on pids. \
    Pids are reused after a node restarts: before relying on pids or counts from an earlier query, \
    check that `system.uptime_ms` has kept growing. \
    Booleans are 0/1, memory is in bytes. Results are capped: if `truncated` is true, read `notes`. \
    If `errors` is not empty, rows from those nodes are missing from the result.

    #{Enum.map_join(Porthole.schema(), "\n", &table_description/1)}
    #{tracing(policy)}\
    """
  end

  # Described only where this client may trace.
  defp tracing(policy) do
    if :trace in policy.tiers do
      """

      Tracing: pass `trace` (one key) with window_ms to record what happens during the window, \
      and query the matching table. Join pids with processes (collected at the end of the window) \
      for processes still alive; for those that exited, use the rows' name, initial_call and \
      started_by columns. Use it after a snapshot points at a process or module: who floods a \
      mailbox (messages_to), where a process spends its time (calls), why processes crash \
      (exits)#{shapes_use(policy)}. A trace lasts at most 10 s and stops early at its event or \
      memory limit (see notes); one trace runs at a time, so wait for one to end before the next. \
      messages_to makes every message sent on the node slightly slower while it runs: keep \
      windows short (a few seconds). Read each table's limits below: \
      messages_to does not see timer messages or call replies, and trace_calls.time_us is CPU \
      time, not latency.

      #{Porthole.schema(:traces) |> Enum.reject(&(&1.name == "trace_shapes" and not shapes?(policy))) |> Enum.map_join("\n", &table_description/1)}
      """
    else
      ""
    end
  end

  # Shapes are described only where an operator turned them on, and the
  # client's policy keeps them.
  defp shapes?(policy), do: :trace in policy.tiers and policy.trace_shapes

  defp shapes_use(policy) do
    if shapes?(policy),
      do:
        ", what a function receives and returns and how long it takes (shapes: silent " <>
          "{:error, ...} returns, a changed payload format, latency)",
      else: ""
  end

  defp table_description(table) do
    columns = Enum.map_join(table.columns, "\n", &"    #{&1.name} (#{&1.type}): #{&1.doc}")

    sampled =
      if table.sampled == [],
        do: "",
        else: "\n  with window_ms: #{Enum.join(table.sampled, ", ")}"

    "- #{table.name}: #{table.description}\n    node (text)\n#{columns}#{sampled}"
  end
end
