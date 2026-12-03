defmodule Mix.Tasks.Alternera.Resources.Migrate do
  @shortdoc "Runs the migrations of the configured resource packages"

  @moduledoc """
  Runs the migrations of every resource package under
  `config :alternera, :resource_domains`, after the proxy's own: the
  `ecto.migrate` alias runs this task after Ecto's (spec 069).

      mix alternera.resources.migrate [--quiet]

  It runs on `Alternera.Resource.Repo`, or on the repo that one is
  routed to (the main repo, in the tests). With no package configured it
  does nothing.
  """

  use Boundary, classify_to: Alternera

  use Mix.Task

  alias Alternera.Resource.Repo, as: ResourceRepo
  alias Alternera.Resources.Migrator
  alias Alternera.Resources.Registry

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
