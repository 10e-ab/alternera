defmodule Mix.Tasks.Alternera.Resources.Migrate do
  @shortdoc "Runs the migrations of the configured resource packages"

  @moduledoc """
  Runs the migrations of every resource package under
  `config :alternera_proxy, :resource_domains`, after the proxy's own: the
  `ecto.migrate` alias runs this task after Ecto's (spec 069).

      mix alternera.resources.migrate [--quiet]

  It runs on `AlterneraProxy.Resource.Repo`, or on the repo that one is
  routed to (the main repo, in the tests). With no package configured it
  does nothing.
  """

  use Boundary, classify_to: AlterneraProxy

  use Mix.Task

  alias AlterneraProxy.Resource.Repo, as: ResourceRepo
  alias AlterneraProxy.Resources.Migrator
  alias AlterneraProxy.Resources.Registry

  @requirements ["app.config"]

  @impl Mix.Task
  def run(args) do
    {opts, _, _} = OptionParser.parse(args, strict: [quiet: :boolean])
    log = if opts[:quiet], do: false, else: :info

    if Enum.empty?(Registry.domains()) do
      :ok
    else
      # In the tests the resource repo's default dynamic repo is the main
      # repo, so that is the one to start.
      repo = ResourceRepo.get_dynamic_repo()

      {:ok, _, _} = Ecto.Migrator.with_repo(repo, fn _ -> Migrator.migrate_all(log: log) end)

      :ok
    end
  end
end
