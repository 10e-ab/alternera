defmodule AlterneraProxy.Pipelines.TestRun.Spy do
  @moduledoc """
  What a pipeline test's run saw go into and come out of each step: the
  runner's `trace` (`trace_steps?`, set on a test run and never on traffic)
  as the outcome's `spy`, for the `step_input` and `step_output` assertions
  (`Testing.Assertions.StepSpyAssertion`).

  `spy` is `%{side, phase, input, output}`. `side` is `:request` or
  `:response`; `input` and `output` are `%{method, url, headers, body}` on
  the request side and `%{status, headers, body}` on the response side. A step
  that answered has the answer as its `output`, with `answered: true`. A head
  phase has no body (`body: nil`), and a body phase no head (the runner's frame
  holds no message there: `headers: %{}`). A body keeps its first 64 KiB, with
  `truncated: true` when it was cut; one that is not text has none.

  The raw trace goes no further than this module. The views are raw too, as
  the run's `response` is: `AssertionSuggestions` shows them only to a viewer
  who may see recorded values, and they are not stored (a stored run has no
  `pipeline_steps`).
  """

  require Logger

  alias AlterneraProxy.Proxy.HttpUtils

  @most_body_bytes 65_536

  @doc "`outcomes` with each `trace` as a `spy`, in the pipelines they called too."
  @spec keep(term()) :: term()
  def keep(outcomes) when is_list(outcomes), do: Enum.map(outcomes, &keep_one/1)
  def keep(outcomes), do: outcomes

  @doc "`outcomes` with no `trace`, for what keeps the run's outcomes for another use."
  @spec drop(term()) :: term()
  def drop(outcomes) when is_list(outcomes), do: Enum.map(outcomes, &drop_one/1)
  def drop(outcomes), do: outcomes

  defp keep_one(%{trace: trace} = outcome) do
    outcome |> Map.delete(:trace) |> Map.put(:spy, view(trace)) |> nested(&keep/1)
  end

  defp keep_one(%{} = outcome), do: nested(outcome, &keep/1)
  defp keep_one(outcome), do: outcome

  defp drop_one(%{} = outcome), do: outcome |> Map.delete(:trace) |> nested(&drop/1)
  defp drop_one(outcome), do: outcome

  defp nested(%{calls: calls} = outcome, fun) when is_list(calls),
    do: %{outcome | calls: fun.(calls)}

  defp nested(outcome, _fun), do: outcome

  defp view(%{phase: phase, before: before, after: after_view}) do
    side = if phase in [:request, :request_body], do: :request, else: :response

    %{
      side: side,
      phase: phase,
      input: message(side, before),
      output: output(side, before, after_view)
    }
  end

  defp output(_side, _before, %{answer: %{} = answer}) do
    %{
      status: Map.get(answer, :status),
      headers: headers(Map.get(answer, :headers)),
      answered: true
    }
    |> with_body(Map.get(answer, :body))
  end

  # What a step left, over what it was given: a body phase has a body and no
  # message, and a step may leave either as it was.
  defp output(side, before, after_view),
    do: message(side, Map.merge(before, after_view, &kept/3))

  defp kept(_key, old, nil), do: old
  defp kept(_key, _old, new), do: new

  defp message(:request, %{msg: %{} = msg} = view) do
    %{method: Map.get(msg, :method), url: url(msg), headers: headers(Map.get(msg, :headers))}
    |> with_body(view[:body])
  end

  defp message(:response, %{msg: %{} = msg} = view) do
    %{status: Map.get(msg, :status), headers: headers(Map.get(msg, :headers))}
    |> with_body(view[:body])
  end

  defp message(_side, view), do: with_body(%{headers: %{}}, view[:body])

  defp url(msg) do
    if Map.has_key?(msg, :host), do: HttpUtils.build_url(msg), else: Map.get(msg, :url)
  end

  defp headers(%{} = headers), do: headers
  defp headers(pairs) when is_list(pairs), do: pairs |> Enum.flat_map(&pair/1) |> Map.new()
  defp headers(_none), do: %{}

  defp pair({name, value}), do: [{to_string(name), value}]
  defp pair([name, value]), do: [{to_string(name), value}]

  # A spy changes nothing in the run, and stops nothing in it either.
  defp pair(other) do
    Logger.warning("[TestRun.Spy] Skipping a header that is no pair: #{inspect(other)}")
    []
  end

  defp with_body(view, body) when is_binary(body) do
    case text(binary_part(body, 0, min(byte_size(body), @most_body_bytes))) do
      nil ->
        Map.put(view, :body, nil)

      kept when byte_size(body) > @most_body_bytes ->
        Map.merge(view, %{body: kept, truncated: true})

      kept ->
        Map.put(view, :body, kept)
    end
  end

  defp with_body(view, _body), do: Map.put(view, :body, nil)

  # A cut can fall inside a character: what comes before it is still text.
  defp text(bytes) do
    case :unicode.characters_to_binary(bytes) do
      kept when is_binary(kept) -> kept
      {:incomplete, kept, _rest} -> kept
      {:error, _kept, _rest} -> nil
    end
  end
end
