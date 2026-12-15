defmodule Porthole.Tables.System do
  @moduledoc """
  One row per node: VM memory by category, counts against their limits, and
  scheduler load. Usually the first query in an investigation.
  """

  @behaviour Porthole.Table

  @impl true
  def name, do: "system"

  @impl true
  def description,
    do:
      "One row per node: memory by category, process/atom/port/ETS counts vs limits, run queue, " <>
        "GC and port I/O counters. Start here."

  # There is a single row per node; the release never changes during a window.
  @impl true
  def key, do: :otp_release

  @impl true
  def deltas,
    do: [
      :memory_total,
      :memory_processes,
      :memory_binary,
      :memory_ets,
      :process_count,
      :port_count,
      :atom_count,
      :ets_count,
      :persistent_term_count,
      :persistent_term_memory,
      :reductions,
      :gc_count,
      :gc_bytes_reclaimed,
      :io_input_bytes,
      :io_output_bytes
    ]

  @impl true
  def columns do
    [
      {:otp_release, :text, "OTP release, e.g. 27."},
      {:elixir_version, :text, "Elixir version."},
      {:uptime_ms, :integer, "Milliseconds since the VM started."},
      {:schedulers_online, :integer, "Schedulers running Erlang code."},
      {:run_queue, :integer,
       "Processes ready to run but waiting for a scheduler. Persistently > schedulers means CPU saturation."},
      {:process_count, :integer, "Processes alive."},
      {:process_limit, :integer, "Maximum processes (+P)."},
      {:atom_count, :integer, "Atoms in the atom table (never garbage collected)."},
      {:atom_limit, :integer, "Maximum atoms (+t). Reaching it crashes the VM."},
      {:port_count, :integer, "Ports open."},
      {:port_limit, :integer, "Maximum ports (+Q)."},
      {:ets_count, :integer, "ETS tables."},
      {:ets_limit, :integer, "ETS table limit (+e)."},
      {:reductions, :integer, "Reductions executed by the whole VM since start."},
      {:memory_total, :integer, "Bytes allocated by the VM."},
      {:memory_processes, :integer, "Bytes used by processes."},
      {:memory_binary, :integer, "Bytes used by refc binaries."},
      {:memory_ets, :integer,
       "Bytes used by ETS tables (less than the sum of ets_tables.memory: see that column)."},
      {:memory_atom, :integer, "Bytes used by atoms."},
      {:memory_code, :integer, "Bytes used by loaded code."},
      {:memory_system, :integer, "Bytes not attributed to processes."},
      {:persistent_term_count, :integer,
       "Terms in persistent_term (never garbage collected; updating one is expensive)."},
      {:persistent_term_memory, :integer,
       "Bytes held by persistent_term (large binaries in terms are counted in memory_binary)."},
      {:gc_count, :integer,
       "Garbage collections since start. With a window, gc_count_delta shows GC churn."},
      {:gc_bytes_reclaimed, :integer, "Bytes reclaimed by garbage collection since start."},
      {:io_input_bytes, :integer, "Bytes received through ports (sockets, files) since start."},
      {:io_output_bytes, :integer, "Bytes sent through ports since start."}
    ]
  end

  @impl true
  def gather(_limits), do: {:system, []}

  @impl true
  def shape(raw) do
    memory = raw.memory

    elixir_version =
      case raw.elixir_vsn do
        {:ok, vsn} -> to_string(vsn)
        :undefined -> nil
      end

    row = %{
      otp_release: to_string(raw.otp_release),
      elixir_version: elixir_version,
      uptime_ms: raw.uptime_ms,
      schedulers_online: raw.schedulers_online,
      run_queue: raw.run_queue,
      process_count: raw.process_count,
      process_limit: raw.process_limit,
      atom_count: raw.atom_count,
      atom_limit: raw.atom_limit,
      port_count: raw.port_count,
      port_limit: raw.port_limit,
      ets_count: raw.ets_count,
      ets_limit: raw.ets_limit,
      reductions: raw.reductions,
      memory_total: memory[:total],
      memory_processes: memory[:processes],
      memory_binary: memory[:binary],
      memory_ets: memory[:ets],
      memory_atom: memory[:atom],
      memory_code: memory[:code],
      memory_system: memory[:system],
      persistent_term_count: raw[:persistent_term][:count],
      persistent_term_memory: raw[:persistent_term][:memory],
      gc_count: raw[:gc_count],
      gc_bytes_reclaimed: raw[:gc_bytes_reclaimed],
      io_input_bytes: raw[:io_input],
      io_output_bytes: raw[:io_output]
    }

    {[row], false}
  end
end
