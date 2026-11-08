defmodule AlterneraProxy.Plugin.Editor.HeaderSuggestions do
  @moduledoc """
  Header names and values as a `<.suggest_input>` offers them: the names
  recorded in the source exchange first, then `AlterneraProxy.Plugin.HeaderCatalogue`'s,
  and for a value field the catalogue's typical values of the header its
  row names.

  A recorded name keeps its recorded spelling and says
  `"In the source exchange"` under it; a catalogue name that is already
  recorded, ignoring case, is left out, so `content-type` and
  `Content-Type` are not offered twice. A catalogue entry shows its
  description under it.

  A value field's list follows the name its row holds on the server, so
  it changes on the re-render after the name's `phx-change`; a header
  with no typical values (or a name not in the catalogue) gives `nil`,
  and the input renders plain.
  """

  alias AlterneraProxy.Plugin.HeaderCatalogue

  @recorded "In the source exchange"

  @typedoc "An entry as the `SuggestInput` hook reads it."
  @type suggestion :: %{value: String.t(), description: String.t() | nil}

  @doc """
  The header names `side` offers: `recorded` (names, or `{name, value}`
  pairs as `PipelinesLive.NameHints` holds them) first, then the
  catalogue's not among them.
  """
  @spec names(HeaderCatalogue.side(), [String.t() | {String.t(), term()}]) :: [suggestion()]
  def names(side, recorded \\ []) do
    merge([recorded(recorded), catalogue(side)])
  end

  @doc "`names/2` as JSON, for a caller that shares one list between many inputs."
  @spec names_json(HeaderCatalogue.side(), [String.t() | {String.t(), term()}]) :: String.t()
  def names_json(side, recorded \\ []), do: Jason.encode!(names(side, recorded))

  @doc """
  The typical values of the header `name` in `side`, or nil when the
  catalogue has none for it.
  """
  @spec values(HeaderCatalogue.side(), String.t() | nil) :: [suggestion()] | nil
  def values(side, name) do
    case HeaderCatalogue.values(side, name) do
      [] -> nil
      values -> values
    end
  end

  @doc "The recorded names as suggestions, saying where they come from."
  @spec recorded([String.t() | {String.t(), term()}]) :: [suggestion()]
  def recorded(names) do
    names
    |> Enum.map(fn
      {name, _value} -> name
      name -> name
    end)
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.map(&%{value: &1, description: @recorded})
  end

  @doc "The catalogue's names of `side` as suggestions, with their descriptions."
  @spec catalogue(HeaderCatalogue.side()) :: [suggestion()]
  def catalogue(side) do
    side
    |> HeaderCatalogue.headers()
    |> Enum.map(&%{value: &1.name, description: &1.description})
  end

  @doc """
  The lists in order, each name kept the first time it appears, ignoring
  case: so whatever comes first decides the spelling and the description.
  """
  @spec merge([[suggestion()]]) :: [suggestion()]
  def merge(lists) do
    lists
    |> Enum.concat()
    |> Enum.uniq_by(&String.downcase(&1.value))
  end
end
