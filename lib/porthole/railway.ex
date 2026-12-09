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

  # Deployment statuses after which nothing more happens on its own.
  @finished ~w(SUCCESS FAILED CRASHED REMOVED SKIPPED)

  @type variables :: %{String.t() => String.t()}
  @type app :: %{name: String.t(), replicas: pos_integer(), variables: variables()}
  @type sidecar_status :: :missing | :trial | :sidecar | :other

  @doc "The `railway` executable: `PORTHOLE_RAILWAY`, or `railway` on the PATH."
  @spec executable() :: String.t()
  def executable do
    path = System.get_env("PORTHOLE_RAILWAY") || System.find_executable("railway")
    path || Mix.raise("railway is not installed (https://docs.railway.com/cli)")
  end

  @doc """
  The app's service in the linked project and environment, with its running
  replicas and its variables (which may hold the cookie: never shown).
  """
  @spec app(String.t()) :: app()
  def app(name) do
    case find_service(name) do
      nil ->
        Mix.raise("""
        could not find the service #{name} in the Railway project linked to this
        folder: run `railway link` here, or run this command from your app's folder
        """)

      %{"replicas" => %{"running" => replicas}} when replicas > 0 ->
        %{name: name, replicas: replicas, variables: variables(name)}

      _not_running ->
        Mix.raise("#{name} has no running replica to observe")
    end
  end

  @doc """
  Reads the running release's distribution settings over `railway ssh`,
  including its cookie unless `include_cookie?` is false.
  """
  @spec release(String.t(), boolean()) :: Trial.release()
  def release(app, include_cookie?) do
    # stdout holds the cookie: it is parsed, never shown. stderr goes to the
    # terminal, except for `railway ssh`'s own errors, explained below.
    case railway(["ssh", "--service", app, Trial.inspect_command(include_cookie?)]) do
      {output, 0} ->
        output
        |> Trial.parse_release()
        |> check_cookie!(app, include_cookie?)

      {output, status} ->
        Mix.raise("""
        could not inspect #{app}'s running release (railway ssh exited with #{status}).
        #{ssh_hint(output)}
        """)
    end
  end

  defp check_cookie!(%{cookie: nil}, app, true), do: Mix.raise("could not read #{app}'s cookie")
  defp check_cookie!(release, _app, _include_cookie?), do: release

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
  @spec sidecar_status(String.t()) :: sidecar_status()
  def sidecar_status(name) do
    if find_service(name), do: sidecar_kind(variables(name)), else: :missing
  end

  @doc false
  @spec sidecar_kind(variables()) :: :trial | :sidecar | :other
  def sidecar_kind(variables) do
    cond do
      Map.has_key?(variables, Trial.trial_marker()) -> :trial
      Map.has_key?(variables, "PORTHOLE_TOKENS") -> :sidecar
      Map.has_key?(variables, "PORTHOLE_PORT") -> :sidecar
      true -> :other
    end
  end

  @doc false
  # The service's variables, values included: they may hold the cookie, so
  # they are never shown.
  @spec variables(String.t()) :: variables()
  def variables(service) do
    json!(
      ["variable", "list", "--service", service, "--json"],
      "could not read the variables of #{service}"
    )
  end

  @doc """
  Creates the sidecar service with `variables` (none of them secret): from
  `image`, which deploys it, or, with `nil`, empty, for `upload/2` to deploy.
  """
  @spec create(String.t(), String.t() | nil, variables()) :: :ok
  def create(sidecar, image, variables) do
    image_args = if image, do: ["--image", image], else: []

    variable_args =
      Enum.flat_map(variables, fn {key, value} -> ["--variables", "#{key}=#{value}"] end)

    quiet!(
      ["add", "--service", sidecar] ++ image_args ++ variable_args,
      "could not create #{sidecar}"
    )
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
        _error -> Mix.raise("--build needs a git checkout of Porthole: #{root} is not one")
      end

    dir = Path.join(System.tmp_dir!(), "porthole-railway-#{System.unique_integer([:positive])}")

    try do
      # Deleted files and submodules (directories) are skipped.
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
  @spec set_variables(String.t(), variables()) :: :ok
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

    case Trial.run_with_input(executable(), args, value) do
      0 -> :ok
      _status -> Mix.raise("could not set #{key} on #{service}")
    end
  end

  @doc """
  Redeploys the service from its source, to pick up changed variables. A
  plain redeploy would run the existing deployment again: with
  `--from-source`, an image is pulled again, so a sidecar on `:latest` is
  upgraded.
  """
  @spec redeploy(String.t()) :: :ok
  def redeploy(service) do
    run!(
      ["redeploy", "--service", service, "--from-source", "--yes"],
      "could not redeploy #{service}"
    )
  end

  @doc "Deletes the service."
  @spec delete(String.t()) :: :ok
  def delete(service),
    do:
      quiet!(["service", "delete", "--service", service, "--yes"], "could not delete #{service}")

  @doc "The id of the service's latest deployment, or nil if it has none yet."
  @spec latest_deployment(String.t()) :: String.t() | nil
  def latest_deployment(service), do: deployment(service)["id"]

  @doc """
  Waits until the service has a deployment (any status), and returns its id:
  a service just created starts deploying on its own.
  """
  @spec await_first_deployment(String.t(), pos_integer()) :: String.t()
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
  @spec await_deployment(String.t(), String.t() | nil, pos_integer()) :: String.t()
  def await_deployment(service, previous, attempts \\ 450) do
    case deployment(service) do
      %{"id" => id, "status" => status} when id != previous and status in @finished ->
        status

      _not_yet when attempts > 1 ->
        Process.sleep(2_000)
        await_deployment(service, previous, attempts - 1)

      _not_yet ->
        "TIMEOUT"
    end
  end

  defp deployment(service) do
    case find_service(service) do
      %{"latestDeployment" => %{} = deployment} -> deployment
      _none -> %{}
    end
  end

  @doc """
  The SSH user that reaches the service through #{@ssh_host}: its service
  instance id, the same across deploys.
  """
  @spec ssh_user(String.t()) :: String.t()
  def ssh_user(service) do
    with {output, 0} <- railway(["ssh", "config", "--service", service, "--dry-run"]),
         [_line, user] <- Regex.run(~r/^\s*User\s+(\S+)/m, output) do
      user
    else
      _error -> Mix.raise("could not find how to reach #{service} over SSH")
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

  defp find_service(name), do: Enum.find(services(), &(&1["name"] == name))

  defp services do
    json!(["service", "list", "--json"], """
    could not list the services of the Railway project linked to this folder:
    run `railway login`, and `railway link` here
    """)
  end

  defp json!(args, error) do
    case railway(args) do
      {output, 0} -> JSON.decode!(output)
      _error -> Mix.raise(error)
    end
  end

  # Output streamed to the terminal.
  defp run!(args, error) do
    case System.cmd(executable(), args, into: IO.stream(), stderr_to_stdout: true) do
      {_output, 0} -> :ok
      {_output, status} -> Mix.raise("#{error} (railway exited with #{status})")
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

  # stderr (warnings, errors) goes to the terminal, so stdout stays parseable.
  defp railway(args), do: System.cmd(executable(), args)
end
