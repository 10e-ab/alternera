defmodule Alternera.Editing.DraftMerge.Conflicts do
  @moduledoc """
  What a merge (`Editing.DraftMerge`) gathers as it goes: the picks it was
  given, the conflicts it met and its notes.
  """

  @blank %{
    name: nil,
    base: nil,
    theirs: nil,
    mine: nil,
    fields: [],
    removed_by: nil,
    holder: nil,
    inside: [],
    choices: [:mine, :theirs]
  }

  @type t :: %{picks: map(), conflicts: [map()], notes: [map()]}

  @doc "Nothing met yet."
  @spec new(map()) :: t()
  def new(picks), do: %{picks: picks, conflicts: [], notes: []}

  @doc "The value of `base`, `theirs` and `mine` to keep, or `:conflict`."
  @spec three_way(map()) :: {:ok, term()} | :conflict
  def three_way(%{base: base, theirs: theirs, mine: mine}) do
    cond do
      theirs == mine -> {:ok, mine}
      theirs == base -> {:ok, mine}
      mine == base -> {:ok, theirs}
      true -> :conflict
    end
  end

  @doc """
  Records a conflict and says what it is decided to: its pick, or `:mine`
  while it has none it can take. A key met before is not recorded twice.
  """
  @spec decide(t(), map()) :: {:mine | :theirs | :both, t()}
  def decide(acc, attrs) do
    conflict = Map.merge(@blank, attrs)
    pick = Map.get(acc.picks, conflict.key)
    pick = if pick in conflict.choices, do: pick

    if Enum.any?(acc.conflicts, &(&1.key == conflict.key)),
      do: {pick || :mine, acc},
      else: {pick || :mine, %{acc | conflicts: [Map.put(conflict, :pick, pick) | acc.conflicts]}}
  end

  @doc "Records a note."
  @spec note(t(), map()) :: t()
  def note(acc, note), do: %{acc | notes: [note | acc.notes]}

  @doc "The conflicts, in the order they were met."
  @spec list(t()) :: [map()]
  def list(acc), do: Enum.reverse(acc.conflicts)

  @doc "The notes, in the order they were made."
  @spec notes(t()) :: [map()]
  def notes(acc), do: Enum.reverse(acc.notes)

  @doc "The other side."
  @spec other(:mine | :theirs) :: :mine | :theirs
  def other(:mine), do: :theirs
  def other(:theirs), do: :mine
end
