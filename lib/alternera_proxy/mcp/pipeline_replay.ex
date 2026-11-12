defmodule AlterneraProxy.Mcp.PipelineReplay do
  @moduledoc """
  A changed pipeline run as it is and as the change leaves it on the
  exchanges it last ran on (`check_pipeline_changes` with `replay`), to
  show which of them the change would answer differently.

  The exchanges are the newest the pipeline matched (its executions,
  `PipelineExecution` `:by_pipeline`, within the tenant's default traffic
  window), one per exchange. Each is previewed twice through
  `Pipelines.ApiActions.preview/3`, as the editor's preview runs it: the
  stored pipeline, then the stored one with the change's fields in place.
  Nothing is sent, recorded or written, and the steps' outbound calls
  answer with their saved outputs as in any preview.

  Only what differs is reported, and by name: the final status, whether
  the pipeline matched, the request's method and URL, header names whose
  value or presence differs, whether a body differs, and each step whose
  outcome differs. No recorded value is shown (a value both sides mask the
  same way reads as unchanged). An exchange whose preview fails, or that
  is no longer stored, is counted as skipped.

  Each pipeline replays on its own: a changed pipeline it calls runs as
  stored, so a callee's change shows in the callee's own replay.
  """

  require Ash.Query
  require Logger

  alias AlterneraProxy.Mcp.ErrorLog
  alias AlterneraProxy.Pipelines.ApiActions
  alias AlterneraProxy.Pipelines.PipelineExecution

  @max 20
  @doc "The most exchanges one pipeline replays on."
  @spec max() :: pos_integer()
  def max, do: @max

  @doc """
  `stored` replayed as it is and with `given` (its fields as the change
  leaves them, atom keys) on its newest `count` exchanges:
  `%{pipeline, replayed, same, differ: [%{exchange_id, differences}],
  skipped}`.
  """
  @spec compare(struct(), map(), pos_integer(), map()) :: map()
  def compare(stored, given, count, context) do
    count = count |> max(1) |> min(@max)
    ids = exchange_ids(stored, count, context)
    given = ApiActions.given_fields(given)

    results = Enum.map(ids, &replay_one(stored, given, &1, context))
    differ = for {:differ, row} <- results, do: row

    %{
      pipeline: stored.name,
      replayed: Enum.count(results, &(elem(&1, 0) != :skipped)),
      same: Enum.count(results, &(elem(&1, 0) == :same)),
      differ: differ
    }
    |> put_skipped(for {:skipped, row} <- results, do: row)
    |> put_none(ids)
  end

  defp put_skipped(map, []), do: map
  defp put_skipped(map, skipped), do: Map.put(map, :skipped, skipped)

  defp put_none(map, []),
    do: Map.put(map, :note, "No recorded exchange in the traffic window ran this pipeline")

  defp put_none(map, _ids), do: map

  @doc """
  The ids of the newest `count` exchanges `stored` matched, newest first,
  read as the context's actor in the tenant's default traffic window; for
  a private pipeline, which no request matches, those a step called it on.
  """
  @spec exchange_ids(map(), pos_integer(), map()) :: [String.t()]
  def exchange_ids(stored, count, context) do
    called? = Map.get(stored, :private) == true

    PipelineExecution
    |> Ash.Query.for_read(:by_pipeline, %{pipeline_id: stored.id})
    # Matched, not called (`PipelineExecution.called?/1`): a replay runs the
    # request through the pipeline as a match. A private pipeline's are its
    # calls, which its preview and its tests run as calls.
    |> Ash.Query.filter(
      conditions_matched == true and not is_nil(exchange_id) and called == ^called?
    )
    |> Ash.Query.select([:id, :exchange_id])
    |> Ash.Query.limit(count * 4)
    |> Ash.read(actor: Map.get(context, :actor), tenant: context.tenant)
    |> case do
      {:ok, executions} ->
        executions
        |> Enum.map(&to_string(&1.exchange_id))
        |> Enum.uniq()
        |> Enum.take(count)

      {:error, error} ->
        ErrorLog.log("read the executions of pipeline #{stored.id} to replay", error)
        []
    end
  end

  defp replay_one(stored, given, exchange_id, context) do
    base = %{pipeline_id: to_string(stored.id), exchange_id: exchange_id}

    with {:ok, before} <- ApiActions.preview(base, context),
         {:ok, later} <- ApiActions.preview(Map.merge(base, given), context) do
      case differences(before, later) do
        [] -> {:same, exchange_id}
        found -> {:differ, %{exchange_id: exchange_id, differences: found}}
      end
    else
      {:error, error} ->
        Logger.warning(
          "Pipeline #{stored.id}: replaying exchange #{exchange_id} failed: #{inspect(error)}"
        )

        {:skipped, %{exchange_id: exchange_id, reason: reason(error)}}
    end
  end

  defp reason(message) when is_binary(message), do: message
  defp reason(%Ash.Error.Invalid{}), do: "the exchange could not be read"
  defp reason(error) when is_exception(error), do: "the exchange is not stored or not readable"
  defp reason(_error), do: "the preview failed"

  @doc false
  @spec differences(map(), map()) :: [String.t()]
  def differences(before, later) do
    Enum.concat([
      status(before, later),
      matched(before, later),
      request_line(before, later),
      headers("request", get_in(before, [:request, :after]), get_in(later, [:request, :after])),
      headers("response", response_after(before), response_after(later)),
      bodies(before, later),
      outcomes(before, later)
    ])
  end

  defp status(before, later) do
    {old, new} = {final(before), final(later)}

    if old == new,
      do: [],
      else: ["status #{show(old)} → #{show(new)}"]
  end

  defp final(result) do
    final = Map.get(result, :final) || %{}
    {Map.get(final, :status), get_in(final, [:error, :type])}
  end

  defp show({status, nil}), do: inspect(status)
  defp show({status, type}), do: "#{inspect(status)} (#{type})"

  defp matched(before, later) do
    {old, new} = {get_in(before, [:match, :matched?]), get_in(later, [:match, :matched?])}
    if old == new, do: [], else: ["matched #{old} → #{new}"]
  end

  defp request_line(before, later) do
    {old, new} =
      {get_in(before, [:request, :after]) || %{}, get_in(later, [:request, :after]) || %{}}

    for key <- [:method, :url],
        Map.get(old, key) != Map.get(new, key),
        do: "request #{key} differs"
  end

  defp response_after(result), do: get_in(result, [:response, :after])

  defp headers(_side, nil, nil), do: []

  defp headers(side, old, new) do
    {old, new} = {header_map(old), header_map(new)}

    names =
      for name <- Enum.uniq(Map.keys(old) ++ Map.keys(new)),
          Map.get(old, name) != Map.get(new, name),
          do: name

    if names == [],
      do: [],
      else: ["#{side} headers differ: #{names |> Enum.sort() |> Enum.join(", ")}"]
  end

  defp header_map(%{headers: headers}) when is_map(headers), do: headers
  defp header_map(_head), do: %{}

  defp bodies(before, later) do
    for side <- [:request, :response],
        body_after(before, side) != body_after(later, side),
        do: "#{side} body differs"
  end

  defp body_after(result, side) do
    case get_in(result, [:bodies, side]) do
      %{after: body} -> {:after, body}
      other -> other
    end
  end

  defp outcomes(before, later) do
    {old, new} = {step_outcomes(before), step_outcomes(later)}

    for id <- Enum.uniq(Map.keys(old) ++ Map.keys(new)),
        Map.get(old, id) != Map.get(new, id),
        do: "step #{id}: #{Map.get(old, id, "absent")} → #{Map.get(new, id, "absent")}"
  end

  defp step_outcomes(result) do
    bodies =
      for {_side, %{outcomes: outcomes}} <- Map.get(result, :bodies) || %{}, do: outcomes

    response = (Map.get(result, :response) || %{}) |> Map.get(:outcomes, [])

    [Map.get(result, :request_outcomes, []), response | bodies]
    |> Enum.concat()
    |> Map.new(&{to_string(Map.get(&1, :id)), to_string(Map.get(&1, :outcome))})
  end
end
