defmodule AlterneraProxy.Observatory.Changes.RepairText do
  @moduledoc """
  Makes captured runner text storable before it reaches Postgres.

  `raw_output` is whatever bytes a runner script printed. Postgres `text`
  refuses invalid UTF-8 (`22021 character_not_in_repertoire`) and the NUL
  byte, and a refused write used to leave the run `:running` for good — a
  BEAM whose standard output was `latin1` printed `±` as the lone byte
  `0xB1`. Each such sequence is replaced with U+FFFD here, so the run's
  verdict is never lost to a byte it cannot hold. A repair is logged: it
  means a runner wrote something other than UTF-8, which is worth fixing at
  the source.

  Options: `fields:` — the string attributes to repair.
  """
  use Ash.Resource.Change

  require Logger

  @replacement "�"

  @impl true
  def change(changeset, opts, _context) do
    Enum.reduce(Keyword.fetch!(opts, :fields), changeset, &repair_field/2)
  end

  defp repair_field(field, changeset) do
    case Ash.Changeset.fetch_change(changeset, field) do
      {:ok, value} when is_binary(value) ->
        case repair(value) do
          ^value ->
            changeset

          repaired ->
            Logger.warning(
              "Observatory: #{field} of run #{inspect(changeset.data.id)} was not valid " <>
                "UTF-8 (or held NUL bytes); stored with U+FFFD in their place"
            )

            Ash.Changeset.force_change_attribute(changeset, field, repaired)
        end

      _ ->
        changeset
    end
  end

  @doc """
  Returns `text` with every invalid UTF-8 sequence and every NUL byte
  replaced by U+FFFD; valid text comes back unchanged.
  """
  def repair(text) when is_binary(text) do
    text
    |> String.replace_invalid(@replacement)
    |> String.replace(<<0>>, @replacement)
  end
end
