defmodule Porthole.TrialTest do
  use ExUnit.Case, async: true

  alias Porthole.Trial

  @moduletag :tmp_dir

  # A tunnel that logs each start and runs for `seconds`.
  defp tunnel(dir, seconds) do
    path = Path.join(dir, "tunnel")

    File.write!(path, """
    #!/bin/sh
    echo "$$" >> "#{dir}/starts"
    exec sleep #{seconds}
    """)

    File.chmod!(path, 0o755)
    path
  end

  defp starts(dir) do
    case File.read(Path.join(dir, "starts")) do
      {:ok, text} -> String.split(text, "\n", trim: true)
      {:error, :enoent} -> []
    end
  end

  defp alive?(os_pid),
    do: match?({_, 0}, System.cmd("kill", ["-0", os_pid], stderr_to_stdout: true))

  defp eventually(fun, attempts \\ 50) do
    cond do
      fun.() ->
        :ok

      attempts > 0 ->
        Process.sleep(100)
        eventually(fun, attempts - 1)

      true ->
        flunk("condition never held")
    end
  end

  describe "parse_release/1 tells IPv6 distribution" do
    defp inet6?(lines), do: Porthole.Trial.parse_release(Enum.join(lines, "\n")).inet6

    test "from the flags in any variable the VM reads" do
      assert inet6?(["ERL_AFLAGS=-proto_dist inet6_tcp"])
      assert inet6?(["ELIXIR_ERL_OPTIONS=-proto_dist inet6_tcp"])
      assert inet6?(["ERL_FLAGS=+S 2 -proto_dist inet6_tcp"])
    end

    test "from a node name with an IPv6 address, which also covers vm.args" do
      assert inet6?(["RELEASE_NODE=shop@fd12:96d7:564:1:3000:1b4:9b91:5366"])
      refute inet6?(["RELEASE_NODE=shop@10.0.0.1"])
      refute inet6?(["RELEASE_NODE=shop"])
      refute inet6?([])
    end
  end

  test "runs the function with the local port and closes the tunnel", %{tmp_dir: dir} do
    result =
      Trial.with_tunnel(tunnel(dir, 60), &["#{&1}"], fn port ->
        eventually(fn -> starts(dir) != [] end)
        port
      end)

    assert is_integer(result)
    [os_pid] = starts(dir)
    eventually(fn -> not alive?(os_pid) end)
  end

  test "reopens a tunnel that exits, up to the limit", %{tmp_dir: dir} do
    Trial.with_tunnel(
      tunnel(dir, 0),
      fn _ -> [] end,
      fn _ ->
        eventually(fn -> length(starts(dir)) == 3 end)
        # No fourth start: reopening waits 1s, so one would show by now.
        Process.sleep(1_500)
        assert length(starts(dir)) == 3
      end,
      2
    )
  end

  test "closes the tunnel when the function raises", %{tmp_dir: dir} do
    assert_raise RuntimeError, fn ->
      Trial.with_tunnel(tunnel(dir, 60), fn _ -> [] end, fn _ ->
        eventually(fn -> starts(dir) != [] end)
        raise "boom"
      end)
    end

    [os_pid] = starts(dir)
    eventually(fn -> not alive?(os_pid) end)
  end
end
