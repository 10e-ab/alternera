defmodule Alternera.Plugins.Configuration.PluginSettings do
  @moduledoc """
  The Configuration step's `plugins` key: per plugin id, values for some of
  that plugin's configurable fields (`Alternera.Plugin.configurable_fields/1`),
  which the runner fills into the plugin's steps that leave them empty
  (`Pipelines.Runner.Fill`).

  A value is checked against its field's schema: the type, an enum's
  `values`, an integer's `range`, and, for a `:template` field or any text
  inside a list or a map, no `${…}`
  (an exchange template would change what the step reads, which the
  pipeline was prepared without). `required` is not checked: a
  Configuration step sets only what it changes. An unknown plugin, an
  unknown key and a field that is not configurable are refused.

  `step_defaults` is a reserved key beside a plugin's fields, the same for
  every plugin, one with no configurable fields included: the `on_error`
  (`"fail"` / `"continue"`) and `timeout_ms` that the editor writes into a
  step of that plugin when one is added to this pipeline
  (`Plugins.Configuration.StepDefaults`). It is edit-time only: `parse/1`
  checks it and leaves it out of the values, so the `plugin_settings`
  directive does not carry it and the runner's fill never sees it;
  `step_defaults/1` reads it.
  """

  alias Alternera.Pipelines.PluginRegistry
  alias Alternera.Pipelines.Step
  alias Alternera.Plugin

  @step_defaults "step_defaults"
  @default_keys ~w(on_error timeout_ms)

  @typedoc "Plugin id to that plugin's step defaults, `on_error` and `timeout_ms`, each optional."
  @type defaults :: %{String.t() => %{String.t() => String.t() | pos_integer()}}

  @doc "The reserved key of a plugin's entry that holds its step defaults."
  @spec step_defaults_key() :: String.t()
  def step_defaults_key, do: @step_defaults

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

          case entry_value(key, Map.get(fields, key), value) do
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

  # The step defaults are checked here and kept out of the values: they
  # are not settings, and the directive must not carry them.
  defp entry_value(@step_defaults, _field, value) do
    case defaults_value(value) do
      {:ok, _defaults} -> :empty
      {:error, why} -> {:error, why}
    end
  end

  defp entry_value(_key, field, value), do: field_value(field, value)

  defp defaults_value(nil), do: {:ok, %{}}

  defp defaults_value(value) when is_map(value) do
    value = Map.new(value, fn {key, item} -> {to_string(key), item} end)

    case Map.keys(value) -- @default_keys do
      [] ->
        errors =
          Enum.flat_map(@default_keys, fn key ->
            case default_error(key, Map.get(value, key)) do
              nil -> []
              why -> [why]
            end
          end)

        if errors == [],
          do:
            {:ok,
             value |> Map.take(@default_keys) |> Map.reject(fn {_k, v} -> v in [nil, ""] end)},
          else: {:error, Enum.join(errors, "; ")}

      unknown ->
        {:error, "holds only on_error and timeout_ms, not #{Enum.join(Enum.sort(unknown), ", ")}"}
    end
  end

  defp defaults_value(_value), do: {:error, "is an object with on_error and timeout_ms"}

  defp default_error(_key, value) when value in [nil, ""], do: nil
  defp default_error("on_error", value), do: Step.policy_error(value)
  defp default_error("timeout_ms", value), do: Step.timeout_error(value)

  @doc """
  The readable step defaults of `plugins` (the raw key, as `parse/1`
  takes it), by plugin id; a plugin whose defaults do not read, or set
  nothing, is left out. An uninstalled plugin's are kept: they are read
  only when a step of it is added, which needs it installed.
  """
  @spec step_defaults(term()) :: defaults()
  def step_defaults(plugins) when is_map(plugins) do
    for {id, values} <- plugins,
        is_map(values),
        raw = Map.get(values, @step_defaults, Map.get(values, :step_defaults)),
        {:ok, defaults} <- [defaults_value(raw)],
        defaults != %{},
        into: %{},
        do: {to_string(id), defaults}
  end

  def step_defaults(_plugins), do: %{}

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
       when (type == :list and is_list(value)) or (type == :map and is_map(value)) or
              type == :json do
    # A list, a map or any JSON value may hold templates in its items
    # (Respond's header values): none may be an exchange template either.
    # The step's own cast checks a JSON value's shape.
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

  @doc """
  One line per plugin, for the step's description: the keys it sets, and
  its step defaults (`defaults`, from `step_defaults/1`).
  """
  @spec describe(t(), defaults()) :: [String.t()]
  def describe(plugins, defaults \\ %{}) do
    ids = (Map.keys(plugins) ++ Map.keys(defaults)) |> Enum.uniq() |> Enum.sort()

    for id <- ids do
      keys = plugins |> Map.get(id, %{}) |> Map.keys() |> Enum.sort() |> Enum.map(&label(id, &1))
      new_steps = defaults |> Map.get(id, %{}) |> describe_defaults()
      "#{id} #{Enum.join(keys ++ new_steps, ", ")}"
    end
  end

  # A setting's name as the UI shows it (`Plugin.field_label/2`).
  defp label(id, key) do
    case PluginRegistry.fetch(id) do
      {:ok, module} -> Plugin.field_label(module, key)
      _none -> key
    end
  end

  defp describe_defaults(defaults) when defaults == %{}, do: []

  defp describe_defaults(defaults) do
    parts =
      for {key, label} <- [{"on_error", "on error"}, {"timeout_ms", "timeout"}],
          value = Map.get(defaults, key),
          value != nil,
          do: if(key == "timeout_ms", do: "#{label} #{value} ms", else: "#{label} #{value}")

    ["new steps " <> Enum.join(parts, " and ")]
  end
end
