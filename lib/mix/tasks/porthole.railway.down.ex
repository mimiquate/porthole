defmodule Mix.Tasks.Porthole.Railway.Down do
  @shortdoc "Removes the Porthole sidecar started with mix porthole.railway.up"

  @moduledoc """
  Deletes the sidecar service, with its variables and tokens, from the
  project and environment linked to the current folder:

      $ mix porthole.railway.down my-app

  The app itself is not touched: nothing was installed in it. Only a
  sidecar started by `mix porthole.railway.up` is deleted: any other
  service, including a Porthole sidecar set up some other way (a team's
  permanent one), is refused. It asks you to type the sidecar's name to
  confirm.

  ## Options

    * `--name NAME` - the sidecar's service (default: `<app>-porthole`).
    * `--yes` - do not ask for confirmation.
  """

  use Mix.Task

  alias Porthole.{Railway, Trial}

  @impl true
  def run(args) do
    case OptionParser.parse(args, strict: [name: :string, yes: :boolean]) do
      {opts, [app], []} -> down(opts[:name] || "#{app}-porthole", opts[:yes])
      _ -> Mix.raise("usage: mix porthole.railway.down APP [--name NAME] [--yes]")
    end
  end

  defp down(sidecar, yes?) do
    case Railway.sidecar_status(sidecar) do
      :missing ->
        Mix.shell().info("#{sidecar} does not exist: nothing to remove.")

      :other ->
        Mix.raise("#{sidecar} is not a Porthole sidecar; refusing to delete it")

      :sidecar ->
        Mix.raise("""
        #{sidecar} is a Porthole sidecar that was not started by mix porthole.railway.up
        (a permanent one, for instance); refusing to delete it. Use railway service
        delete if you really mean to.
        """)

      :trial ->
        if yes? || Trial.confirmed?(sidecar) do
          Railway.delete(sidecar)

          Mix.shell().info("""
          #{sidecar} is gone. If you connected an agent, remove it too, from the
          folder where you added it, e.g.:

              claude mcp remove #{sidecar}
          """)
        end
    end
  end
end
