defmodule AlterneraProxy.Plugins.Configuration.PluginSettings do
  @moduledoc """
  The Configuration step's `plugins` key: per plugin id, values for some of
  that plugin's configurable fields (`AlterneraProxy.Plugin.configurable_fields/1`),
  which the runner fills into the plugin's steps that leave them empty
  (`Pipelines.Runner.Fill`).

  A value is checked against its field's schema: the type, an enum's
  `values`, an integer's `range`, and, for a `:template` field or any text
  inside a list or a map, no `${…}`
  (an exchange template would change what the step reads, which the
  pipeline was prepared without). `required` is not checked: a
  Configuration step sets only what it changes. An unknown plugin, an
  unknown key and a field that is not configurable are refused.
  """

  alias AlterneraProxy.Pipelines.PluginRegistry
  alias AlterneraProxy.Plugin

  @typedoc "Plugin id to that plugin's values, by key."
  @type t :: %{String.t() => %{String.t() => term()}}

  @doc """
  The readable values of `plugins` and a message for each refused one.
  `nil` and `%{}` give nothing; anything but an object of objects is one
  message.
  """
  @spec parse(term()) :: {t(), [String.t()]}
  def parse(nil), do: {%{}, []}

  def parse(plugins) when is_map(plugins) do
    plugins
    |> Enum.sort_by(fn {id, _values} -> to_string(id) end)
    |> Enum.reduce({%{}, []}, fn {id, values}, {parsed, refused} ->
      case plugin_values(to_string(id), values) do
        {values, messages} when values == %{} -> {parsed, refused ++ messages}
        {values, messages} -> {Map.put(parsed, to_string(id), values), refused ++ messages}
      end
    end)
  end

  def parse(_other), do: {%{}, ["plugins is an object of plugin ids to their settings"]}

  defp plugin_values("configuration", _values),
    do: {%{}, ["plugins: a Configuration step does not set Configuration's own settings"]}

  defp plugin_values(id, values) when is_map(values) do
    case PluginRegistry.fetch(id) do
      {:ok, module} ->
        fields = Map.new(Plugin.configurable_fields(module), &{&1.key, &1})

        values
        |> Enum.sort_by(fn {key, _value} -> to_string(key) end)
        |> Enum.reduce({%{}, []}, fn {key, value}, {kept, refused} ->
          key = to_string(key)

          case field_value(Map.get(fields, key), value) do
            :empty -> {kept, refused}
            {:ok, value} -> {Map.put(kept, key, value), refused}
            {:error, why} -> {kept, refused ++ ["plugins.#{id}.#{key}: #{why}"]}
          end
        end)

      :error ->
        {%{}, ["plugins: no plugin #{id} is installed"]}
    end
  end

  defp plugin_values(id, _values),
    do: {%{}, ["plugins.#{id} is an object of setting names to values"]}

  defp field_value(nil, _value),
    do: {:error, "not a setting a Configuration step may set"}

  defp field_value(field, value) do
    if Plugin.empty_setting?(value), do: :empty, else: typed(field, value)
  end

  defp typed(%{type: :enum, values: values}, value) when is_binary(value) do
    if value in values,
      do: {:ok, value},
      else: {:error, "is one of #{Enum.join(values, ", ")}"}
  end

  defp typed(%{type: :integer} = field, value) when is_integer(value) do
    case Map.get(field, :range) do
      {min, max} when value < min or value > max -> {:error, "is from #{min} to #{max}"}
      _range -> {:ok, value}
    end
  end

  defp typed(%{type: :integer} = field, value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {number, ""} -> typed(field, number)
      _other -> {:error, "is a whole number"}
    end
  end

  defp typed(%{type: :boolean}, value) when is_boolean(value), do: {:ok, value}
  defp typed(%{type: :boolean}, "true"), do: {:ok, true}
  defp typed(%{type: :boolean}, "false"), do: {:ok, false}

  defp typed(%{type: :string} = field, value) when is_binary(value) do
    if Map.get(field, :role) == :template and String.contains?(value, "${"),
      do:
        {:error,
         "holds a ${…} template, which only the step itself may hold; a Configuration " <>
           "value takes text and {{NAME}} references"},
      else: {:ok, value}
  end

  defp typed(%{type: type}, value)
       when (type == :list and is_list(value)) or (type == :map and is_map(value)) do
    # A list or a map may hold templates in its items (Respond's header
    # values): none may be an exchange template either.
    if Enum.any?(texts(value), &String.contains?(&1, "${")),
      do:
        {:error,
         "holds a ${…} template, which only the step itself may hold; a Configuration " <>
           "value takes text and {{NAME}} references"},
      else: {:ok, value}
  end

  defp typed(%{type: type}, _value), do: {:error, "is not a #{type}"}

  @doc """
  The texts of `plugins` that take tenant-variable references, each with
  the kind its field allows and where it is (`[id, key]`). Every text in a
  value counts, the ones inside a list or a map too, so a reference
  anywhere in it is checked at save. Its kind is the one the plugin's own
  `templates/1` gives that text in the field, `:plain` where it lists none
  (a value that may go to the client).
  """
  @spec templates(t()) :: [{String.t(), :plain | :secret, [String.t()]}]
  def templates(plugins) do
    for {id, values} <- plugins,
        {:ok, module} <- [PluginRegistry.fetch(id)],
        {key, value} <- values,
        kinds = Map.new(module.templates(%{key => value})),
        text <- texts(value) do
      {text, Map.get(kinds, text, :plain), [id, key]}
    end
  end

  defp texts(text) when is_binary(text), do: [text]
  defp texts(list) when is_list(list), do: Enum.flat_map(list, &texts/1)
  defp texts(map) when is_map(map), do: map |> Map.values() |> Enum.flat_map(&texts/1)
  defp texts(_other), do: []

  @doc "One line per plugin, for the step's description."
  @spec describe(t()) :: [String.t()]
  def describe(plugins) do
    for {id, values} <- Enum.sort(plugins) do
      "#{id} #{values |> Map.keys() |> Enum.sort() |> Enum.join(", ")}"
    end
  end
end
