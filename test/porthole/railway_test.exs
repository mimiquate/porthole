defmodule Porthole.RailwayTest do
  @moduledoc """
  `mix porthole.railway.up` / `railway.down` against a fake `railway` that
  answers from canned responses and records its calls. These cover the
  checks that must stop before anything is created or deleted, and what the
  sidecar is given. The full flow needs a real project; it was verified by
  hand on Railway.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Mix.Tasks.Porthole.Railway.Up

  @cookie "secret-cookie-value"

  setup do
    dir = Path.join(System.tmp_dir!(), "porthole-railway-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    railway = Path.join(dir, "railway")

    # $FAKE_DIR/<a>-<b>-<c> holds the answer to `railway <a> <b> <c> ...`,
    # falling back to <a>-<b> (e.g. variable-list-shop, then service-list).
    File.write!(railway, ~S"""
    #!/bin/sh
    echo "$*" >> "$FAKE_DIR/calls"
    for answer in "$FAKE_DIR/$1-$2-$3" "$FAKE_DIR/$1-$2-$4" "$FAKE_DIR/$1-$2"; do
      [ -f "$answer" ] && { cat "$answer"; [ -f "$answer.status" ] && exit "$(cat "$answer.status")"; exit 0; }
    done
    echo "unexpected: railway $*" >&2
    exit 2
    """)

    File.chmod!(railway, 0o755)
    System.put_env(%{"PORTHOLE_RAILWAY" => railway, "FAKE_DIR" => dir})
    Mix.shell(Mix.Shell.Process)

    on_exit(fn ->
      System.delete_env("PORTHOLE_RAILWAY")
      System.delete_env("FAKE_DIR")
      Mix.shell(Mix.Shell.IO)
      File.rm_rf!(dir)
    end)

    answer = fn command, output -> File.write!(Path.join(dir, command), output) end

    answer.(
      "service-list",
      ~s([{"name":"shop","replicas":{"running":2},"latestDeployment":{"status":"SUCCESS"}}])
    )

    answer.("variable-list-shop", ~s({"RAILWAY_PRIVATE_DOMAIN":"shop.railway.internal"}))

    %{answer: answer, dir: dir, calls: fn -> File.read!(Path.join(dir, "calls")) end}
  end

  defp release(answer, vars) do
    answer.("ssh---service-shop", Enum.map_join(vars, "\n", fn {k, v} -> "#{k}=#{v}" end))
  end

  defp with_sidecar(answer, variables) do
    answer.(
      "service-list",
      ~s([{"name":"shop","replicas":{"running":2}},{"name":"shop-porthole","replicas":{"running":1}}])
    )

    answer.("variable-list-shop-porthole", JSON.encode!(variables))
  end

  test "refuses an app that does not run with long names, before creating anything",
       %{answer: answer, calls: calls} do
    release(answer, RELEASE_COOKIE: @cookie, RELEASE_DISTRIBUTION: "sname")

    error = assert_raise Mix.Error, fn -> Up.run(["shop"]) end
    assert error.message =~ "does not run with long names"
    assert error.message =~ "RELEASE_NODE"
    refute error.message =~ @cookie
    refute calls.() =~ "add"
    refute calls.() =~ "variable set"
  end

  test "never reads a cookie the sidecar can reference", %{answer: answer, calls: calls} do
    answer.("variable-list-shop", ~s({"RELEASE_COOKIE":"#{@cookie}"}))
    release(answer, RELEASE_DISTRIBUTION: "sname")

    assert_raise Mix.Error, ~r/long names/, fn -> Up.run(["shop"]) end
    # The inspection script runs without the cookie.
    assert calls.() =~ "nocookie"
  end

  test "explains a missing SSH key", %{answer: answer} do
    answer.("ssh---service-shop", ~s({"status":"no_ssh_key"}))
    File.write!(Path.join(System.get_env("FAKE_DIR"), "ssh---service-shop.status"), "10")

    assert_raise Mix.Error, ~r/railway ssh keys add/, fn -> Up.run(["shop"]) end
  end

  test "never deploys over a service that is not a sidecar", %{answer: answer, calls: calls} do
    release(answer, RELEASE_COOKIE: @cookie, RELEASE_DISTRIBUTION: "name")
    with_sidecar(answer, %{"PORT" => "8080"})

    error = assert_raise Mix.Error, fn -> Up.run(["shop"]) end
    assert error.message =~ "not a Porthole sidecar"
    refute calls.() =~ "variable set"
    refute calls.() =~ "add"
  end

  test "neither up nor down touch a sidecar they did not start (a permanent one)",
       %{answer: answer, calls: calls} do
    release(answer, RELEASE_COOKIE: @cookie, RELEASE_DISTRIBUTION: "name")
    with_sidecar(answer, %{"PORTHOLE_TOKENS" => "team:abc"})

    assert_raise Mix.Error, ~r/not started by mix porthole.railway.up/, fn ->
      Mix.Tasks.Porthole.Railway.Down.run(["shop", "--yes"])
    end

    assert_raise Mix.Error, ~r/not started by this command/, fn -> Up.run(["shop"]) end

    refute calls.() =~ "delete"
    refute calls.() =~ "variable set"
    refute calls.() =~ "add"
  end

  test "down never deletes a service that is not a sidecar", %{answer: answer, calls: calls} do
    with_sidecar(answer, %{"PORT" => "8080"})

    assert_raise Mix.Error, ~r/refusing/, fn ->
      Mix.Tasks.Porthole.Railway.Down.run(["shop", "--yes"])
    end

    refute calls.() =~ "delete"
  end

  test "down deletes a sidecar started by up, once its name is typed",
       %{answer: answer, calls: calls} do
    with_sidecar(answer, %{"PORTHOLE_TRIAL" => "true", "PORTHOLE_TOKENS" => "me:abc"})
    answer.("service-delete", "Deleted")

    # Pressing Enter, or any other answer, cancels.
    send(self(), {:mix_shell_input, :prompt, "\n"})
    capture_io(fn -> Mix.Tasks.Porthole.Railway.Down.run(["shop"]) end)
    refute calls.() =~ "service delete"

    send(self(), {:mix_shell_input, :prompt, "shop-porthole\n"})
    capture_io(fn -> Mix.Tasks.Porthole.Railway.Down.run(["shop"]) end)
    assert calls.() =~ "service delete --service shop-porthole --yes"
  end

  test "an unknown service, or one with nothing running, is a clear error", %{answer: answer} do
    assert_raise Mix.Error, ~r/could not find the service nope.*railway link/s, fn ->
      Up.run(["nope"])
    end

    answer.("service-list", ~s([{"name":"shop","replicas":{"running":0}}]))
    assert_raise Mix.Error, ~r/no running replica/, fn -> Up.run(["shop"]) end
  end

  describe "the sidecar's variables" do
    @release %{cookie: nil, distribution: "name", node: "shop@fd12::1", inet6: true, dns: nil}
    @settings %{
      app: "shop",
      release: @release,
      dns: "shop.railway.internal",
      fixed_cookie?: true,
      client: "me",
      token: "tok",
      build?: false
    }

    defp vars(changes \\ %{}, opts \\ []),
      do: Up.sidecar_variables(Map.merge(@settings, changes), opts)

    test "reference the app's cookie when it is a variable, and hold no secret" do
      vars = vars()

      assert vars["RELEASE_COOKIE"] == "${{shop.RELEASE_COOKIE}}"
      assert vars["PORTHOLE_TOKENS"] == "me:" <> Porthole.Auth.hash("tok")
      refute Enum.any?(Map.values(vars), &(&1 =~ "tok" and not (&1 =~ "me:")))
      assert vars["DNS_CLUSTER_QUERY"] == "shop.railway.internal"
      assert vars["PORTHOLE_TRIAL"] == "true"
    end

    test "leave a cookie read from the release out (it is set from stdin)" do
      vars = vars(%{fixed_cookie?: false, release: %{@release | cookie: @cookie}})

      refute Map.has_key?(vars, "RELEASE_COOKIE")
      refute Enum.any?(Map.values(vars), &(&1 =~ @cookie))
    end

    test "use the app's address family" do
      assert vars()["ERL_AFLAGS"] =~ "inet6_tcp"
      assert vars(%{release: %{@release | inet6: false}})["ERL_AFLAGS"] == ""
    end

    test "listen on the container's loopback only, where the tunnel arrives" do
      assert vars()["PORTHOLE_BIND"] == "127.0.0.1"
    end

    test "name the sidecar's Dockerfile only with --build" do
      refute Map.has_key?(vars(), "RAILWAY_DOCKERFILE_PATH")
      assert vars(%{build?: true})["RAILWAY_DOCKERFILE_PATH"] == "sidecar/Dockerfile"
    end

    test "turn tracing on only with --trace, and shapes only with --trace-shapes" do
      assert vars()["PORTHOLE_TRACE"] == "false"
      assert vars(%{}, trace: true)["PORTHOLE_TRACE"] == "true"
      assert vars(%{}, trace: true)["PORTHOLE_TRACE_SHAPES"] == "false"
      assert vars(%{}, trace_shapes: true)["PORTHOLE_TRACE"] == "true"
      assert vars(%{}, trace_shapes: true)["PORTHOLE_TRACE_SHAPES"] == "true"
    end
  end

  test "waits for the deployment after the change, not an earlier one", %{answer: answer} do
    answer.(
      "service-list",
      ~s([{"name":"shop-porthole","latestDeployment":{"id":"old","status":"SUCCESS"}}])
    )

    # The earlier deployment's SUCCESS is not taken for the new one's.
    assert Porthole.Railway.await_deployment("shop-porthole", "old", 1) == "TIMEOUT"
    assert Porthole.Railway.await_deployment("shop-porthole", nil, 1) == "SUCCESS"

    answer.(
      "service-list",
      ~s([{"name":"shop-porthole","latestDeployment":{"id":"new","status":"FAILED"}}])
    )

    assert Porthole.Railway.await_deployment("shop-porthole", "old", 1) == "FAILED"
  end

  test "--build uploads only the files git tracks, as they are in the working tree" do
    root = Path.join(System.tmp_dir!(), "porthole-checkout-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(root, "sidecar"))
    on_exit(fn -> File.rm_rf!(root) end)

    git = &System.cmd("git", ["-C", root | &1], stderr_to_stdout: true)
    git.(["init", "-q"])
    File.write!(Path.join(root, "sidecar/Dockerfile"), "FROM scratch\n")
    File.write!(Path.join(root, "mix.exs"), "committed")
    git.(["add", "."])
    git.(["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "init"])

    # A change not yet committed travels; an untracked file never does.
    File.write!(Path.join(root, "mix.exs"), "changed")
    File.mkdir_p!(Path.join(root, "config"))
    File.write!(Path.join(root, "config/config.exs"), "local tokens")

    copied =
      Porthole.Railway.with_tracked_files(root, fn dir ->
        {Path.wildcard(Path.join(dir, "**"), match_dot: true)
         |> Enum.map(&Path.relative_to(&1, dir)), File.read!(Path.join(dir, "mix.exs"))}
      end)

    assert {files, "changed"} = copied
    assert "sidecar/Dockerfile" in files
    refute Enum.any?(files, &String.starts_with?(&1, "config"))
  end

  test "--build and --image exclude each other, and --build needs a checkout" do
    assert_raise Mix.Error, ~r/either --image or --build/, fn ->
      Up.build_root(build: true, image: "mine:1")
    end

    assert Up.build_root([]) == nil
    assert File.exists?(Path.join(Up.build_root(build: true), "sidecar/Dockerfile"))
  end

  describe "deploy steps" do
    # The deployment to wait for is the one after every change: either the
    # first one, when nothing comes after it, or a later one, compared with
    # the deployment remembered (or awaited) before the change.
    test "for a new sidecar" do
      assert Up.deploy_steps(:missing, true, false) == [:create]

      assert Up.deploy_steps(:missing, false, false) ==
               [:create, :await_first, :set_cookie, :redeploy]

      # Created empty: the upload is its first deployment.
      assert Up.deploy_steps(:missing, true, true) == [:create, :upload]
      assert Up.deploy_steps(:missing, false, true) == [:create, :set_cookie, :upload]
    end

    test "for an existing sidecar" do
      assert Up.deploy_steps(:trial, true, false) ==
               [:remember_latest, :set_variables, :redeploy]

      assert Up.deploy_steps(:trial, false, false) ==
               [:remember_latest, :set_variables, :set_cookie, :redeploy]

      assert Up.deploy_steps(:trial, true, true) == [:remember_latest, :set_variables, :upload]

      assert Up.deploy_steps(:trial, false, true) ==
               [:remember_latest, :set_variables, :set_cookie, :upload]
    end

    test "never set the cookie before the service exists, nor deploy before it is set" do
      for status <- [:missing, :trial], fixed? <- [true, false], build? <- [true, false] do
        steps = Up.deploy_steps(status, fixed?, build?)
        position = &Enum.find_index(steps, fn step -> step == &1 end)

        if :set_cookie in steps do
          assert position.(:set_cookie) > (position.(:create) || position.(:set_variables))
          assert position.(:set_cookie) < (position.(:upload) || position.(:redeploy))
        end
      end
    end
  end

  test "refuses to redeploy a sidecar built from source without --build",
       %{answer: answer, calls: calls} do
    release(answer, RELEASE_COOKIE: @cookie, RELEASE_DISTRIBUTION: "name")

    with_sidecar(answer, %{
      "PORTHOLE_TRIAL" => "true",
      "RAILWAY_DOCKERFILE_PATH" => "sidecar/Dockerfile"
    })

    assert_raise Mix.Error, ~r/built from source.*--build/s, fn -> Up.run(["shop"]) end
    refute calls.() =~ "variable set"
    refute calls.() =~ "redeploy"
  end

  test "redeploys from the source, so an image on :latest is pulled again",
       %{answer: answer, calls: calls} do
    answer.("redeploy---service", "Redeploying")
    capture_io(fn -> Porthole.Railway.redeploy("shop-porthole") end)
    assert calls.() =~ "redeploy --service shop-porthole --from-source --yes"
  end

  test "a deployment Railway skipped is finished", %{answer: answer} do
    answer.(
      "service-list",
      ~s([{"name":"shop-porthole","latestDeployment":{"id":"new","status":"SKIPPED"}}])
    )

    assert Porthole.Railway.await_deployment("shop-porthole", "old", 1) == "SKIPPED"
  end

  test "tells sidecars it started from permanent ones and other services" do
    assert Porthole.Railway.sidecar_kind(%{"PORTHOLE_TRIAL" => "true"}) == :trial
    assert Porthole.Railway.sidecar_kind(%{"PORTHOLE_TOKENS" => "a:b"}) == :sidecar
    assert Porthole.Railway.sidecar_kind(%{"PORT" => "8080"}) == :other
  end
end
