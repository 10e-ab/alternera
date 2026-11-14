defmodule AlterneraProxy.Plugin.Provisional.Inputs do
  @moduledoc """
  Provisional: moved here from the Call step for plugins that pass inputs on,
  and a change to it needs a changelog line but no new major
  (`docs/USER_PLUGINS_DESIGN.md`). The namespace has nothing to do with the
  context's `:provisional?` key.

  Named inputs a step passes on: to a pipeline it calls (a Call or For each
  step), to a script, to a plugin's own processes. Stored as a list, each
  named, with a `value` template or a `from` location resolved in the
  exchange the step runs in:

      [%{"name" => "item_number", "value" => "${path.id}"},
       %{"name" => "who", "from" => %{"in" => "request_headers", "name" => "X-User"}}]

  A `value` is text. A JSON boolean or number is taken as its text
  (`value_text/1`): a parameter of type boolean or number converts that
  text when the call runs, as it converts any other.

  A row may carry `"omit_empty": true`: a value that resolves or reads as `""`
  is then not passed. Without it an empty text is a value. A `from` location
  that reads nothing is always left out.

  A step parses them in `init/1` (`parse/2`), lists the value templates for
  the save's check (`exchange_templates/1`), and when it runs resolves them
  (`resolve/2`), bounds them (`check_size/2`) and reads the bodies a `from`
  location gave as handles (`read_bodies/1`). Names follow `Plugin.Input.name?/1`.
  """

  require Logger

  alias AlterneraProxy.Plugin.Input
  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Plugin.Template

  @max_inputs 32
  @row_keys ["name", "value", "from", "omit_empty"]

  @typedoc "A parsed input: its name and a template, or a location to read."
  @type input ::
          %{name: String.t(), value: String.t(), omit_empty: boolean()}
          | %{name: String.t(), from: Location.t(), omit_empty: boolean()}

  @doc "The most inputs one step passes."
  @spec max_inputs() :: pos_integer()
  def max_inputs, do: @max_inputs

  @doc """
  Parses a step's stored `inputs` (nil is none): `{:ok, inputs}` or
  `{:error, message}`. A `from` location must be one a step of `direction`
  may read (`Location.allowed/3`).
  """
  @spec parse(term(), :request | :response | :answer) :: {:ok, [input()]} | {:error, String.t()}
  def parse(nil, _direction), do: {:ok, []}

  def parse(inputs, direction) when is_list(inputs) and length(inputs) <= @max_inputs do
    inputs
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {input, index}, {:ok, acc} ->
      case parse_one(input, direction) do
        {:ok, parsed} ->
          if Enum.any?(acc, &(&1.name == parsed.name)),
            do: {:halt, {:error, "input #{index}: #{parsed.name} is passed twice"}},
            else: {:cont, {:ok, [parsed | acc]}}

        {:error, message} ->
          {:halt, {:error, "input #{index}: #{message}"}}
      end
    end)
    |> case do
      {:ok, parsed} -> {:ok, Enum.reverse(parsed)}
      error -> error
    end
  end

  def parse(inputs, _direction) when is_list(inputs),
    do: {:error, "a call passes at most #{@max_inputs} inputs"}

  def parse(_other, _direction), do: {:error, "inputs must be a list"}

  defp parse_one(%{} = input, direction) do
    name = input |> Map.get("name") |> trimmed()

    cond do
      not Input.name?(name) ->
        {:error,
         "an input needs a name: a letter or _ first, then letters, digits and _ (at most 64)"}

      Map.keys(input) -- @row_keys != [] ->
        {:error, "unknown key(s) #{Enum.join(Enum.sort(Map.keys(input) -- @row_keys), ", ")}"}

      Map.has_key?(input, "value") and Map.has_key?(input, "from") ->
        {:error, "#{name} takes a value or a from location, not both"}

      not is_boolean(Map.get(input, "omit_empty", false)) ->
        {:error, "omit_empty of #{name} is true or false"}

      Map.has_key?(input, "value") ->
        parse_value(input, name)

      Map.has_key?(input, "from") ->
        parse_from(input, name, direction)

      true ->
        {:error, "#{name} needs a value or a from location"}
    end
  end

  defp parse_one(_other, _direction), do: {:error, "an input is an object with a name"}

  defp parse_value(input, name) do
    case value_text(Map.get(input, "value")) do
      {:ok, text} ->
        {:ok, %{name: name, value: text, omit_empty: omit_empty?(input)}}

      :error ->
        {:error,
         "the value of #{name} must be text (a template): write a boolean as true or " <>
           "false and a number as 3, which a parameter of that type converts"}
    end
  end

  defp parse_from(input, name, direction) do
    with {:ok, location} <- Location.parse(Map.get(input, "from")),
         :ok <- Location.allowed(location, direction, :read) do
      {:ok, %{name: name, from: location, omit_empty: omit_empty?(input)}}
    else
      {:error, message} -> {:error, "#{name}: #{message}"}
    end
  end

  defp omit_empty?(input), do: Map.get(input, "omit_empty") == true

  @doc """
  A stored `value` as the text it stands for: `{:ok, text}` for a text, and
  for a JSON boolean or number its text (`false` is `"false"`, `3` is
  `"3"`), which the called pipeline converts to its parameter's type as it
  does any text; `:error` for anything else.
  """
  @spec value_text(term()) :: {:ok, String.t()} | :error
  def value_text(value) when is_binary(value), do: {:ok, value}
  def value_text(value) when is_boolean(value), do: {:ok, Atom.to_string(value)}
  def value_text(value) when is_integer(value), do: {:ok, Integer.to_string(value)}
  def value_text(value) when is_float(value), do: {:ok, Jason.encode!(value)}
  def value_text(_value), do: :error

  defp trimmed(text) when is_binary(text), do: String.trim(text)
  defp trimmed(other), do: other

  @doc """
  The value templates of stored `inputs`, labelled as a refusal of the row is
  (`input N`), for the plugin's `exchange_templates/1`.
  """
  @spec exchange_templates(term()) :: [{String.t(), String.t()}]
  def exchange_templates(inputs) do
    for {%{"value" => value}, index} <- Enum.with_index(List.wrap(inputs), 1),
        is_binary(value),
        do: {"input #{index}", value}
  end

  @doc """
  The inputs resolved against `view`: `{:ok, %{name => value}}`, a missing
  `from` left out, and an empty value left out of a row marked `omit_empty`,
  or `{:error, message}` when a location cannot be read. A body a `from`
  location reads may come as a handle (`Plugin.Body`). A template that does not
  resolve raises `Plugin.UnresolvedVariableError`, as a step's own templates do.
  """
  @spec resolve([input()], Location.view()) :: {:ok, map()} | {:error, String.t()}
  def resolve(inputs, view) do
    Enum.reduce_while(inputs, {:ok, %{}}, fn
      %{name: name, value: template} = input, {:ok, acc} ->
        {:cont, {:ok, put_input(acc, input, name, Template.resolve(template, view))}}

      %{name: name, from: location} = input, {:ok, acc} ->
        case Location.read(location, view) do
          {:ok, value} -> {:cont, {:ok, put_input(acc, input, name, value)}}
          :missing -> {:cont, {:ok, acc}}
          {:error, reason} -> {:halt, {:error, "input #{name}: #{reason}"}}
        end
    end)
  end

  defp put_input(acc, %{omit_empty: true}, _name, value) when value in ["", {:inline, ""}],
    do: acc

  defp put_input(acc, _input, name, value), do: Map.put(acc, name, value)

  @doc """
  `:ok` when every resolved input holds at most `max_bytes` (a string by its
  bytes, a body handle by its length, any other value as JSON, as a variable
  is measured), else `{:error, message}` naming the first that holds more: a
  `from` location can read a whole body.
  """
  @spec check_size(map(), pos_integer()) :: :ok | {:error, String.t()}
  def check_size(inputs, max_bytes) do
    Enum.find_value(inputs, :ok, fn {name, value} ->
      bytes = size(value)

      if bytes > max_bytes,
        do: {:error, "input #{name} would hold #{bytes} bytes, over #{max_bytes}"}
    end)
  end

  defp size(value) when is_binary(value), do: byte_size(value)
  defp size({:inline, body}) when is_binary(body), do: byte_size(body)
  defp size({:file, _path, bytes}) when is_integer(bytes), do: bytes

  defp size(value) do
    case Jason.encode(value) do
      {:ok, json} -> byte_size(json)
      {:error, _reason} -> value |> :erlang.term_to_binary() |> byte_size()
    end
  end

  @doc """
  The inputs with every body handle a `from` location gave read into its
  bytes: `{:ok, inputs}`, or `{:error, message}` when a body in a file cannot
  be read (logged). Run after `check_size/2`, which bounds what is read.
  """
  @spec read_bodies(map()) :: {:ok, map()} | {:error, String.t()}
  def read_bodies(inputs) do
    Enum.reduce_while(inputs, {:ok, %{}}, fn
      {name, {:inline, body}}, {:ok, acc} when is_binary(body) ->
        {:cont, {:ok, Map.put(acc, name, body)}}

      {name, {:file, path, _bytes}}, {:ok, acc} ->
        case File.read(path) do
          {:ok, body} ->
            {:cont, {:ok, Map.put(acc, name, body)}}

          {:error, reason} ->
            Logger.error("Reading input #{name} from #{path} failed: #{inspect(reason)}")
            {:halt, {:error, "input #{name}: the body could not be read"}}
        end

      {name, value}, {:ok, acc} ->
        {:cont, {:ok, Map.put(acc, name, value)}}
    end)
  end
end
