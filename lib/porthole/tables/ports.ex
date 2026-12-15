defmodule Porthole.Tables.Ports do
  @moduledoc """
  One row per port: sockets, files, spawned OS processes and drivers.

  Sockets opened with `:gen_tcp`/`:gen_udp` (the default `inet` backend) are
  ports and show their addresses. Sockets from the NIF-based `:socket` module
  are not ports and do not appear here.
  """

  @behaviour Porthole.Table

  alias Porthole.{Remote, Term}

  @impl true
  def name, do: "ports"

  @impl true
  def description,
    do:
      "One row per port (TCP/UDP sockets, files, OS processes): owner, driver, addresses, bytes, queue."

  @impl true
  def key, do: :port

  @impl true
  def deltas, do: [:input, :output, :queue_size]

  @impl true
  def columns do
    [
      {:port, :text, "e.g. #Port<0.16>"},
      {:name, :text,
       "Driver or command: tcp_inet, udp_inet, efile, forker, or the spawned command."},
      {:owner, :text, "Connected process (join with processes.pid)."},
      {:local_address, :text, "ip:port for sockets."},
      {:remote_address, :text, "ip:port of the peer for connected sockets."},
      {:os_pid, :integer, "OS pid for spawned executables."},
      {:input, :integer, "Bytes read (received, for sockets)."},
      {:output, :integer, "Bytes written (sent, for sockets)."},
      {:queue_size, :integer, "Bytes queued in the driver, waiting to be written."},
      {:memory, :integer, "Bytes."}
    ]
  end

  @impl true
  def gather(limits), do: {:ports, [limits.max_rows]}

  @impl true
  def shape(%{rows: rows, truncated: truncated}) do
    rows =
      for {port, info, memory, queue_size, socket} <- rows do
        {local_address, remote_address, stats} =
          case socket do
            {sockname, peername, {:ok, stats}} -> {address(sockname), address(peername), stats}
            {sockname, peername, _error} -> {address(sockname), address(peername), []}
            :none -> {nil, nil, []}
          end

        %{
          port: Remote.pid(port),
          name: info[:name] |> List.to_string() |> Term.truncate(200),
          owner: Remote.pid(info[:connected]),
          local_address: local_address,
          remote_address: remote_address,
          os_pid: if(is_integer(info[:os_pid]), do: info[:os_pid]),
          input: Keyword.get(stats, :recv_oct, info[:input]),
          output: Keyword.get(stats, :send_oct, info[:output]),
          queue_size: queue_size,
          memory: memory
        }
      end

    {rows, truncated}
  end

  defp address({:ok, {ip, port}}), do: "#{:inet.ntoa(ip)}:#{port}"
  defp address(_error), do: nil
end
