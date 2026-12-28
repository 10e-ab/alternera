defmodule Alternera.Plugins.Request.Retry do
  @moduledoc """
  A Request step's `retry`: its settings read once (`parse/1`) and whether an
  attempt's outcome gets another attempt (`again?/2`).

  `on` lists the outcomes: an error's type (`connection`, `timeout`,
  `unavailable`, `tls`) or statuses (`5xx`, `409`, `500-504`). An error's
  type is judged by `on` alone.

  `when` narrows the statuses to the answers whose JSON body holds one of
  `values` at `path`: the value there as text (a number and a boolean as
  JSON writes them), compared by `operator` (`equals`, `contains`, `regex`;
  case counts, spaces around one of `values` do not). A path that leads
  nowhere, or to null, an object or a list, is an answer without the value:
  no retry.

  The body read is the one the error keeps (`error.response`), cut at its
  cap, decoded here when it is gzip or deflate; what the step gives as its
  output is untouched. A body the condition cannot be tried on (cut at the
  cap, in another coding, not JSON), a pattern on a value over 4 KB or one
  that runs past its limit is no retry, and logged without the body:
  re-sending a call for a reason nobody could read is the one outcome a
  condition is there to prevent.
  """

  require Logger

  alias Alternera.Plugin.JsonPath
  alias Alternera.Plugin.Provisional.Cache
  alias Alternera.Plugin.SettingError
  alias Alternera.Plugins.Request.ContentCoding
  alias Alternera.Plugins.Request.Statuses

  @errors ~w(connection timeout unavailable tls)
  @operators ~w(equals contains regex)

  @max_values 20

  # What the proxy holds every pattern a user writes to. The limit is per
  # place a match may start, so the text a pattern runs on is held too: the
  # called service writes it, and a step's timeout does not stop a match.
  @match_limit 100_000
  @pattern_text_bytes 4_096

  # The most a gzip or deflate body may decode to for the condition: what an
  # error keeps of a body at most (`Plugin.Error.max_body_bytes/1`).
  @decoded_cap 1_048_576

  @type condition :: %{
          path: String.t(),
          segments: JsonPath.segments(),
          operator: String.t(),
          values: [String.t(), ...]
        }

  @type t :: %{
          max_attempts: pos_integer(),
          delay_ms: non_neg_integer(),
          backoff: String.t(),
          on: [String.t()],
          statuses: [Range.t()],
          condition: condition() | nil,
          attempt_timeout_ms: pos_integer() | nil
        }

  @doc "The operators a condition takes."
  @spec operators() :: [String.t()]
  def operators, do: @operators

  @doc """
  The cast `retry` setting ready to run; nil is one attempt. `on` keeps the
  outcomes as text, `statuses` those of them that are statuses. `skipped` is
  what a lenient load leaves out (`Settings.t/0`): the SDK takes rows out of
  a `:list` only, and `on` is `:json`.
  """
  @spec parse(map() | nil, [SettingError.path()]) :: {:ok, t()} | {:error, SettingError.t()}
  def parse(retry, skipped \\ [])

  def parse(nil, _skipped) do
    {:ok,
     %{
       max_attempts: 1,
       delay_ms: 0,
       backoff: "none",
       on: [],
       statuses: [],
       condition: nil,
       attempt_timeout_ms: nil
     }}
  end

  def parse(retry, skipped) do
    with {:ok, on} <- outcomes(retry["on"], skipped),
         {:ok, statuses} <- statuses(on),
         {:ok, condition} <- condition(retry["when"], statuses) do
      {:ok,
       %{
         max_attempts: retry["max_attempts"],
         delay_ms: retry["delay_ms"],
         backoff: retry["backoff"],
         on: Enum.map(on, fn {outcome, _index} -> to_string(outcome) end),
         statuses: statuses,
         condition: condition,
         attempt_timeout_ms: retry["attempt_timeout_ms"]
       }}
    end
  end

  defp outcomes(on, skipped) when is_list(on) do
    {:ok,
     on
     |> Enum.with_index()
     |> Enum.reject(fn {_outcome, index} -> ["retry", "on", index] in skipped end)}
  end

  defp outcomes(_on, _skipped), do: refused(["on"], "retry.on must be a list")

  # A refused entry is keyed by its place, so loading a stored step skips it
  # alone (`Plugin.Settings`, "Lenient loading").
  defp statuses(on) do
    Enum.reduce_while(on, {:ok, []}, fn {outcome, index}, {:ok, ranges} ->
      case {outcome in @errors, Statuses.range(outcome)} do
        {true, _range} ->
          {:cont, {:ok, ranges}}

        {false, {:ok, range}} ->
          {:cont, {:ok, ranges ++ [range]}}

        {false, :error} ->
          {:halt,
           refused(
             ["on", index],
             "retry on lists outcomes of #{Enum.join(@errors, ", ")} and statuses " <>
               "(5xx, 409 or 500-504); #{inspect(outcome)} is neither"
           )}
      end
    end)
  end

  defp condition(nil, _statuses), do: {:ok, nil}

  defp condition(_condition, []) do
    refused(
      ["when"],
      "retry.when reads the body of an answer, so retry.on needs a status (4xx, 5xx or 409)"
    )
  end

  defp condition(%{"path" => path, "operator" => operator, "values" => values}, _statuses) do
    with :ok <- path(path),
         {:ok, values} <- values(values),
         :ok <- patterns(operator, values) do
      {:ok, %{path: path, segments: JsonPath.segments(path), operator: operator, values: values}}
    end
  end

  defp path(path) do
    cond do
      JsonPath.segments(path) == [] ->
        refused(["when", "path"], "retry.when.path is the JSON path to a value ($.error.code)")

      # Read as part of a name, it would match nothing and say nothing.
      path =~ ~r/\[\d+\]/ ->
        refused(
          ["when", "path"],
          "retry.when.path writes a place in a list with a dot: " <>
            String.replace(path, ~r/\[(\d+)\]/, ".\\1")
        )

      true ->
        :ok
    end
  end

  # A code may be a number in YAML; it is compared as the text JSON writes.
  # The editor holds one a line, so a line break would split a value there.
  defp values(values) when is_list(values) and length(values) in 1..@max_values do
    texts =
      for value <- values, is_binary(value) or is_number(value) or is_boolean(value) do
        value |> as_text() |> String.trim()
      end

    if length(texts) == length(values) and not Enum.any?(texts, &(&1 == "" or &1 =~ ~r/[\r\n]/)),
      do: {:ok, texts},
      else: values(nil)
  end

  defp values(_other) do
    refused(
      ["when", "values"],
      "retry.when.values is a list of 1 to #{@max_values} texts, none of them empty or " <>
        "with a line break"
    )
  end

  defp patterns("regex", patterns) do
    Enum.find_value(patterns, :ok, fn pattern ->
      case Regex.compile(pattern) do
        {:ok, _regex} ->
          nil

        {:error, {reason, at}} ->
          refused(
            ["when", "values"],
            "retry.when.values: #{inspect(pattern)} is not a regular expression " <>
              "(#{reason} at #{at})"
          )
      end
    end)
  end

  defp patterns(_operator, _values), do: :ok

  defp refused(at, message), do: {:error, SettingError.new(["retry" | at], message)}

  @doc """
  Whether an attempt that ended in `result` is made again, attempts left or
  not. `result` is the step's own: a failed status carries its response,
  the body its error keeps under `:error_body`.
  """
  @spec again?(tuple(), t()) :: boolean()
  def again?({:ok, _response}, _retry), do: false

  def again?({:error, "http_status", _message, status, response}, retry) do
    Enum.any?(retry.statuses, &(status in &1)) and
      says?(retry.condition, status, response)
  end

  def again?({:error, type, _message, _status}, retry), do: type in retry.on

  defp says?(nil, _status, _response), do: true

  defp says?(condition, status, response) do
    with {:ok, body} <- body(response),
         {:ok, json} <- json(body),
         {:ok, text} <- text(json, condition.segments),
         {:ok, matches?} <- matches?(text, condition) do
      matches?
    else
      :none ->
        false

      {:error, reason} ->
        Logger.warning(
          "Request step does not retry the answer #{status} (exchange " <>
            "#{inspect(Map.get(response, :exchange_id))}): its retry condition on " <>
            "#{condition.path} could not be tried, #{reason}"
        )

        false
    end
  end

  defp body(%{error_body: {_bytes, true}}), do: {:error, "the body is too large to read whole"}

  defp body(%{error_body: {bytes, false}, headers: headers}) do
    case ContentCoding.decode(%{headers: headers, body: bytes}, @decoded_cap) do
      {:ok, %{body: body}} -> {:ok, body}
      {:error, _type, message} -> {:error, message}
    end
  end

  # A redirect the step refused to follow keeps no error body.
  defp body(%{body: {:inline, bytes}} = response), do: body(%{response | body: bytes})

  defp body(%{body: bytes} = response) when is_binary(bytes),
    do: body(Map.put(response, :error_body, {bytes, byte_size(bytes) > @decoded_cap}))

  defp body(_response), do: {:error, "the body could not be read"}

  defp json(body) do
    case JsonPath.decode(body) do
      {:ok, json} -> {:ok, json}
      {:error, _reason} -> {:error, "the body is not JSON"}
    end
  end

  defp text(json, segments) do
    case JsonPath.fetch(json, segments) do
      {:ok, value} when is_binary(value) or is_number(value) or is_boolean(value) ->
        {:ok, as_text(value)}

      _nowhere ->
        :none
    end
  end

  defp as_text(value) when is_binary(value), do: value
  defp as_text(value), do: JsonPath.scalar_text(value)

  defp matches?(text, %{operator: "equals", values: values}), do: {:ok, text in values}

  defp matches?(text, %{operator: "contains", values: values}),
    do: {:ok, String.contains?(text, values)}

  defp matches?(text, %{operator: "regex"}) when byte_size(text) > @pattern_text_bytes,
    do: {:error, "the value is over #{@pattern_text_bytes} bytes, too long for a pattern"}

  defp matches?(text, %{operator: "regex", values: patterns}) do
    Enum.reduce_while(patterns, {:ok, false}, fn pattern, _none ->
      case run(pattern, text) do
        :match -> {:halt, {:ok, true}}
        :nomatch -> {:cont, {:ok, false}}
        {:error, reason} -> {:halt, {:error, "its pattern failed: #{inspect(reason)}"}}
      end
    end)
  end

  # Kept compiled by its text, which comes from a saved step.
  defp run(pattern, text) do
    with {:ok, regex} <-
           Cache.fetch("request", {:regex, pattern}, fn -> Regex.compile(pattern) end) do
      :re.run(text, regex.re_pattern, [
        :report_errors,
        {:capture, :none},
        {:match_limit, @match_limit}
      ])
    end
  end
end
