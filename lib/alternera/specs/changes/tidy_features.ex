defmodule Alternera.Specs.Changes.TidyFeatures do
  @moduledoc """
  Keeps a spec's `features` in the one form everything reads: each name
  trimmed, and refused when one is blank, longer than 120 characters or
  there twice (whatever its case).
  """

  use Ash.Resource.Change

  @max 120

  @impl true
  def change(changeset, _opts, _context) do
    case Ash.Changeset.fetch_change(changeset, :features) do
      {:ok, features} -> tidy(changeset, Enum.map(features || [], &String.trim/1))
      :error -> changeset
    end
  end

  defp tidy(changeset, features) do
    case problem(features) do
      nil ->
        Ash.Changeset.force_change_attribute(changeset, :features, features)

      message ->
        Ash.Changeset.add_error(changeset, field: :features, message: message)
    end
  end

  defp problem(features) do
    folded = Enum.map(features, &String.downcase/1)

    cond do
      "" in features ->
        "a feature needs a name"

      Enum.any?(features, &(String.length(&1) > @max)) ->
        "a feature is at most #{@max} characters"

      length(Enum.uniq(folded)) != length(folded) ->
        "a feature is there twice"

      true ->
        nil
    end
  end
end
