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
  Transform step without actions does. `target` (`Plugins.Location`) is
  where the returned value goes, the direction's whole body when absent;
  the direction bounds it (`Location.allowed/3`), and a body target is
  the whole body, never a path in it. The prepared form is
  plain data, `%{direction, source, hash, target, reads}` (`source` and
  `hash` nil without a source; `reads` is `Script.Reads.analyse/1` of the
  source): no Luerl state, which is built once per hash by `Script.Cache`
  where it runs.
  """

  alias ReactiveProxy.Pipelines.Targets
  alias ReactiveProxy.Plugins.Location
  alias ReactiveProxy.Plugins.Script.Lua
  alias ReactiveProxy.Plugins.Script.Reads

  @directions ~w(request response)
  @languages ~w(lua)
  @keys ~w(direction language source target)
  @max_source_bytes 64 * 1024

  @type opts :: %{
          direction: :request | :response,
          source: String.t() | nil,
          hash: String.t() | nil,
          target: Location.t(),
          reads: Reads.t(),
          records: boolean()
        }

  @doc "The directions and languages a step can have."
  def directions, do: @directions
  def languages, do: @languages

  @doc """
  What a Script step produces (`ReactiveProxy.Plugin`'s `outputs/0`): the
  value the script returns, written to its one To row (`"target"`, or a
  one-row `"targets"`, `Pipelines.Targets.single_target/2`).
  """
  @spec outputs() :: [ReactiveProxy.Plugin.output()]
  def outputs do
    [
      %{
        name: "body",
        label: "Result",
        description: "What the script returns, with the content type it sets",
        kind: :body,
        keyed?: false,
        default?: true
      }
    ]
  end

  @doc "The largest source a step takes, in bytes."
  def max_source_bytes, do: @max_source_bytes

  @spec init(term()) :: {:ok, opts()} | {:error, [String.t()]}
  def init(settings) when is_map(settings) do
    settings = Map.new(settings, fn {k, v} -> {to_string(k), v} end)

    with {:ok, settings} <- prefixed(Targets.single_target(settings, outputs()), "Script: "),
         :ok <- known_keys(settings),
         {:ok, direction} <- direction(settings["direction"]),
         :ok <- language(settings["language"]),
         {:ok, source} <- source(settings["source"]),
         {:ok, records} <- records(source),
         {:ok, target} <- target(settings["target"], direction) do
      {:ok,
       %{
         direction: direction,
         source: source,
         hash: source && hash(source),
         target: target,
         reads: if(source, do: Reads.analyse(source), else: %{fields: [], unknown: false}),
         records: records
       }}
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

  defp target(nil, direction), do: {:ok, %{in: own_body(direction), path: nil}}

  defp target(settings, direction) do
    with {:ok, target} <- prefixed(Location.parse(settings), "Script target: "),
         :ok <- whole_body(target),
         :ok <- prefixed(Location.allowed(target, direction, :write), "Script: ") do
      {:ok, target}
    end
  end

  # A script that changes one field of a body decodes and encodes the body
  # itself: a body target is the whole body.
  defp whole_body(%{in: kind, path: [_ | _]}) when kind in [:request_body, :response_body],
    do:
      {:error,
       "Script target: a script writes a whole body; to change one field, decode and encode the body in the script"}

  defp whole_body(_target), do: :ok

  defp prefixed({:error, message}, prefix), do: {:error, prefix <> message}
  defp prefixed(ok, _prefix), do: ok

  @doc "The body of a direction: `:request_body` or `:response_body`."
  @spec own_body(:request | :response) :: :request_body | :response_body
  def own_body(:request), do: :request_body
  def own_body(:response), do: :response_body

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

  # A record script (a top-level `each`, `Reads.each?/1`) is called once per
  # element; a `pipeline.call` in it would run a pipeline per record.
  defp records(nil), do: {:ok, false}

  defp records(source) do
    cond do
      not Reads.each?(source) ->
        {:ok, false}

      Reads.calls_pipeline?(source) ->
        {:error,
         "Script defines each (a record script) and names pipeline.call: a record script cannot call a pipeline for every record"}

      true ->
        {:ok, true}
    end
  end
end
