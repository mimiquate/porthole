defmodule Mix.Tasks.Porthole.Railway.Up do
  @shortdoc "Starts a Porthole sidecar next to an app on Railway, without touching the app"

  @moduledoc """
  Lets an agent observe an app running on Railway, without changing or
  redeploying the app. From a folder linked to the app's project and
  environment (`railway link`):

      $ mix porthole.railway.up my-app

  `my-app` is the app's service. It adds a sidecar service to the same
  project and environment (`my-app-porthole`), and:

    1. reads the app's distribution settings from its running release (over
       `railway ssh`);
    2. gives the sidecar the app's cookie: a reference to the app's
       `RELEASE_COOKIE` variable when it has one (`${{my-app.RELEASE_COOKIE}}`,
       so the cookie is never read), or else the cookie of the running
       release, set from stdin. It is never printed or written to disk, and
       the agent never gets it;
    3. generates a token for you;
    4. deploys the sidecar from the published image;
    5. checks, through a temporary SSH tunnel, that it observes the app's
       replicas;
    6. prints the commands to open the tunnel and connect your agent.

  The app needs nothing from Porthole: any Elixir release on OTP 27+
  started with long names (`RELEASE_DISTRIBUTION=name`, with `RELEASE_NODE`
  set to an address on Railway's private network). `railway ssh` and the
  tunnel need an SSH key registered with Railway (`railway ssh keys add`).
  `mix porthole.railway.down my-app` removes everything.

  Running it again is safe: it updates the same sidecar, issues a new token
  (the previous one stops working) and picks up the app's current settings.
  An app whose cookie is generated at build time (no `RELEASE_COOKIE`
  variable) gets a new one on every deploy; run `up` again after deploying it.

  ## Options

    * `--name NAME` - the sidecar's service (default: `<app>-porthole`).
    * `--client ID` - who the token is for, as the audit log shows it
      (default: your user name).
    * `--image IMAGE` - the sidecar image, when the service is created
      (default: the published `ghcr.io/mimiquate/porthole-sidecar:latest`).
    * `--build` - build the sidecar from source instead of deploying the
      published image (e.g. to try local changes); run it from a checkout of
      Porthole. Only the files git tracks are uploaded, as they are in your
      working tree: untracked ones (such as a local config/) never leave
      your machine.
    * `--trace` - let the agent trace (`Porthole.Trace`): who sends to a
      process, where time goes, why processes exit. Off by default.
    * `--trace-shapes` - also let traces record shapes (implies `--trace`).
      Off by default: shapes show map keys, which can be personal data.

  Set `PORTHOLE_RAILWAY` to use a `railway` executable that is not on the
  `PATH`.
  """

  use Mix.Task

  alias Porthole.{Railway, Trial}

  @switches [
    name: :string,
    client: :string,
    image: :string,
    build: :boolean,
    trace: :boolean,
    trace_shapes: :boolean
  ]

  @impl true
  def run(args) do
    case OptionParser.parse(args, strict: @switches) do
      {opts, [app], []} ->
        up(app, opts)

      _ ->
        Mix.raise(
          "usage: mix porthole.railway.up APP [--name NAME] [--client ID] [--image IMAGE | --build] [--trace] [--trace-shapes]"
        )
    end
  end

  defp up(app_name, opts) do
    sidecar = opts[:name] || "#{app_name}-porthole"
    client = opts[:client] || System.get_env("USER") || "me"
    shell = Mix.shell()
    name_option = if opts[:name], do: " --name #{sidecar}", else: ""

    # Checks --image/--build before anything is created.
    root = build_root(opts)
    app = Railway.app(app_name)
    fixed_cookie? = Map.has_key?(app.variables, "RELEASE_COOKIE")

    shell.info("Reading #{app_name}'s distribution settings from its running release...")
    release = Railway.release(app_name, not fixed_cookie?)
    check_release!(app_name, release)
    dns = release.dns || app.variables["RAILWAY_PRIVATE_DOMAIN"] || "#{app_name}.railway.internal"

    status = Railway.sidecar_status(sidecar)

    case status do
      :sidecar ->
        Mix.raise("""
        #{sidecar} is a Porthole sidecar that was not started by this command (a
        permanent one, for instance). It is left alone: pick another --name.
        """)

      :other ->
        Mix.raise("#{sidecar} already exists and is not a Porthole sidecar; pick another --name")

      _missing_or_trial ->
        :ok
    end

    if status == :trial, do: check_source!(sidecar, root, opts)

    token = Porthole.Auth.generate()

    variables =
      sidecar_variables(app_name, release, dns, fixed_cookie?, client, token, opts)
      |> then(
        &if root, do: Map.put(&1, "RAILWAY_DOCKERFILE_PATH", "sidecar/Dockerfile"), else: &1
      )

    shell.info("Deploying #{sidecar} (observing #{dns})...")

    image = if root, do: nil, else: opts[:image] || Trial.default_image()
    steps = deploy_steps(status, fixed_cookie?, root != nil)

    previous =
      Enum.reduce(steps, nil, fn
        :create, previous ->
          Railway.create(sidecar, image, variables)
          previous

        :await_first, _previous ->
          Railway.await_first_deployment(sidecar)

        :remember_latest, _previous ->
          Railway.latest_deployment(sidecar)

        :set_variables, previous ->
          Railway.set_variables(sidecar, variables)
          previous

        :set_cookie, previous ->
          Railway.set_secret(sidecar, "RELEASE_COOKIE", release.cookie)
          previous

        :upload, previous ->
          Railway.upload(sidecar, root)
          previous

        :redeploy, previous ->
          Railway.redeploy(sidecar)
          previous
      end)

    case Railway.await_deployment(sidecar, previous) do
      "SUCCESS" ->
        :ok

      other ->
        Mix.raise(
          "#{sidecar} did not deploy (#{other}); check its logs: railway logs --service #{sidecar}"
        )
    end

    shell.info("Checking what #{sidecar} observes...")
    user = Railway.ssh_user(sidecar)
    observed = Railway.with_tunnel(user, &Trial.observed_nodes(&1, token, app.replicas))

    case Trial.report(observed, sidecar, app_name, app.replicas) do
      {:ok, message} ->
        shell.info("\n" <> message <> "\n")

      {:error, message} ->
        shell.error("\n#{message}\nCheck its logs with: railway logs --service #{sidecar}\n")
    end

    shell.info("""
    Open the tunnel, and keep it running while the agent works (it uses your
    SSH key registered with Railway):

        #{Railway.tunnel_command(user)}

    Connect your agent, e.g. Claude Code (this token is shown only once):

        claude mcp add --transport http #{sidecar} http://localhost:4040/ --header "Authorization: Bearer #{token}"

    Remove everything when you are done (the app is not touched):

        mix porthole.railway.down #{app_name}#{name_option}
    """)

    unless fixed_cookie? do
      shell.info("""
      Note: #{app_name} has no RELEASE_COOKIE variable, so its cookie is generated
      when it is built and changes on every deploy. Run this command again after
      deploying #{app_name}, or set RELEASE_COOKIE as a variable of #{app_name}.
      """)
    end
  end

  @doc false
  # What `up` does to deploy the sidecar, in order, for a sidecar that is
  # `:missing` (to create) or `:trial` (to update), whose cookie is a
  # reference (`fixed_cookie?`) or read from the release, built from source
  # (`build?`) or from an image:
  #
  #   * `:create` - adds the service; from an image, it deploys at once;
  #   * `:set_variables` - updates an existing sidecar's variables;
  #   * `:set_cookie` - sets a cookie read from the release, from stdin,
  #     once the service exists;
  #   * `:upload` or `:redeploy` - deploys the change;
  #   * `:remember_latest`, `:await_first` - note the latest deployment
  #     before the change (or the one creating the service started), so that
  #     its status is not taken for the new deployment's.
  @spec deploy_steps(:missing | :trial, boolean(), boolean()) :: [atom()]
  def deploy_steps(status, fixed_cookie?, build?) do
    deploy = if build?, do: :upload, else: :redeploy
    cookie = if fixed_cookie?, do: [], else: [:set_cookie]

    case {status, fixed_cookie?, build?} do
      # Created from an image with its cookie referenced: that first
      # deployment is the one to wait for.
      {:missing, true, false} -> [:create]
      {:missing, false, false} -> [:create, :await_first, :set_cookie, :redeploy]
      {:missing, _, true} -> [:create | cookie] ++ [:upload]
      {:trial, _, _} -> [:remember_latest, :set_variables | cookie] ++ [deploy]
    end
  end

  @doc false
  # The checkout to build the sidecar from with --build, or nil for an image.
  @spec build_root(keyword()) :: Path.t() | nil
  def build_root(opts) do
    cond do
      opts[:build] && opts[:image] ->
        Mix.raise("pass either --image or --build, not both")

      opts[:build] ->
        root = Path.expand("../../..", __DIR__)

        unless File.exists?(Path.join(root, "sidecar/Dockerfile")) do
          Mix.raise("--build builds the sidecar from source: run it from a checkout of Porthole")
        end

        root

      true ->
        nil
    end
  end

  # An existing sidecar is redeployed from its latest deployment, so it keeps
  # its source: an upload (--build) or the image it was created from.
  defp check_source!(sidecar, root, opts) do
    built? = Map.has_key?(Railway.variables(sidecar), "RAILWAY_DOCKERFILE_PATH")

    cond do
      built? and root == nil ->
        Mix.raise("""
        #{sidecar} was built from source (--build): pass --build again, or run
        mix porthole.railway.down first to deploy it from an image.
        """)

      opts[:image] ->
        Mix.shell().info("""
        #{sidecar} already exists and keeps its image: run mix porthole.railway.down
        first to deploy it from #{opts[:image]}.
        """)

      true ->
        :ok
    end
  end

  defp check_release!(app, release) do
    if release.distribution != "name" do
      Mix.raise("""
      #{app} does not run with long names (RELEASE_DISTRIBUTION=name), so the
      sidecar cannot join it. Set, in its rel/env.sh.eex:

          export RELEASE_DISTRIBUTION=name
          export RELEASE_NODE="#{app}@$(hostname -i | awk '{print $1}')"
          export ERL_AFLAGS="-proto_dist inet6_tcp"

      (the first address is IPv6 on Railway's private network), and redeploy it.
      """)
    end
  end

  @doc false
  # The sidecar's variables besides a cookie read from the release: none is
  # secret (the token as its hash; the cookie as a reference to the app's
  # variable). Every one is set each time, so running `up` again with other
  # options replaces the previous values.
  @spec sidecar_variables(
          String.t(),
          Trial.release(),
          String.t(),
          boolean(),
          String.t(),
          String.t(),
          keyword()
        ) :: %{String.t() => String.t()}
  def sidecar_variables(app, release, dns, fixed_cookie?, client, token, opts) do
    trace? = opts[:trace] || opts[:trace_shapes] || false

    %{
      "PORTHOLE_TOKENS" => "#{client}:#{Porthole.Auth.hash(token)}",
      "DNS_CLUSTER_QUERY" => dns,
      Trial.trial_marker() => "true",
      # Distribution over the same address family as the app's nodes.
      "ERL_AFLAGS" => if(release.inet6, do: "-proto_dist inet6_tcp", else: ""),
      "PORTHOLE_TRACE" => to_string(trace?),
      "PORTHOLE_TRACE_SHAPES" => to_string(opts[:trace_shapes] || false)
    }
    |> then(fn vars ->
      if fixed_cookie?,
        do: Map.put(vars, "RELEASE_COOKIE", "${{#{app}.RELEASE_COOKIE}}"),
        else: vars
    end)
  end
end
