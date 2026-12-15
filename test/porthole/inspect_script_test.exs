defmodule Porthole.InspectScriptTest do
  @moduledoc """
  The inspection script that `fly.up`, `k8s.up` and `railway.up` run on an
  app's machine, in a Linux container: a stand-in release (a process named
  `beam.smp` with a release's environment) runs as `nobody`, as with what
  `mix phx.gen.release --docker` generates, and the script runs as root,
  with or without `CAP_SYS_PTRACE`. Needs Docker (see test_helper.exs).
  """
  use ExUnit.Case, async: true

  @moduletag :docker
  @moduletag :tmp_dir

  # The sidecar image's base: its setpriv, su and stat are the usual ones.
  @image "debian:bookworm-20260610-slim"
  @cookie "test-cookie-value"

  # Starts the stand-in release as nobody, then runs `before` and the script
  # (prefixed by `prefix`) as root.
  defp run_script(tmp_dir, opts \\ []) do
    script = """
    cp /bin/sleep /tmp/beam.smp
    env -i RELEASE_COMMAND=start RELEASE_COOKIE=#{@cookie} RELEASE_DISTRIBUTION=name \\
      RELEASE_NODE=shop@10.0.0.1 ERL_AFLAGS="-proto_dist inet6_tcp" \\
      setpriv --reuid=nobody --regid=nogroup --clear-groups /tmp/beam.smp 300 &
    sleep 0.5
    #{opts[:before]}
    #{opts[:prefix]} #{Porthole.Trial.inspect_command(Keyword.get(opts, :cookie, true))}
    """

    File.write!(Path.join(tmp_dir, "run.sh"), script)

    System.cmd(
      "docker",
      ["run", "--rm"] ++
        Keyword.get(opts, :docker, []) ++
        ["-v", "#{tmp_dir}/run.sh:/run.sh:ro", @image, "sh", "/run.sh"],
      stderr_to_stdout: true
    )
  end

  test "as root with CAP_SYS_PTRACE (fly ssh console), reads the environment directly",
       %{tmp_dir: tmp_dir} do
    {output, 0} = run_script(tmp_dir, docker: ["--cap-add", "SYS_PTRACE"])
    release = Porthole.Trial.parse_release(output)

    assert release.cookie == @cookie
    assert release.node == "shop@10.0.0.1"
    assert release.distribution == "name"
    assert release.inet6
  end

  test "as root without CAP_SYS_PTRACE (Docker's default), reads it as the release's user",
       %{tmp_dir: tmp_dir} do
    {output, 0} = run_script(tmp_dir)
    release = Porthole.Trial.parse_release(output)

    assert release.cookie == @cookie
    assert release.node == "shop@10.0.0.1"
    refute output =~ "Permission denied"
  end

  test "falls back to su where setpriv is missing", %{tmp_dir: tmp_dir} do
    {output, 0} = run_script(tmp_dir, before: "rm /usr/bin/setpriv")
    assert Porthole.Trial.parse_release(output).cookie == @cookie
  end

  test "leaves the cookie out when asked", %{tmp_dir: tmp_dir} do
    {output, 0} = run_script(tmp_dir, cookie: false)

    refute output =~ @cookie
    assert Porthole.Trial.parse_release(output).node == "shop@10.0.0.1"
  end

  test "says why when the environment cannot be read at all, without the cookie",
       %{tmp_dir: tmp_dir} do
    # Without CAP_SETUID and CAP_SETGID, root cannot become the release's user.
    no_setuid = "setpriv --inh-caps=-setuid,-setgid --bounding-set=-setuid,-setgid"
    {output, 4} = run_script(tmp_dir, prefix: no_setuid)

    assert output =~ "found an Elixir release"
    assert output =~ "user nobody"
    refute output =~ @cookie
  end

  test "says when there is no release at all", %{tmp_dir: tmp_dir} do
    {output, 3} = run_script(tmp_dir, before: "kill $!; sleep 0.2")
    assert output =~ "no running Elixir release found here"
  end
end
