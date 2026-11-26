defmodule AlterneraProxy.Resources.MigratorTest do
  # The `test` alias migrated the finance package before the suite started
  # (`mix alternera.resources.migrate`); this checks what that left and that a
  # second run changes nothing. A first run cannot happen here: the migrator
  # migrates from a Task, which deadlocks on a sandboxed connection.
  # async: false — the migrator runs on the package's shared schema.
  use AlterneraProxy.DataCase, async: false

  alias AlterneraProxy.Repo
  alias AlterneraProxy.Resources.Finance
  alias AlterneraProxy.Resources.Migrator

  test "the package's schema holds its tables, their versions and its own schema_migrations" do
    %{rows: rows} =
      Repo.query!(
        "SELECT table_name FROM information_schema.tables WHERE table_schema = 'resources_finance'"
      )

    tables = rows |> List.flatten() |> Enum.sort()

    assert tables ==
             Enum.sort(
               ~w(currencies currencies_versions exchange_rates exchange_rates_versions units_of_measure
                          units_of_measure_versions vat_codes vat_codes_versions schema_migrations)
             )
  end

  test "a second run is a no-op" do
    assert Migrator.migrate_all(log: false) == [{Finance, []}]
  end

  test "the migrations are the package's own" do
    path = Migrator.migrations_path(Finance)
    assert path =~ ~r{alternera_resources_finance/priv/resource_repo/migrations$}
    assert File.ls!(path) |> Enum.any?(&String.ends_with?(&1, "_initial.exs"))
  end
end
