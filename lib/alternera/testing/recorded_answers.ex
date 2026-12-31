defmodule Alternera.Testing.RecordedAnswers do
  @moduledoc """
  Answers the backend calls of a pipeline's test run from calls another
  system made, as they were recorded: nothing is sent.

  A pipeline test's stubs belong to a step and its first, second, … call.
  A recording of another system knows no steps, so an answer is chosen by
  what the call is, once the step has built it (`Runner`'s `outside/3`):

    1. a recorded call with the same method, URL and body, each given once
       and in the order they were made;
    2. else the closest one left to the same method, host and path
       (`Testing.CallPairing`, the rules the comparison pairs by). A later call
       that is exactly that one still gets its answer;
    3. else none: the step fails with `no_recorded_answer`, as the other
       system never asked for it.

  An answer the step does not take goes to the step's own retry: the next
  attempt gets the next recorded call that is the same, and the step ends on
  the failure when there is none. A recorded call that got no whole answer
  fails the step as `timeout` or `connection`, whatever status the proxy
  recorded for it, and a redirect the step follows is a call of its own.

  Every call is kept (`calls/2`) as the recording would have kept it: redacted
  by the tenant's lists and the run's Configuration steps, and a secret, which
  a test run never resolves, as the redaction marker, so the comparison reports it as not compared.

  A step that reaches outside in another way than an HTTP call has no
  recorded answer it could take. It fails with `not_replayable`, and
  `not_replayable/1` lists it: what follows it says nothing.

  The state is a process of its own, since a run's steps may run in
  several.
  """

  use Agent

  alias Alternera.DataRedactor
  alias Alternera.HeaderUtils
  alias Alternera.Pipelines.SavedStepOutputs
  alias Alternera.Pipelines.StepKinds
  alias Alternera.Pipelines.WireSecrets
  alias Alternera.Plugin.Body
  alias Alternera.Plugin.Location
  alias Alternera.Proxy.RecordedBody
  alias Alternera.Testing.CallPairing
  alias Alternera.Testing.FlowDiff
  alias Alternera.Testing.RequestDiffer

  require Logger

  @secret ~r/(?:\{\{|%7B%7B)secret\.[A-Za-z0-9_.\-]+(?:\}\}|%7D%7D)/i

  # What a dry run writes where a live one writes a token (Authorize, Pass
  # client identity).
  @token ~r/\((?:token of auth profile|client identity token for) "[^\n]*"\)/

  @typedoc """
  A call the run made, with a recorded exchange's request fields, the step
  that made it (nil for the request a pipeline forwarded) and the recorded
  call whose answer it got.
  """
  @type call :: %{
          required(:method) => String.t(),
          required(:url) => String.t(),
          required(:pipeline_id) => String.t() | nil,
          required(:step_id) => String.t() | nil,
          required(:answered_by) => map() | nil,
          optional(atom()) => term()
        }

  @doc "Starts with the recorded calls, in the order they were made."
  @spec start_link(tenant_id: String.t(), calls: [map()]) :: Agent.on_start()
  def start_link(opts) do
    tenant_id = Keyword.fetch!(opts, :tenant_id)
    recorded = Enum.map(Keyword.fetch!(opts, :calls), &{&1, RequestDiffer.read(&1)})

    Agent.start_link(fn ->
      %{
        tenant_id: tenant_id,
        recorded: recorded,
        given: %{},
        calls: [],
        not_replayable: [],
        unanswered: nil
      }
    end)
  end

  @doc """
  The calls the run made, in order, without what `scope` redacts: the run's
  own, which holds what its Configuration steps add to the tenant's lists.
  They are known when the run is over, and a recorded call is chosen before
  (`take/3`), so a call is kept with the tenant's lists applied until then.
  """
  @spec calls(pid(), DataRedactor.Scope.t()) :: [call()]
  def calls(pid, scope) do
    pid
    |> Agent.get(&Enum.reverse(&1.calls), :infinity)
    |> Enum.map(&redacted(&1, scope))
  end

  defp redacted(call, scope) do
    Map.merge(call, %{
      url: DataRedactor.redact_url_query(call.url, scope),
      request_headers: DataRedactor.redact_headers(call.request_headers, scope),
      request_text_body: redacted_body(call.request_text_body, scope),
      request_binary_body: redacted_body(call.request_binary_body, scope)
    })
  end

  defp redacted_body(nil, _scope), do: nil
  defp redacted_body(body, scope), do: DataRedactor.redact_body(body, scope, :request)

  @doc "The steps that reached outside in a way no recorded call answers."
  @spec not_replayable(pid()) :: [%{pipeline_id: term(), step_id: term(), plugin: String.t()}]
  def not_replayable(pid), do: Agent.get(pid, &Enum.reverse(&1.not_replayable), :infinity)

  @doc """
  Why the request a pipeline forwarded got no answer: the recording has no
  such call, the call got no whole answer, or its body was not kept.
  """
  @spec unanswered(pid()) ::
          nil | :no_recorded_call | :not_delivered | {:body, RecordedBody.reason()}
  def unanswered(pid), do: Agent.get(pid, & &1.unanswered, :infinity)

  @doc "The run's `call_answers` (`TestRun.run/3`)."
  @spec answers(pid()) :: (map(), map() | nil, map() ->
                             {:ok, map()} | {:error, String.t(), String.t()})
  def answers(pid), do: fn step, built, context -> answer(pid, step, built, context) end

  @doc """
  The run's `upstream` (`TestRun.run/3`): the request a pipeline forwards is
  a backend call like any other.
  """
  @spec upstream(pid()) :: (map() -> map() | nil)
  def upstream(pid) do
    fn forwarded ->
      call = call(forwarded, %{pipeline_id: nil, step_id: nil}, tenant_id(pid))

      recorded = take(pid, call, :any)

      case unusable(recorded) do
        nil ->
          recorded

        reason ->
          Agent.update(pid, &%{&1 | unanswered: reason}, :infinity)
          nil
      end
    end
  end

  defp unusable(nil), do: :no_recorded_call

  defp unusable(recorded) do
    read = if answered?(recorded), do: RecordedBody.read(recorded, :response)

    case read do
      nil -> :not_delivered
      {:ok, _whole} -> nil
      {:error, reason} -> {:body, reason}
    end
  end

  defp answered?(recorded),
    do: is_integer(recorded.status_code) and FlowDiff.delivered?(recorded)

  defp tenant_id(pid), do: Agent.get(pid, & &1.tenant_id, :infinity)

  defp answer(pid, step, nil, context) do
    at = %{pipeline_id: Map.get(context, :pipeline_id), step_id: step.id, plugin: step.plugin}
    Agent.update(pid, &%{&1 | not_replayable: [at | &1.not_replayable]}, :infinity)

    {:error, "not_replayable",
     "a recorded call cannot answer a #{step.plugin} step, and it was not run"}
  end

  defp answer(pid, step, built, context) do
    made_by = %{pipeline_id: Map.get(context, :pipeline_id), step_id: step.id}
    call = call(built, made_by, tenant_id(pid))
    attempt(pid, step, {built, call}, take(pid, call, :any), {[], 1, false})
  end

  # `round` and `renewed?` as `Runner`'s `next_attempt/5` counts a stub's.
  defp attempt(pid, step, {built, _call} = made, first, {failed, _round, _renewed?} = tries) do
    with {:ok, call, recorded, hops} <- followed(pid, step, made, first, []),
         {:ok, entry} <- entry(step, recorded, call, tenant_id(pid)) do
      ended(pid, step, {built, elem(made, 1)}, entry, put_elem(tries, 0, hops ++ failed))
    end
  end

  # The recorded call the step's redirects end on, and the entries of the
  # ones they went through, the last first.
  defp followed(pid, step, {built, call}, recorded, hops) do
    case redirect(step, built, recorded, length(hops)) do
      nil ->
        {:ok, call, recorded, hops}

      {:error, message} ->
        {:error, "http_status", message}

      {:ok, next} ->
        with {:ok, entry} <- entry(step, recorded, call, tenant_id(pid)) do
          made_by = Map.take(call, [:pipeline_id, :step_id])
          call = call(next, made_by, tenant_id(pid))
          followed(pid, step, {next, call}, take(pid, call, :any), [entry | hops])
        end
    end
  end

  defp redirect(_step, _built, nil, _hops), do: nil

  defp redirect(step, built, recorded, hops) do
    if answered?(recorded) and function_exported?(step.module, :replay_redirect, 4),
      do: step.module.replay_redirect(step.opts, built, recorded, hops)
  end

  # A retry starts over from the step's own call, not from where its redirects
  # led, as a live step's does.
  defp ended(pid, step, {_built, call} = made, entry, {failed, round, renewed?}) do
    failure = Map.get(entry, "failure")

    next =
      cond do
        failure == nil -> nil
        failure.retry? and round < failure.max_attempts -> {round + 1, renewed?}
        failure.renews? and not renewed? -> {1, true}
        true -> nil
      end

    with {round, renewed?} <- next,
         %{} = again <- take(pid, call, :same_content) do
      attempt(pid, step, made, again, {[entry | failed], round, renewed?})
    else
      nil -> {:ok, Map.put(entry, "attempted", Enum.reverse(failed))}
    end
  end

  # -- Choosing ----------------------------------------------------------------

  # The recorded call that answers `call`, or nil. `:same_content` asks for one
  # that is the same call, and keeps `call` only when there is one.
  defp take(pid, call, match) do
    request = RequestDiffer.read(call)
    Agent.get_and_update(pid, &take_from(&1, call, request, match), :infinity)
  end

  defp take_from(state, call, request, match) do
    left = left(state, fn at -> not Map.has_key?(state.given, at) end)
    guessed = left(state, fn at -> Map.get(state.given, at) == :closest end)

    chosen =
      case {pick(left, request), pick(guessed, request)} do
        {{:same_content, at}, _} -> {:same_content, at}
        {_, {:same_content, at}} -> {:same_content, at}
        {{:closest, at}, _} when match == :any -> {:closest, at}
        _none -> nil
      end

    case chosen do
      nil when match == :same_content ->
        {nil, state}

      nil ->
        {nil, keep(state, call, nil)}

      {how, at} ->
        {recorded, _read} = Enum.at(state.recorded, at)
        state = %{state | given: Map.put(state.given, at, how)}
        {recorded, keep(state, call, recorded)}
    end
  end

  defp keep(state, call, recorded),
    do: %{state | calls: [Map.put(call, :answered_by, recorded) | state.calls]}

  defp left(state, keep?) do
    for {{_exchange, read}, at} <- Enum.with_index(state.recorded), keep?.(at), do: {read, at}
  end

  defp pick(recorded, request) do
    pairs = CallPairing.pair(Enum.map(recorded, &elem(&1, 0)), [request])

    case Enum.find(pairs, &(&1.new == 0)) do
      %{match: :extra} -> nil
      %{match: match, old: old} -> {match, recorded |> Enum.at(old) |> elem(1)}
    end
  end

  # -- The call as a recording keeps it ----------------------------------------

  defp call(built, made_by, tenant_id) do
    headers = headers(built, tenant_id)
    body = built.body |> read() |> text(tenant_id)

    Map.merge(made_by, %{
      method: built.method |> to_string() |> String.upcase(),
      url: built.url |> hidden() |> DataRedactor.redact_url_query(tenant_id),
      request_headers: headers,
      request_body_decompressed: true,
      request_text_body: if(String.valid?(body), do: body),
      request_binary_body: if(not String.valid?(body), do: body)
    })
  end

  defp headers(built, tenant_id) do
    headers =
      built.headers
      |> Enum.reduce(%{}, fn {name, value}, acc ->
        value = Regex.replace(@token, hidden(value), DataRedactor.redacted_value())
        Map.update(acc, to_string(name), value, &(List.wrap(&1) ++ [value]))
      end)
      |> DataRedactor.redact_headers(tenant_id)

    if Map.get(built, :authorize?) == true do
      headers
      |> Map.reject(fn {name, _value} -> HeaderUtils.lower?(name, "authorization") end)
      |> Map.put("authorization", DataRedactor.redacted_value())
    else
      headers
    end
  end

  defp read(nil), do: ""
  defp read(body) when is_binary(body), do: body
  defp read(body), do: body |> Body.wrap() |> Body.read()

  defp text(body, tenant_id),
    do: body |> hidden() |> DataRedactor.redact_body(tenant_id, :request)

  defp hidden(text) when is_binary(text) do
    unstamped = WireSecrets.unstamp(text)

    if String.valid?(unstamped),
      do: Regex.replace(@secret, unstamped, DataRedactor.redacted_value()),
      else: unstamped
  end

  defp hidden(value), do: value |> to_string() |> hidden()

  # -- The answer as the step takes it -----------------------------------------

  defp entry(_step, nil, call, _tenant_id) do
    {:error, "no_recorded_answer",
     "the recording has no call to #{call.method} #{without_query(call.url)}, so there is no " <>
       "answer to give"}
  end

  defp entry(step, recorded, call, tenant_id) do
    if answered?(recorded),
      do: answered(step, recorded, tenant_id),
      else: {:ok, cut_off(step, recorded, call)}
  end

  # A live call that ends so has no answer, only the kind of its failure.
  defp cut_off(step, recorded, call) do
    timeout? = to_string(Map.get(recorded, :termination_reason)) =~ "timeout"
    {type, status} = if timeout?, do: {"timeout", 504}, else: {"connection", 502}
    retry = Map.get(step.opts, :retry) || %{on: [], max_attempts: 1}

    %{
      "record" => %{"request" => %{"method" => call.method, "url" => call.url}},
      "failure" => %{
        type: type,
        message:
          "the recorded call got no whole answer (#{Map.get(recorded, :termination) || "unknown"})",
        extra: %{status: status},
        retry?: type in retry.on,
        max_attempts: retry.max_attempts,
        renews?: false
      }
    }
  end

  defp answered(step, recorded, tenant_id) do
    with {:ok, writes, summary, record} <- replayed(step, recorded) do
      played = %{
        plugin: StepKinds.meta(step.module).id,
        fingerprint: nil,
        writes: writes,
        summary: summary,
        record: record
      }

      entry =
        played
        |> SavedStepOutputs.entry(%{tenant_id: tenant_id, source: "recorded_flow"})
        |> with_whole_body(recorded)
        |> with_binary_writes(writes)

      {:ok, with_failure(entry, step, recorded, tenant_id)}
    end
  end

  defp replayed(step, recorded) do
    if function_exported?(step.module, :replay_recorded, 2) do
      case step.module.replay_recorded(step.opts, recorded) do
        {:error, reason} ->
          Logger.warning(
            "Recorded answers: exchange #{Map.get(recorded, :id)} cannot answer step " <>
              "#{step.id}: #{reason}"
          )

          {:error, "recorded_answer_unusable", "the recorded answer cannot be used: #{reason}"}

        replayed ->
          replayed
      end
    else
      {:error, "not_replayable", "a #{step.plugin} step cannot take a recorded answer"}
    end
  end

  # An entry's record is cut at 64 KiB, since a pipeline stores it. This one
  # is not stored, and a step needs the whole answer.
  defp with_whole_body(entry, recorded) do
    with %{"record" => %{"response" => %{"body" => %{"truncated" => true} = body}}} <- entry,
         {:ok, whole} <- RecordedBody.read(recorded, :response),
         true <- String.valid?(whole) do
      body = Map.merge(body, %{"text" => whole, "truncated" => false})
      put_in(entry, ["record", "response", "body"], body)
    else
      _whole_or_not_text -> entry
    end
  end

  # Nor does an entry keep a value that is not text, which JSON cannot hold.
  defp with_binary_writes(entry, writes) do
    case for {to, value} <- writes,
             is_binary(value) and not String.valid?(value),
             do: [Location.to_settings(to), value] do
      [] -> entry
      binary -> Map.update(entry, "writes", binary, &(List.wrap(&1) ++ binary))
    end
  end

  defp with_failure(entry, step, recorded, tenant_id) do
    if function_exported?(step.module, :replay_failure, 2) do
      case step.module.replay_failure(Map.put(step.opts, :tenant_id, tenant_id), recorded) do
        nil -> entry
        failure -> Map.put(entry, "failure", failure)
      end
    else
      entry
    end
  end

  defp without_query(url), do: url |> String.split("?", parts: 2) |> hd()
end
