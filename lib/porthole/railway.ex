defmodule Porthole.Railway do
  @moduledoc false
  # Drives `railway` (and `ssh`, for the tunnel) for `mix porthole.railway.up`
  # and `mix porthole.railway.down`: a sidecar service next to an app on
  # Railway, in the project and environment linked to the current directory
  # (`railway link`), set up and torn down without touching the app.
  #
  # The cookie: when the app sets RELEASE_COOKIE as a Railway variable, the
  # sidecar references it (${{app.RELEASE_COOKIE}}) and it is never read.
  # Otherwise (a cookie generated at build time) it is read from the running
  # release over `railway ssh` and set from stdin: never printed, logged or
  # written to disk. What is not Railway-specific lives in Porthole.Trial.

  alias Porthole.Trial

  @ssh_host "ssh.railway.com"

  @type app :: %{
          name: String.t(),
          replicas: pos_integer(),
          variables: %{String.t() => String.t()}
        }

  @doc "The `railway` executable: `PORTHOLE_RAILWAY`, or `railway` on the PATH."
  @spec executable() :: String.t()
  def executable do
    path = System.get_env("PORTHOLE_RAILWAY") || System.find_executable("railway")

    path ||
      raise Mix.Error, message: "railway is not installed (https://docs.railway.com/cli)"
  end

  @doc """
  The app's service in the linked project and environment, with its running
  replicas and its variables (which may hold the cookie: never shown).
  """
  @spec app(String.t()) :: app()
  def app(name) do
    service =
      Enum.find(services(), &(&1["name"] == name)) ||
        Mix.raise("""
        could not find the service #{name} in the Railway project linked to this
        folder: run `railway link` here, or run this command from your app's folder
        """)

    replicas = get_in(service, ["replicas", "running"]) || 0

    if replicas == 0 do
      Mix.raise("#{name} has no running replica to observe")
    end

    %{name: name, replicas: replicas, variables: variables(name)}
  end

  @doc """
  Reads the running release's distribution settings over `railway ssh`,
  including its cookie unless `include_cookie` is false.
  """
  @spec release(String.t(), boolean()) :: Trial.release()
  def release(app, include_cookie) do
    # stdout holds the cookie: it is parsed, never shown. stderr goes to the
    # terminal, except for `railway ssh`'s own errors, explained below.
    args = ["ssh", "--service", app, Trial.inspect_command(include_cookie)]

    case System.cmd(executable(), args) do
      {output, 0} ->
        release = Trial.parse_release(output)

        if include_cookie && !release.cookie do
          Mix.raise("could not read #{app}'s cookie")
        end

        release

      {output, status} ->
        Mix.raise("""
        could not inspect #{app}'s running release (railway ssh exited with #{status}).
        #{ssh_hint(output)}
        """)
    end
  end

  # `railway ssh` reports a missing key as JSON on stdout.
  defp ssh_hint(output) do
    if output =~ "no_ssh_key" do
      """
      Railway found no SSH key for you: register one with `railway ssh keys add`,
      and load it into your SSH agent (ssh-add) if it has a passphrase.
      """
    else
      "Check that `railway ssh --service <app>` opens a shell on it."
    end
  end

  @doc """
  What the service `name` is, as far as `up` and `down` are concerned:

    * `:missing` - it does not exist;
    * `:trial` - a sidecar deployed by `mix porthole.railway.up`;
    * `:sidecar` - a sidecar set up some other way (a team's permanent one),
      which `up` and `down` must not touch;
    * `:other` - any other service.
  """
  @spec sidecar_status(String.t()) :: :missing | :trial | :sidecar | :other
  def sidecar_status(name) do
    if Enum.any?(services(), &(&1["name"] == name)) do
      sidecar_kind(variables(name))
    else
      :missing
    end
  end

  @doc false
  @spec sidecar_kind(%{String.t() => String.t()}) :: :trial | :sidecar | :other
  def sidecar_kind(variables) do
    cond do
      variables[Trial.trial_marker()] ->
        :trial

      Map.has_key?(variables, "PORTHOLE_TOKENS") or Map.has_key?(variables, "PORTHOLE_PORT") ->
        :sidecar

      true ->
        :other
    end
  end

  @doc """
  Creates the sidecar service with `variables` (none of them secret): from
  `image`, which deploys it, or, with `nil`, empty, for `upload/2` to deploy.
  """
  @spec create(String.t(), String.t() | nil, %{String.t() => String.t()}) :: :ok
  def create(sidecar, image, variables) do
    vars = Enum.flat_map(variables, fn {key, value} -> ["--variables", "#{key}=#{value}"] end)
    image = if image, do: ["--image", image], else: []

    quiet!(["add", "--service", sidecar | image ++ vars], "could not create #{sidecar}")
  end

  @doc """
  Uploads a copy of the Porthole checkout at `root` for Railway to build and
  deploy as `service` (the service's `RAILWAY_DOCKERFILE_PATH` names the
  sidecar's Dockerfile).
  """
  @spec upload(String.t(), Path.t()) :: :ok
  def upload(service, root) do
    with_tracked_files(root, fn dir ->
      quiet!(
        ["up", dir, "--path-as-root", "--service", service, "--detach"],
        "could not upload the sidecar's source to #{service}"
      )
    end)
  end

  @doc false
  # Copies the files git tracks in `root`, as they are in the working tree,
  # to a temporary folder, and runs `fun` with it. Never the untracked ones:
  # `railway up` uploads a whole folder, and an untracked file can hold local
  # tokens (config/, for one).
  @spec with_tracked_files(Path.t(), (Path.t() -> result)) :: result when result: term()
  def with_tracked_files(root, fun) do
    files =
      case System.cmd("git", ["-C", root, "ls-files", "-z"], stderr_to_stdout: true) do
        {output, 0} -> String.split(output, <<0>>, trim: true)
        _ -> Mix.raise("--build needs a git checkout of Porthole: #{root} is not one")
      end

    dir = Path.join(System.tmp_dir!(), "porthole-railway-#{System.unique_integer([:positive])}")

    try do
      for file <- files, File.regular?(Path.join(root, file)) do
        target = Path.join(dir, file)
        File.mkdir_p!(Path.dirname(target))
        File.cp!(Path.join(root, file), target)
      end

      fun.(dir)
    after
      File.rm_rf(dir)
    end
  end

  @doc "Sets variables (none of them secret) without redeploying."
  @spec set_variables(String.t(), %{String.t() => String.t()}) :: :ok
  def set_variables(service, variables) do
    pairs = Enum.map(variables, fn {key, value} -> "#{key}=#{value}" end)

    run!(
      ["variable", "set" | pairs] ++ ["--service", service, "--skip-deploys"],
      "could not set the variables of #{service}"
    )
  end

  @doc "Sets a secret from stdin, so its value never appears in a command line."
  @spec set_secret(String.t(), String.t(), String.t()) :: :ok
  def set_secret(service, key, value) do
    args = ["variable", "set", key, "--stdin", "--service", service, "--skip-deploys"]

    if Trial.run_with_input(executable(), args, value) != 0 do
      Mix.raise("could not set #{key} on #{service}")
    end

    :ok
  end

  @doc "Redeploys the service, to pick up changed variables."
  @spec redeploy(String.t()) :: :ok
  def redeploy(service),
    do: run!(["redeploy", "--service", service, "--yes"], "could not redeploy #{service}")

  @doc "Deletes the service."
  @spec delete(String.t()) :: :ok
  def delete(service),
    do:
      quiet!(["service", "delete", "--service", service, "--yes"], "could not delete #{service}")

  @doc "The id of the service's latest deployment, or nil if it has none yet."
  @spec latest_deployment(String.t()) :: String.t() | nil
  def latest_deployment(service), do: get_in(deployment(service), ["id"])

  @doc """
  Waits until the service has a deployment (any status), and returns its id:
  a service just created starts deploying on its own.
  """
  @spec await_first_deployment(String.t(), non_neg_integer()) :: String.t()
  def await_first_deployment(service, attempts \\ 60) do
    case latest_deployment(service) do
      nil when attempts > 1 ->
        Process.sleep(2_000)
        await_first_deployment(service, attempts - 1)

      nil ->
        Mix.raise("#{service} did not start deploying")

      id ->
        id
    end
  end

  @doc """
  Waits until a deployment other than `previous` (the latest one before the
  change, or nil) has finished, and returns its status (`"SUCCESS"`,
  `"FAILED"`, ...), or `"TIMEOUT"`. Comparing ids keeps an earlier
  deployment's status from being taken for the new one's.
  """
  @spec await_deployment(String.t(), String.t() | nil, non_neg_integer()) :: String.t()
  def await_deployment(service, previous, attempts \\ 450) do
    deployment = deployment(service)

    cond do
      deployment["id"] not in [nil, previous] and
          deployment["status"] in ["SUCCESS", "FAILED", "CRASHED", "REMOVED", "SKIPPED"] ->
        deployment["status"]

      attempts <= 1 ->
        "TIMEOUT"

      true ->
        Process.sleep(2_000)
        await_deployment(service, previous, attempts - 1)
    end
  end

  defp deployment(service) do
    services()
    |> Enum.find(%{}, &(&1["name"] == service))
    |> Map.get("latestDeployment")
    |> Kernel.||(%{})
  end

  @doc """
  The SSH user that reaches the service through #{@ssh_host}: its service
  instance id, the same across deploys.
  """
  @spec ssh_user(String.t()) :: String.t()
  def ssh_user(service) do
    {output, status} = railway(["ssh", "config", "--service", service, "--dry-run"])

    case Regex.run(~r/^\s*User\s+(\S+)/m, output) do
      [_, user] when status == 0 -> user
      _ -> Mix.raise("could not find how to reach #{service} over SSH")
    end
  end

  @doc "The command that opens the tunnel to the sidecar on local port 4040."
  @spec tunnel_command(String.t()) :: String.t()
  def tunnel_command(user), do: Enum.join(["ssh" | tunnel_args(user, 4040)], " ")

  @doc """
  Opens a temporary SSH tunnel to the sidecar and runs `fun` with the local
  port, closing the tunnel afterwards.
  """
  @spec with_tunnel(String.t(), (pos_integer() -> result)) :: result when result: term()
  def with_tunnel(user, fun) do
    ssh = System.find_executable("ssh") || Mix.raise("ssh is not installed")
    Trial.with_tunnel(ssh, &tunnel_args(user, &1), fun)
  end

  defp tunnel_args(user, port) do
    # accept-new: trust ssh.railway.com on first use, refuse a changed key.
    ["-N", "-o", "ExitOnForwardFailure=yes", "-o", "StrictHostKeyChecking=accept-new"] ++
      ["-L", "#{port}:127.0.0.1:4040", "#{user}@#{@ssh_host}"]
  end

  @doc "Runs `railway` with output streamed to the terminal; raises on failure."
  @spec run!([String.t()], String.t()) :: :ok
  def run!(args, error) do
    case System.cmd(executable(), args, into: IO.stream(), stderr_to_stdout: true) do
      {_, 0} -> :ok
      {_, status} -> Mix.raise("#{error} (railway exited with #{status})")
    end
  end

  # For commands that echo every answer as if typed (`add`, `service
  # delete`): their output is shown only on failure.
  defp quiet!(args, error) do
    case System.cmd(executable(), args, stderr_to_stdout: true) do
      {_output, 0} -> :ok
      {output, status} -> Mix.raise("#{error} (railway exited with #{status}):\n#{output}")
    end
  end

  defp services do
    case railway(["service", "list", "--json"]) do
      {output, 0} ->
        JSON.decode!(output)

      _ ->
        Mix.raise("""
        could not list the services of the Railway project linked to this folder:
        run `railway login`, and `railway link` here
        """)
    end
  end

  @doc false
  # The service's variables, values included: they may hold the cookie, so
  # they are never shown.
  @spec variables(String.t()) :: %{String.t() => String.t()}
  def variables(service) do
    case railway(["variable", "list", "--service", service, "--json"]) do
      {output, 0} -> JSON.decode!(output)
      _ -> Mix.raise("could not read the variables of #{service}")
    end
  end

  # stderr (warnings, errors) goes to the terminal, so stdout stays parseable.
  defp railway(args), do: System.cmd(executable(), args)
end
