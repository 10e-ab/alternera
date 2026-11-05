defmodule AlterneraProxy.Pipelines.ContextDeclarations do
  @moduledoc """
  The context a pipeline declares (spec 063 FR-020, D15): what it
  establishes for itself, the pipelines inside it and the pipelines they
  call, stored on the pipeline's `context` attribute, in order:

      [%{"name" => "request_id", "type" => "text",
         "description" => "X-Correlation-ID, else the proxy's request id"}]

  A name follows the input name rule (`Pipelines.CallInputs.name?/1`) and
  is declared once; `type` is `text` (the default), `number`, `boolean` or
  `json`, the types of a parameter (`Pipelines.Declarations`). There is no
  `required` and no `default` (D18): a value the owner did not write reads
  as missing. At most 32 names.

  Only the declaring pipeline writes a name, once, from a Before step on
  the request head (`Plugin.Location`'s `:context` place, the save checks
  in `Changes.ValidateDeclarations`); a write converts the value to the
  declared type (`convert/2`).
  """

  alias AlterneraProxy.Pipelines.CallInputs
  alias AlterneraProxy.Pipelines.Declarations
  alias AlterneraProxy.Pipelines.Refs.Ref

  @max 32
  @keys ~w(name type description)

  @typedoc "A stored context entry (string keys), as `normalize/1` leaves it."
  @type entry :: %{required(String.t()) => String.t()}

  @doc "The most names a pipeline declares as context."
  @spec max() :: pos_integer()
  def max, do: @max

  @doc """
  What is wrong with a stored declaration (nil or a list), one message per
  problem, `"context <n> (<name>): …"`; `[]` when it is valid.
  """
  @spec errors(term()) :: [String.t()]
  def errors(nil), do: []

  def errors(list) when is_list(list) and length(list) > @max,
    do: ["a pipeline declares at most #{@max} context names"]

  def errors(list) when is_list(list) do
    {errors, _seen} =
      list
      |> Enum.with_index(1)
      |> Enum.reduce({[], MapSet.new()}, fn {entry, index}, {errors, seen} ->
        case entry_errors(entry) do
          [] ->
            name = entry |> get("name") |> String.trim()

            if MapSet.member?(seen, name),
              do: {["context #{index} (#{name}): declared twice" | errors], seen},
              else: {errors, MapSet.put(seen, name)}

          problems ->
            label = label(entry, index)
            {Enum.reverse(Enum.map(problems, &"#{label}: #{&1}")) ++ errors, seen}
        end
      end)

    Enum.reverse(errors)
  end

  def errors(_other), do: ["context must be a list"]

  defp label(%{} = entry, index) do
    case get(entry, "name") do
      name when is_binary(name) -> "context #{index} (#{String.trim(name)})"
      _none -> "context #{index}"
    end
  end

  defp label(_entry, index), do: "context #{index}"

  defp entry_errors(%{} = entry) do
    keys = Enum.map(Map.keys(entry), &to_string/1)
    name = get(entry, "name")
    type = get(entry, "type") || "text"
    description = get(entry, "description")

    [
      if(not (is_binary(name) and CallInputs.name?(String.trim(name))),
        do: "a name needs a letter or _ first, then letters, digits and _ (at most 64)"
      ),
      if(keys -- @keys != [],
        do: "unknown key(s) #{Enum.join(Enum.sort(keys -- @keys), ", ")}"
      ),
      if(type not in Declarations.types(), do: "the type is text, number, boolean or json"),
      if(not (is_nil(description) or is_binary(description)),
        do: "the description is text"
      )
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp entry_errors(_other), do: ["a context entry is an object with a name"]

  @doc """
  The declaration as it is stored: string keys, names trimmed, `type` and
  `description` explicit. Run on a valid list (`errors/1`).
  """
  @spec normalize(list() | nil) :: [entry()]
  def normalize(nil), do: []

  def normalize(list) when is_list(list) do
    Enum.map(list, fn entry ->
      %{
        "name" => entry |> get("name") |> String.trim(),
        "type" => get(entry, "type") || "text",
        "description" => get(entry, "description") || ""
      }
    end)
  end

  @doc """
  The places `pipeline` (a map holding `context`) declares a context name
  (`Pipelines.Refs.Ref`, kind `:context`, form `:declaration`), in order:
  `path` leads to the entry.
  """
  @spec sites(map()) :: [Ref.t()]
  def sites(pipeline) when is_map(pipeline) do
    key = if Map.has_key?(pipeline, "context"), do: "context", else: :context

    case Map.get(pipeline, key) do
      list when is_list(list) ->
        for {entry, index} <- Enum.with_index(list),
            is_map(entry),
            name = trim(get(entry, "name")),
            is_binary(name),
            do: %Ref{
              kind: :context,
              name: name,
              path: [key, index],
              form: :declaration,
              role: :declare
            }

      _none ->
        []
    end
  end

  @doc "The declared names, in order."
  @spec names(list() | nil) :: [String.t()]
  def names(list) when is_list(list), do: Enum.map(list, &(get(&1, "name") |> trim()))
  def names(_none), do: []

  @doc "The type `name` is declared with, or nil when it is not declared."
  @spec type_of(list() | nil, String.t()) :: String.t() | nil
  def type_of(list, name) when is_list(list) do
    Enum.find_value(list, fn entry ->
      if trim(get(entry, "name")) == name, do: get(entry, "type") || "text"
    end)
  end

  def type_of(_none, _name), do: nil

  @doc "`value` as `type`, as a parameter's value is (`Declarations.convert/2`)."
  @spec convert(term(), String.t()) :: {:ok, term()} | :error
  defdelegate convert(value, type), to: Declarations

  # A stored entry has string keys, one built in code may have atoms.
  defp get(%{} = entry, key) do
    case Map.fetch(entry, key) do
      {:ok, value} -> value
      :error -> Map.get(entry, String.to_existing_atom(key))
    end
  end

  defp get(_entry, _key), do: nil

  defp trim(name) when is_binary(name), do: String.trim(name)
  defp trim(other), do: other
end
