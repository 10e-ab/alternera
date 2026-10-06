defmodule ReactiveProxy.Plugins.Script.Settings do
  @moduledoc """
  Checks a Script step's settings (`init/1`) and words them for the
  pipeline list (`describe/1`).

      %{"direction" => "response", "language" => "lua", "source" => "return string.upper(body)"}

  `direction` is `request` or `response`; `language` is `lua`, the only
  engine today (another can come under the same plugin id), and taken as
  `lua` when absent; `source` is the script, at most 64 KiB. The source is
  parsed, not run, so a syntax error refuses the write with its line. A
  step without a source (absent or blank) is kept and does nothing, as a
  Transform step without actions does. The prepared form is plain data,
  `%{direction, source, hash}` (`source` and `hash` nil without a
  source): no Luerl state, which is built once per hash by `Script.Cache`
  where it runs.
  """

  alias ReactiveProxy.Plugins.Script.Lua

  @directions ~w(request response)
  @languages ~w(lua)
  @keys ~w(direction language source)
  @max_source_bytes 64 * 1024

  @type opts :: %{
          direction: :request | :response,
          source: String.t() | nil,
          hash: String.t() | nil
        }

  @doc "The directions and languages a step can have."
  def directions, do: @directions
  def languages, do: @languages

  @doc "The largest source a step takes, in bytes."
  def max_source_bytes, do: @max_source_bytes

  @spec init(term()) :: {:ok, opts()} | {:error, [String.t()]}
  def init(settings) when is_map(settings) do
    settings = Map.new(settings, fn {k, v} -> {to_string(k), v} end)

    with :ok <- known_keys(settings),
         {:ok, direction} <- direction(settings["direction"]),
         :ok <- language(settings["language"]),
         {:ok, source} <- source(settings["source"]) do
      {:ok, %{direction: direction, source: source, hash: source && hash(source)}}
    else
      {:error, message} -> {:error, [message]}
    end
  end

  def init(_settings), do: {:error, ["Script settings must be an object"]}

  @doc "`Response: Lua, 12 lines`."
  @spec describe(term()) :: String.t()
  def describe(settings) when is_map(settings) do
    settings = Map.new(settings, fn {k, v} -> {to_string(k), v} end)

    direction =
      case settings["direction"] do
        direction when direction in @directions -> String.capitalize(direction)
        _other -> "No direction"
      end

    lines =
      case settings["source"] do
        source when is_binary(source) and source != "" ->
          count = source |> String.trim_trailing() |> String.split("\n") |> length()
          "#{count} line#{if count == 1, do: "", else: "s"}"

        _none ->
          "no source"
      end

    "#{direction}: Lua, #{lines}"
  end

  def describe(_settings), do: "Script: none"

  @doc "The cache key of a source."
  @spec hash(String.t()) :: String.t()
  def hash(source), do: :sha256 |> :crypto.hash(source) |> Base.encode16(case: :lower)

  defp known_keys(settings) do
    case settings |> Map.keys() |> Kernel.--(@keys) do
      [] -> :ok
      unknown -> {:error, "Unknown Script setting(s): #{Enum.join(Enum.sort(unknown), ", ")}"}
    end
  end

  defp direction("request"), do: {:ok, :request}
  defp direction("response"), do: {:ok, :response}
  defp direction(nil), do: {:error, "Script needs a direction: request or response"}

  defp direction(other),
    do: {:error, "Script direction must be request or response, got #{inspect(other)}"}

  defp language(language) when language in @languages, do: :ok
  defp language(nil), do: :ok

  defp language(other),
    do: {:error, ~s(Script language must be "lua", got #{inspect(other)})}

  defp source(source) when is_binary(source) do
    cond do
      String.trim(source) == "" ->
        {:ok, nil}

      byte_size(source) > @max_source_bytes ->
        {:error, "Script source is #{byte_size(source)} bytes; at most #{@max_source_bytes}"}

      not String.valid?(source) ->
        {:error, "Script source is not valid UTF-8"}

      true ->
        case Lua.check(source) do
          :ok -> {:ok, source}
          {:error, message} -> {:error, "Script does not compile: #{message}"}
        end
    end
  end

  defp source(nil), do: {:ok, nil}
  defp source(other), do: {:error, "Script source must be text, got #{inspect(other, limit: 3)}"}
end
