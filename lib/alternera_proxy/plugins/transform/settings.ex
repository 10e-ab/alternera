defmodule AlterneraProxy.Plugins.Transform.Settings do
  @moduledoc """
  The settings shape the Rewrite and Transform plugins share: a required
  direction and one list, named by the plugin.

      %{"direction" => "request", "rewrites" => [...]}          # Rewrite
      %{"direction" => "response", "actions" => [...]}          # Transform

  `direction` (`"request"` or `"response"`) is required: it picks the
  message the step works on, and so the one phase it runs in. The list is
  optional and applied in order. What an entry looks like is the plugin's:
  a rewrite names its `type`, a Transform action is a body action without
  one.

  `init/3` checks that each entry is an object and hands it to the
  plugin's check. A message names the direction and the entry by its noun
  and 1-based position (`request rewrite 2: …`, `response action
  1: …`); `Pipelines.Changes.ValidateSteps` puts the step's position in
  front of it.
  """

  @directions ~w(request response)

  @typedoc """
  How a plugin names its settings: its display `name` (in messages), the
  list's `key` (`:rewrites`, `:actions`; the stored key is its
  string) and the `noun` for one entry.
  """
  @type shape :: %{name: String.t(), key: atom(), noun: String.t()}

  @typedoc """
  The prepared settings: `direction` and the list under the shape's `key`.
  Plain data, embedded by the compiler.
  """
  @type opts :: %{required(:direction) => :request | :response, required(atom()) => [map()]}

  @typedoc """
  The plugin's check of one entry (an object) on a direction: nil when it
  takes the entry, otherwise why not.
  """
  @type check :: (map(), String.t() -> String.t() | nil)

  @doc """
  Prepares a step's settings in the plugin's `shape`. Returns `{:ok, opts}`
  or `{:error, [message]}`.
  """
  @spec init(term(), shape(), check()) :: {:ok, opts()} | {:error, [String.t()]}
  def init(settings, %{name: name, key: key} = shape, check) when is_map(settings) do
    unknown =
      settings
      |> Map.keys()
      |> Enum.map(&to_string/1)
      |> Kernel.--(["direction", Atom.to_string(key)])

    raw = value(settings, "direction", :direction)

    with :ok <- known_keys(unknown, name),
         {:ok, direction} <- direction(raw, name),
         list = list(settings, key),
         :ok <- validate(list, direction, shape, check) do
      {:ok,
       %{:direction => direction_atom(direction), :answer? => raw == "answer", key => list || []}}
    else
      {:error, message} -> {:error, [message]}
    end
  end

  def init(_settings, %{name: name}, _check), do: {:error, ["#{name} settings must be an object"]}

  @doc """
  Prepares a stored step's settings leniently (`AlterneraProxy.Plugin`'s
  `load/1`): an unknown key and an entry the plugin's check refuses are
  skipped, each named in `skipped` with the message `init/3` would refuse
  it with, and the rest is prepared as `init/3` prepares it. Settings
  without a usable direction, a list that is not a list, or a list whose
  every entry is skipped are refused: nothing of the step could apply.
  """
  @spec load(term(), shape(), check()) ::
          {:ok, opts(), [String.t()]} | {:error, [String.t()]}
  def load(settings, %{name: name, key: key, noun: noun} = shape, check)
      when is_map(settings) do
    unknown =
      settings
      |> Map.keys()
      |> Enum.map(&to_string/1)
      |> Kernel.--(["direction", Atom.to_string(key)])

    unknown_skipped =
      case known_keys(unknown, name) do
        :ok -> []
        {:error, message} -> [message]
      end

    raw = value(settings, "direction", :direction)

    with {:ok, direction} <- direction(raw, name),
         {:ok, kept, skipped} <- load_list(list(settings, key), direction, shape, check) do
      {:ok, %{:direction => direction_atom(direction), :answer? => raw == "answer", key => kept},
       unknown_skipped ++ skipped}
    else
      {:error, messages} when is_list(messages) -> {:error, messages}
      {:error, message} -> {:error, [message]}
      {:none_usable, skipped} -> {:error, unknown_skipped ++ none_usable(skipped, noun)}
    end
  end

  def load(_settings, %{name: name}, _check), do: {:error, ["#{name} settings must be an object"]}

  defp load_list(nil, _direction, _shape, _check), do: {:ok, [], []}

  defp load_list(list, direction, %{noun: noun}, check) when is_list(list) do
    {kept, skipped} =
      list
      |> Enum.with_index(1)
      |> Enum.reduce({[], []}, fn {entry, position}, {kept, skipped} ->
        case problem(entry, direction, check) do
          nil -> {[entry | kept], skipped}
          problem -> {kept, ["#{direction} #{noun} #{position}: #{problem}" | skipped]}
        end
      end)

    case {Enum.reverse(kept), Enum.reverse(skipped)} do
      {[], [_ | _] = skipped} -> {:none_usable, skipped}
      {kept, skipped} -> {:ok, kept, skipped}
    end
  end

  defp load_list(_other, direction, %{noun: noun}, _check),
    do: {:error, ["#{direction} #{noun}s must be a list"]}

  defp none_usable(skipped, noun), do: skipped ++ ["no #{noun} is usable"]

  @doc "The directions a step can have."
  @spec directions() :: [String.t()]
  def directions, do: @directions

  @doc "The `direction` key, for a plugin's `settings_schema/0`."
  @spec direction_field() :: AlterneraProxy.Plugin.schema_field()
  def direction_field do
    %{
      key: "direction",
      type: :enum,
      required: true,
      values: @directions,
      description: "The message the step changes, and so the one phase it runs in."
    }
  end

  @doc ~s{"<Name> (<direction>): N <noun>(s)", or "<Name> (<direction>): none".}
  @spec describe(term(), shape()) :: String.t()
  def describe(settings, %{name: name, key: key, noun: noun}) when is_map(settings) do
    direction =
      case value(settings, "direction", :direction) do
        direction when direction in @directions -> direction
        _other -> "no direction"
      end

    count =
      case list(settings, key) do
        [_ | _] = list -> "#{length(list)} #{noun}#{if length(list) == 1, do: "", else: "s"}"
        _none -> "none"
      end

    "#{name} (#{direction}): #{count}"
  end

  def describe(_settings, %{name: name}), do: "#{name}: none"

  defp list(settings, key), do: value(settings, Atom.to_string(key), key)

  defp known_keys([], _name), do: :ok

  defp known_keys(unknown, name),
    do: {:error, "Unknown #{name} setting(s): #{Enum.join(unknown, ", ")}"}

  defp direction(direction, _name) when direction in @directions, do: {:ok, direction}

  # An Implementation of own steps (`Pipelines.Runner`): a
  # request step whose writes may reach the response its flow makes.
  defp direction("answer", _name), do: {:ok, "request"}

  defp direction(nil, name),
    do: {:error, "#{name} needs a direction: request or response"}

  defp direction(other, name),
    do: {:error, "#{name} direction must be request or response, got #{inspect(other)}"}

  defp direction_atom("request"), do: :request
  defp direction_atom("response"), do: :response

  defp validate(nil, _direction, _shape, _check), do: :ok

  defp validate(list, direction, %{noun: noun}, check) when is_list(list) do
    list
    |> Enum.with_index(1)
    |> Enum.reduce_while(:ok, fn {entry, position}, :ok ->
      case problem(entry, direction, check) do
        nil -> {:cont, :ok}
        problem -> {:halt, {:error, "#{direction} #{noun} #{position}: #{problem}"}}
      end
    end)
  end

  defp validate(_other, direction, %{noun: noun}, _check),
    do: {:error, "#{direction} #{noun}s must be a list"}

  defp problem(entry, direction, check) when is_map(entry), do: check.(entry, direction)
  defp problem(entry, _direction, _check), do: "expected an object, got #{inspect(entry)}"

  # Settings and entries arrive with string keys from the editor and the
  # API and with atom keys from code.
  @doc false
  def value(map, key, atom_key) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, atom_key)
    end
  end

  @doc "The errors of a changeset as one line (`field message, …`)."
  @spec format_changeset_errors(Ecto.Changeset.t()) :: String.t()
  def format_changeset_errors(changeset) do
    Enum.map_join(changeset.errors, ", ", fn {field, {message, _}} -> "#{field} #{message}" end)
  end
end
