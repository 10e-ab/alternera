defmodule Alternera.Repo.Migrations.SimulatorOffByDefault do
  @moduledoc """
  The Simulator is off until a tenant turns it on: in the default for new
  tenants, and in the list of every tenant there is.
  """

  use Ecto.Migration

  def up do
    alter table(:tenants) do
      modify :features_off, {:array, :text}, default: ["simulator"]
    end

    execute("""
    UPDATE tenants SET features_off = array_append(features_off, 'simulator')
    WHERE NOT 'simulator' = ANY(features_off)
    """)
  end

  def down do
    execute("UPDATE tenants SET features_off = array_remove(features_off, 'simulator')")

    alter table(:tenants) do
      modify :features_off, {:array, :text}, default: []
    end
  end
end
