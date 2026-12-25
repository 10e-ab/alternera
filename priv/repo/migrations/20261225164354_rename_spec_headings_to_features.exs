defmodule Alternera.Repo.Migrations.RenameSpecHeadingsToFeatures do
  @moduledoc """
  A spec's headings are its features: `specs.headings` becomes `features`
  and `spec_scenarios.heading` becomes `feature`.

  The versions of both (`specs_versions`, `spec_scenarios_versions`) keep
  each row's attributes under their names in `changes`, and a spec's
  history is read from them (`Specs.History`), so the key is renamed
  there too.
  """

  use Ecto.Migration

  def up do
    rename table(:spec_scenarios), :heading, to: :feature

    rename table(:specs), :headings, to: :features

    rename_key("spec_scenarios_versions", "heading", "feature")
    rename_key("specs_versions", "headings", "features")
  end

  def down do
    rename_key("specs_versions", "features", "headings")
    rename_key("spec_scenarios_versions", "feature", "heading")

    rename table(:specs), :features, to: :headings

    rename table(:spec_scenarios), :feature, to: :heading
  end

  defp rename_key(table, from, to) do
    execute("""
    UPDATE #{table}
    SET changes = (changes - '#{from}') || jsonb_build_object('#{to}', changes -> '#{from}')
    WHERE changes ? '#{from}'
    """)
  end
end
