defmodule AlterneraProxy.Plugins.Script.DeclaredOutputs do
  @moduledoc """
  The named values a Script step declares (its `"outputs"` setting): the
  keys of its keyed `outputs` output, each `%{"name", "type",
  "description"}`, the type one of `text`, `number`, `boolean` and `json`
  (`Plugin.ValueType`'s, `text` when absent) and the description
  optional.

      [%{"name" => "order_id", "type" => "number", "description" => "The new order's id"}]

  The declaration is what the proxy lists and renames: a later step's
  From picker offers its names (`Plugins.Script.output_keys/1`), and
  renaming an entry moves the steps that read it. The runtime does not
  read it: a script still sets any `outputs.<name>` it assigns. A step
  without the setting, or with an empty list, declares nothing, and its
  keys are what the source assigns (`Script.Reads.output_names/1`), as
  before the setting.

  A name is a Lua name (a letter or `_`, then letters, digits and `_`, at
  most 64), not a Lua keyword, so the script can write `outputs.<name>`;
  each is declared once, and a step declares at most #{32}. A declaration
  that disagrees with the source is no error but a warning
  (`warnings/1`): one per name the source assigns that is not declared,
  one per declared name it assigns nowhere.
  """

  alias AlterneraProxy.Plugins.Script.Reads

  @max 32
  @types ~w(text number boolean json)
  @keys ~w(name type description)
  @name ~r/\A[A-Za-z_][A-Za-z0-9_]{0,63}\z/
  @keywords ~w(and break do else elseif end false for function goto if in local nil not or
               repeat return then true until while)

  @doc "The most entries a step declares."
  @spec max() :: pos_integer()
  def max, do: @max

  @doc "The types an entry may have."
  @spec types() :: [String.t()]
  def types, do: @types

  @doc "A new entry, of type text."
  @spec new(String.t()) :: map()
  def new(name), do: %{"name" => name, "type" => "text", "description" => ""}

  @doc "Whether `name` is one an entry may have."
  @spec name?(term()) :: boolean()
  def name?(name), do: is_binary(name) and Regex.match?(@name, name) and name not in @keywords

  @doc """
  What is wrong with a stored `"outputs"` setting (nil or a list), one
  message per problem, `"Script outputs: entry <n> (<name>): …"`; `[]`
  when it is valid.
  """
  @spec errors(term()) :: [String.t()]
  def errors(nil), do: []

  def errors(list) when is_list(list) and length(list) > @max,
    do: ["Script outputs: a step declares at most #{@max} named values"]

  def errors(list) when is_list(list) do
    {errors, _seen} =
      list
      |> Enum.with_index(1)
      |> Enum.reduce({[], MapSet.new()}, fn {entry, index}, {errors, seen} ->
        case entry_errors(entry) do
          [] ->
            name = String.trim(entry["name"])

            if MapSet.member?(seen, name),
              do: {["#{label(entry, index)}: declared twice" | errors], seen},
              else: {errors, MapSet.put(seen, name)}

          problems ->
            label = label(entry, index)
            {Enum.reverse(Enum.map(problems, &"#{label}: #{&1}")) ++ errors, seen}
        end
      end)

    Enum.reverse(errors)
  end

  def errors(_other), do: ["Script outputs must be a list of named values"]

  @doc """
  The declared names of `settings` (a step's stored settings), in order;
  `[]` when it declares none or the list is not one.
  """
  @spec names(map()) :: [String.t()]
  def names(settings) when is_map(settings) do
    case list(settings) do
      list when is_list(list) ->
        for %{} = entry <- list,
            name = entry |> field("name") |> trim(),
            name != "",
            uniq: true,
            do: name

      _none ->
        []
    end
  end

  def names(_settings), do: []

  @doc "Whether `settings` declare any named value (a non-empty `\"outputs\"` list)."
  @spec declared?(map()) :: boolean()
  def declared?(settings) when is_map(settings), do: match?([_ | _], list(settings))
  def declared?(_settings), do: false

  @doc """
  The keys of the step's `outputs`: the declared names when it declares
  any, else the names its source assigns (`Script.Reads.output_names/1`).
  """
  @spec keys(map()) :: [String.t()]
  def keys(settings) when is_map(settings) do
    if declared?(settings), do: names(settings), else: Reads.output_names(source(settings))
  end

  def keys(_settings), do: []

  @doc """
  Where the declaration and the source disagree, each a sentence: the
  names the source assigns that are not declared, then the declared names
  it assigns nowhere. A step that declares nothing gets one nudge, when
  its source assigns any name. Then each Copy row (a To row of `outputs`
  with a name, `copied_unknown/1`) whose name the script neither declares
  nor assigns: it would copy nothing.
  """
  @spec warnings(map()) :: [String.t()]
  def warnings(settings) when is_map(settings) do
    declaration_warnings(settings) ++
      for name <- copied_unknown(settings),
          do: "copies output #{name}, which the script neither declares nor assigns"
  end

  def warnings(_settings), do: []

  @doc """
  The names Copy rows copy (`targets` rows of output `outputs` with a
  `key`) that the step neither declares nor assigns as `outputs.<name> =`,
  each once, in order. None while the step names no output at all: a
  script that sets its names another way (`outputs["x-y"]`, a loop) is not
  read, and nothing is known to compare with.
  """
  @spec copied_unknown(map()) :: [String.t()]
  def copied_unknown(settings) when is_map(settings) do
    known = Enum.uniq(names(settings) ++ Reads.output_names(source(settings)))

    copied =
      for %{"output" => "outputs", "key" => key} <- List.wrap(field(settings, "targets")),
          is_binary(key),
          key = String.trim(key),
          key != "",
          do: key

    if known == [], do: [], else: copied |> Enum.reject(&(&1 in known)) |> Enum.uniq()
  end

  def copied_unknown(_settings), do: []

  defp declaration_warnings(settings) do
    assigned = Reads.output_names(source(settings))

    if declared?(settings) do
      declared = names(settings)

      for(
        name <- assigned,
        name not in declared,
        do: "assigns output #{name}, which is not declared"
      ) ++
        for name <- declared,
            name not in assigned,
            do: "declared output #{name} is assigned nowhere"
    else
      if assigned == [],
        do: [],
        else: ["declares no outputs; declare them to list and rename them"]
    end
  end

  @doc """
  The one rename the two warnings point at: `{declared, assigned}` when
  exactly one declared name is assigned nowhere and exactly one assigned
  name is not declared (the script's assignment was renamed alone), nil
  otherwise.
  """
  @spec suggested_rename(map()) :: {String.t(), String.t()} | nil
  def suggested_rename(settings) when is_map(settings) do
    with true <- declared?(settings),
         assigned = Reads.output_names(source(settings)),
         declared = names(settings),
         [new] <- assigned -- declared,
         [old] <- declared -- assigned,
         true <- name?(new) do
      {old, new}
    else
      _other -> nil
    end
  end

  def suggested_rename(_settings), do: nil

  @doc """
  The one entry `later` renames of the list in `before` (two steps'
  settings): `{old, new}` when both declare the same number of entries and
  exactly one place holds another name, both names valid, the new one not
  declared at another place and the old one no longer declared; nil
  otherwise (an entry added or removed, several renamed, a name half
  typed).
  """
  @spec renamed(map(), map()) :: {String.t(), String.t()} | nil
  def renamed(before, later) when is_map(before) and is_map(later) do
    with [_ | _] = old_names <- entry_names(before),
         new_names when length(new_names) == length(old_names) <- entry_names(later),
         [{old, new}] <-
           old_names |> Enum.zip(new_names) |> Enum.reject(fn {a, b} -> a == b end),
         true <- name?(old) and name?(new),
         false <- old in new_names,
         1 <- Enum.count(new_names, &(&1 == new)) do
      {old, new}
    else
      _other -> nil
    end
  end

  def renamed(_before, _later), do: nil

  @doc """
  `settings` with the declared entry named `old` named `new`, when there is
  one and none is named `new` already; as they were otherwise.
  """
  @spec rename(map(), String.t(), String.t()) :: map()
  def rename(settings, old, new) when is_map(settings) do
    names = names(settings)
    key = if Map.has_key?(settings, :outputs), do: :outputs, else: "outputs"

    if old in names and new not in names do
      Map.update!(settings, key, fn list ->
        Enum.map(list, fn
          %{} = entry ->
            if(trim(field(entry, "name")) == old, do: Map.put(entry, "name", new), else: entry)

          other ->
            other
        end)
      end)
    else
      settings
    end
  end

  # Each entry's name, trimmed, in place ("" for none).
  defp entry_names(settings) do
    case list(settings) do
      list when is_list(list) -> Enum.map(list, &(&1 |> field("name") |> trim()))
      _none -> []
    end
  end

  defp entry_errors(%{} = entry) do
    keys = Enum.map(Map.keys(entry), &to_string/1)
    name = entry["name"]
    type = entry["type"] || "text"
    description = entry["description"]

    [
      if(keys -- @keys != [], do: "unknown key(s) #{Enum.join(Enum.sort(keys -- @keys), ", ")}"),
      name_error(name),
      if(type not in @types, do: "the type is text, number, boolean or json"),
      if(not (is_nil(description) or is_binary(description)), do: "the description is text")
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp entry_errors(_other), do: ["a named value is an object with a name"]

  defp name_error(name) when is_binary(name) do
    trimmed = String.trim(name)

    cond do
      trimmed == "" ->
        "the name is empty"

      trimmed in @keywords ->
        "the name #{trimmed} is a Lua keyword, which outputs.#{trimmed} cannot name"

      not Regex.match?(@name, trimmed) ->
        "a name needs a letter or _ first, then letters, digits and _ (at most 64)"

      true ->
        nil
    end
  end

  defp name_error(_name), do: "the name is empty"

  defp label(%{"name" => name}, index) when is_binary(name) and name != "",
    do: "Script outputs: entry #{index} (#{String.trim(name)})"

  defp label(_entry, index), do: "Script outputs: entry #{index}"

  defp list(settings), do: field(settings, "outputs")

  defp source(settings) do
    case field(settings, "source") do
      source when is_binary(source) -> source
      _none -> nil
    end
  end

  defp field(map, key) when is_map(map) do
    case map do
      %{^key => value} -> value
      _other -> Map.get(map, String.to_existing_atom(key))
    end
  end

  defp field(_other, _key), do: nil

  defp trim(text) when is_binary(text), do: String.trim(text)
  defp trim(_other), do: ""
end
