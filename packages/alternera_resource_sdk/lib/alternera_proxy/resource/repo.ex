defmodule AlterneraProxy.Resource.Repo do
  @moduledoc """
  The AshPostgres repo every resource package's resources live on.

  A package is a Mix dependency of the proxy and compiles before it, so its
  resources cannot name `AlterneraProxy.Repo`; they name this repo instead.
  The proxy points it at its own database (`config/runtime.exs`), where each
  package has a Postgres schema of its own, `resources_<package id>`.

  `use AshPostgres.Repo` does not pass `default_dynamic_repo` on to Ecto, so
  the Ecto repo is declared here and AshPostgres is told not to declare one.
  The default dynamic repo is `config :alternera_resource_sdk, :dynamic_repo`
  at compile time, this module unless set: the proxy's test configuration
  sets it to `AlterneraProxy.Repo`, so resource queries run on the test's
  sandbox connection. A second sandboxed connection cannot work there: a
  tenant inserted on one connection is uncommitted, and the foreign key from
  a resource row on the other connection waits for it.
  """

  use Ecto.Repo,
    otp_app: :alternera_resource_sdk,
    adapter: Ecto.Adapters.Postgres,
    default_dynamic_repo:
      Application.compile_env(:alternera_resource_sdk, :dynamic_repo, __MODULE__)

  use AshPostgres.Repo, otp_app: :alternera_resource_sdk, define_ecto_repo?: false

  # The same answers as `AlterneraProxy.Repo`, the database this repo shares.
  @impl AshPostgres.Repo
  def installed_extensions, do: ["ash-functions", "citext"]

  @impl AshPostgres.Repo
  def prefer_transaction?, do: false

  @impl AshPostgres.Repo
  def min_pg_version, do: %Version{major: 18, minor: 0, patch: 0}
end
