defmodule Alternera.Intakes.Changes.NormalizeScenarioChanges do
  @moduledoc """
  Keeps a request's `scenario_changes` in the one form everything reads
  (`Alternera.Specs.ScenarioRows`: its own keys, text trimmed, an id on
  each row, the marks of a build kept as the request holds them) and
  refuses, with a sentence, a list that cannot be tidied.

  `import: true` (the `:import` and `:import_update` actions) takes the
  marks of a build as the export has them.

  Only the shape is checked here. Whether a row names a scenario of the
  request's spec and a test of its linked pipelines is
  `Alternera.Intakes.ScenarioChanges`' to say, which reads both.
  """

  use Ash.Resource.Change

  require Logger

  alias Alternera.Specs.ScenarioRows

  @impl true
  def change(changeset, opts, _context) do
    if Ash.Changeset.changing_attribute?(changeset, :scenario_changes) do
      given = Ash.Changeset.get_attribute(changeset, :scenario_changes)
      held = Map.get(changeset.data, :scenario_changes)

      case ScenarioRows.normalize(given, held, import: Keyword.get(opts, :import, false)) do
        {:ok, rows} ->
          Ash.Changeset.force_change_attribute(changeset, :scenario_changes, rows)

        {:error, message} ->
          Logger.warning("Intakes: scenario changes refused: #{message}")
          Ash.Changeset.add_error(changeset, field: :scenario_changes, message: message)
      end
    else
      changeset
    end
  end
end
