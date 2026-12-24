defmodule Alternera.Specs.Changes.TidyHeadings do
  @moduledoc """
  Keeps a spec's `headings` in the one form everything reads: each name
  trimmed, and refused when one is blank, longer than 120 characters or
  there twice (whatever its case).
  """

  use Ash.Resource.Change

  @max 120

  @impl true
  def change(changeset, _opts, _context) do
    case Ash.Changeset.fetch_change(changeset, :headings) do
      {:ok, headings} -> tidy(changeset, Enum.map(headings || [], &String.trim/1))
      :error -> changeset
    end
  end

  defp tidy(changeset, headings) do
    case problem(headings) do
      nil ->
        Ash.Changeset.force_change_attribute(changeset, :headings, headings)

      message ->
        Ash.Changeset.add_error(changeset, field: :headings, message: message)
    end
  end

  defp problem(headings) do
    folded = Enum.map(headings, &String.downcase/1)

    cond do
      "" in headings ->
        "a heading needs a name"

      Enum.any?(headings, &(String.length(&1) > @max)) ->
        "a heading is at most #{@max} characters"

      length(Enum.uniq(folded)) != length(folded) ->
        "a heading is there twice"

      true ->
        nil
    end
  end
end
