defmodule Alternera.Testing.FlowComparison do
  @moduledoc """
  What the comparison of recorded flows with a pipeline shows, as plain rows
  for the Workbench's tabs and the `compare_traffic_with_pipeline` tool: words
  for each difference, the step that made each call, and every recorded value
  masked by the tenant's lists. Only the rows are kept, not the exchanges.

  The rows are masked for every viewer, as `ExchangeChanges`' are: a screen
  keeps them and has no eye to reveal one value with, which the exchange itself
  has. A caller that answers one actor, as the tool does, passes that actor's
  scope (`:scope`).

  `one/4` runs one request (`FlowRun`), `many/4` the newest at a host
  (`FlowBatch`).
  """

  alias Alternera.DataMasker
  alias Alternera.Pipelines.Flow
  alias Alternera.Proxy.HttpExchange
  alias Alternera.Proxy.RecordedBody
  alias Alternera.Proxy.RewrittenBodies
  alias Alternera.Testing.Difference
  alias Alternera.Testing.FlowBatch
  alias Alternera.Testing.FlowRun
  alias Alternera.Testing.PipelineTests

  # The most of a body kept for a call's side by side view.
  @body_max 64 * 1024

  @doc """
  Runs the flow of `exchange` through `pipeline` and answers its `view/4`.
  `pipelines` are the tenant's. Options: `:actor`, who reads the exchanges,
  `:tenant`, the record, and `:scope`, the `t:DataMasker.scope/0` the values are
  shown under, else the tenant's, which masks them.
  """
  @spec one(HttpExchange.t(), map(), [map()], keyword()) ::
          {:ok, map()} | {:error, FlowRun.refusal()}
  def one(exchange, pipeline, pipelines, opts) do
    tenant = Keyword.fetch!(opts, :tenant)
    stored = Enum.map(pipelines, &PipelineTests.stored_form/1)
    scope = Keyword.get(opts, :scope, tenant.id)

    case FlowRun.run(exchange, PipelineTests.stored_form(pipeline), stored, tenant: tenant) do
      {:ok, run} -> {:ok, view(run, stored, tenant.id, scope)}
      {:error, reason} -> {:error, shown_reason(reason, tenant.id, scope)}
    end
  end

  @doc """
  Runs the newest requests like `exchange` (`FlowBatch.requests/3`) through
  `pipeline` and answers `FlowBatch.add_up/1`'s summary with `:scanned` and
  `:more?`. Options: `one/4`'s, `:limit`, and `:progress`, called with how many
  are done and how many there are.
  """
  @spec many(HttpExchange.t(), map(), [map()], keyword()) :: {:ok, map()} | {:error, term()}
  def many(exchange, pipeline, pipelines, opts) do
    %{actor: actor, limit: limit} = Map.new(opts)

    with {:ok, picked} <- FlowBatch.requests(exchange, pipeline, actor: actor, limit: limit) do
      summary = picked.ids |> results(pipeline, pipelines, opts) |> FlowBatch.add_up()
      {:ok, Map.merge(summary, Map.take(picked, [:scanned, :more?]))}
    end
  end

  @doc """
  Runs the exchanges `ids` through `pipeline` and answers `FlowBatch.run/4`'s
  results, their findings as `findings/4`'s. Options: `many/4`'s but `:limit`,
  `:quiet_seconds`, `Proxy.ExchangeFlow.fetch/2`'s, and `:need_calls`: with true, a
  request that `calls_unrecorded?/1` is `:not_compared`, with that as its one
  finding.
  """
  @spec results([String.t()], map(), [map()], keyword()) :: [FlowBatch.result()]
  def results(ids, pipeline, pipelines, opts) do
    %{actor: actor, tenant: tenant} = Map.new(opts)
    tell = Keyword.get(opts, :progress, fn _done, _total -> :ok end)
    stored = Enum.map(pipelines, &PipelineTests.stored_form/1)
    scope = Keyword.get(opts, :scope, tenant.id)
    need_calls? = Keyword.get(opts, :need_calls, false)
    total = length(ids)
    tell.(0, total)

    summarise = fn run ->
      if need_calls? and calls_unrecorded?(run),
        do: [unrecorded()],
        else: findings(run, stored, tenant.id, scope)
    end

    ids
    |> FlowBatch.run(PipelineTests.stored_form(pipeline), stored,
      actor: actor,
      tenant: tenant.id,
      describe: &request(&1, tenant.id, scope),
      summarise: summarise,
      progress: &tell.(&1, total),
      run: [{:tenant, tenant} | Keyword.take(opts, [:quiet_seconds])]
    )
    |> Enum.map(fn
      # Only `unrecorded/0` makes a finding with this `where`.
      %{findings: [%{where: :recording}]} = result -> %{result | outcome: :not_compared}
      result -> %{result | reason: shown_reason(result.reason, tenant.id, scope)}
    end)
  end

  @doc """
  Whether `run` made a backend call where the recording has none at all: nothing
  could answer it, so what the pipeline did after it says nothing about the
  pipeline. It is so when only the client's side of the old platform passes
  through the proxy.
  """
  @spec calls_unrecorded?(FlowRun.t()) :: boolean()
  def calls_unrecorded?(%{old: %{calls: []}, new: %{calls: calls}}),
    do: Enum.any?(calls, &(&1.answered_by == nil))

  def calls_unrecorded?(_run), do: false

  defp unrecorded do
    %{
      key: "recording|calls",
      where: :recording,
      part: "Backend calls",
      name: nil,
      old: nil,
      new: nil,
      diff: nil,
      outcome: :not_compared,
      note: nil
    }
  end

  # What stopped a run may quote what it read.
  defp shown_reason({:failed, %{message: message} = failed}, tenant_id, scope),
    do: {:failed, %{failed | message: DataMasker.shown_body(message, tenant_id, scope)}}

  defp shown_reason(reason, _tenant_id, _scope), do: reason

  defp request(exchange, tenant_id, scope) do
    url = DataMasker.shown_url(exchange.url, tenant_id, scope)

    %{
      method: exchange.method |> to_string() |> String.upcase(),
      path: String.replace_prefix(url, FlowBatch.origin(url) || "", ""),
      requested_at: exchange.requested_at
    }
  end

  @doc "Why a request was not compared, in words (`FlowRun.run/4`'s and `FlowBatch.run/4`'s reasons)."
  @spec refusal(term()) :: String.t()
  def refusal(:ambiguous),
    do:
      "More than one recorded request has this correlation id, so the backend calls cannot be " <>
        "told apart."

  def refusal(:incomplete),
    do: "Backend calls may still arrive for this request. Run again in half a minute."

  def refusal({:request_body, reason}),
    do: "The request body #{RecordedBody.describe(reason)}, so the request cannot be run again."

  def refusal({:not_matched, detail}),
    do: "The pipeline's conditions do not match this request: #{condition(detail[:condition])}."

  def refusal({:failed, %{reason: :timeout}}), do: "The run took too long and was stopped."
  def refusal({:failed, %{message: message}}), do: "The run stopped: #{message}"
  def refusal(:not_read), do: "The request is no longer stored."
  def refusal(_logged), do: "Something went wrong while running it. The log says what."

  defp condition(%{"type" => type} = condition) do
    value = condition["pattern"] || condition["value"]
    if is_binary(value), do: "#{type} #{value}", else: type
  end

  defp condition(_unnamed), do: "none of them names why"

  @doc """
  The rows of `run`. `pipelines` are the tenant's (stored form), for the
  names of the steps, and `scope` is the masking scope.
  """
  @spec view(FlowRun.t(), [map()], String.t(), DataMasker.scope()) :: map()
  def view(run, pipelines, tenant_id, scope) do
    show = %{tenant_id: tenant_id, scope: scope, pipelines: pipelines}
    calls = run.diff.calls |> Enum.with_index() |> Enum.map(&call(&1, show))

    %{
      result: run.diff.result,
      answered?: run.unanswered == nil,
      answer: answer(run, show),
      answer_differs: Enum.count(run.diff.answer.differences, &(not &1.ignored?)),
      ignored: Enum.count(run.diff.differences, & &1.ignored?),
      calls: calls,
      counts: Enum.frequencies_by(calls, & &1.outcome),
      order: run.diff.order,
      failures: run |> failures() |> Enum.map(&with_step(&1, show)),
      not_replayable: Enum.map(run.not_replayable, &with_step(&1, show))
    }
  end

  @doc """
  What `run` found, for `Testing.FlowBatch`: each difference, each part that
  could not be compared and each step that failed or was not run, with the difference's key,
  `where` it is and one example of the values. Arguments as `view/4`'s.
  """
  @spec findings(FlowRun.t(), [map()], String.t(), DataMasker.scope()) :: [map()]
  def findings(run, pipelines, tenant_id, scope) do
    show = %{tenant_id: tenant_id, scope: scope, pipelines: pipelines}
    %{old: %{inbound: old}, new: %{inbound: new}, diff: %{answer: answer}} = run
    bodies = with_bodies(show, response(old), response(new))

    in_answer =
      for item <- answer.differences ++ answer.not_comparable do
        found = found(item, :answer, bodies)

        # The answer as a whole: why there is none to compare.
        if item.part == :answer,
          do: %{found | note: unanswered(run.unanswered), key: "#{item.key}|#{found.note}"},
          else: found
      end

    in_answer ++
      Enum.flat_map(run.diff.calls, &call_findings(&1, show)) ++
      order_finding(run.diff.order) ++
      (run |> failures() |> Enum.map(&failure(&1, show))) ++
      Enum.map(run.not_replayable, &not_run(&1, show))
  end

  defp call_findings(%{match: match} = call, show) when match in [:missing, :extra] do
    for difference <- call.differences do
      note =
        if match == :missing,
          do: "Only the old platform makes this call",
          else: "Only the new pipeline makes this call"

      difference
      |> found(call.endpoint, show)
      |> Map.merge(%{part: "Call", name: nil, old: nil, new: nil, note: note})
    end
  end

  defp call_findings(call, show) do
    show = with_bodies(show, request(call.old), request(call.new))
    Enum.map(call.differences ++ call.not_comparable, &found(&1, call.endpoint, show))
  end

  defp order_finding(nil), do: []

  defp order_finding(order) do
    [
      %{
        key: order.key,
        where: :order,
        part: "Order",
        name: nil,
        old: Enum.join(order.old, ", "),
        new: Enum.join(order.new, ", "),
        diff: nil,
        outcome: :different,
        note: nil
      }
    ]
  end

  # A step no recorded call can answer ends as failed too, and is listed as not
  # run.
  defp failures(run) do
    not_run = MapSet.new(run.not_replayable, &{&1.pipeline_id, &1.step_id})
    Enum.reject(run.failures, &MapSet.member?(not_run, {&1.pipeline_id, &1.step_id}))
  end

  # The message is left out of the key: it may name a value.
  defp failure(failure, show) do
    %{message: message, step: step} = with_step(failure, show)
    step_finding(step, failure.type, :failed, message)
  end

  defp not_run(at, show) do
    note = "Not run: only HTTP calls can be answered from the recording"
    step_finding(with_step(at, show).step, :not_replayable, :not_compared, note)
  end

  defp step_finding(step, type, outcome, note) do
    %{
      key: "step|#{step.pipeline_id}|#{step.step_id}|#{type}",
      where: :step,
      part: step.name,
      name: nil,
      step: step,
      old: nil,
      new: nil,
      diff: nil,
      outcome: outcome,
      note: note
    }
  end

  defp found(item, where, show) do
    item
    |> row(part_word(item.part), show)
    |> Map.merge(%{key: found_key(item), where: where})
    |> Map.put_new(:diff, nil)
  end

  # A status is no recorded value to keep out of a key, and a 200 that becomes a
  # 502 is another thing than one that becomes a 400.
  defp found_key(%Difference{part: :status} = item), do: "#{item.key}|#{item.old}|#{item.new}"
  defp found_key(item), do: item.key

  # -- The answer --------------------------------------------------------------

  # The status, headers and body each have a line, whether they differ or not,
  # so that "the same" is said and not left to be concluded.
  defp answer(%{diff: %{answer: answer}} = run, show) do
    %{old: %{inbound: old}, new: %{inbound: new}} = run
    by_part = Enum.group_by(answer.differences ++ answer.not_comparable, & &1.part)
    show = with_bodies(show, response(old), response(new))

    cond do
      by_part[:answer] ->
        [
          %{
            part: "Answer",
            old: to_string(old.status_code),
            new: to_string(new.status_code),
            outcome: :not_compared,
            note: unanswered(run.unanswered)
          }
        ]

      Enum.any?(by_part[:status] || [], &(not &1.ignored?)) ->
        rows(by_part[:status], "Status", show) ++
          [
            %{
              part: "Headers and body",
              old: body_start(old, show),
              new: body_start(new, show),
              outcome: :not_compared,
              note: "Not compared when the status differs"
            }
          ]

      true ->
        (rows(by_part[:status], "Status", show) ||
           [
             %{
               part: "Status",
               old: "#{old.status_code}",
               new: "#{new.status_code}",
               outcome: :same
             }
           ]) ++
          (rows(by_part[:header], "Header", show) || [same("Headers")]) ++
          (rows(by_part[:body], "Body", show) || [same("Body")])
    end
  end

  defp unanswered(nil), do: "The recorded answer did not reach the client whole"

  defp unanswered(:no_recorded_call),
    do: "The pipeline forwards the request, and the recording has no such call"

  defp unanswered(:not_delivered),
    do: "The pipeline forwards the request, and the recorded call got no whole answer"

  defp unanswered({:body, reason}),
    do:
      "The pipeline forwards the request, and the body of the recorded answer " <>
        RecordedBody.describe(reason)

  defp same(part), do: %{part: part, old: nil, new: nil, outcome: :same}

  defp rows(nil, _part, _show), do: nil
  defp rows(items, part, show), do: Enum.map(items, &row(&1, part, show))

  # -- The calls ---------------------------------------------------------------

  defp call({call, index}, show) do
    exchange = call.old || call.new

    %{
      index: index,
      method: exchange.method |> to_string() |> String.upcase(),
      url: DataMasker.shown_url(exchange.url, show.tenant_id, show.scope),
      host: URI.parse(exchange.url || "").host,
      old: call.old && %{status: call.old.status_code, time_us: call.old.response_time_us},
      answered?: call.new != nil and call.new.answered_by != nil,
      forwarded?: call.new != nil and call.new.step_id == nil,
      made_by: call.new && made_by(call.new, show),
      outcome: outcome(call),
      differs: Enum.count(call.differences, &(not &1.ignored?)),
      parts: parts(call),
      details: details(call, show),
      old_body: call.old && body(call.old, show),
      new_body: call.new && body(call.new, show)
    }
  end

  defp outcome(%{match: :missing}), do: :missing
  defp outcome(%{match: :extra}), do: :extra
  defp outcome(%{result: :not_comparable}), do: :not_compared
  defp outcome(%{result: result}), do: result

  defp parts(call) do
    for %{ignored?: false, part: part} <- call.differences, uniq: true, do: part
  end

  defp details(%{match: match}, _show) when match in [:missing, :extra], do: []

  defp details(call, show) do
    show = with_bodies(show, request(call.old), request(call.new))
    Enum.map(call.differences ++ call.not_comparable, &row(&1, part_word(&1.part), show))
  end

  # The request a pipeline forwards is made by no step.
  defp made_by(%{step_id: nil}, _show), do: %{name: "Forwarded upstream"}
  defp made_by(call, show), do: with_step(call, show).step

  defp with_step(at, show) do
    pipeline = Enum.find(show.pipelines, &(to_string(&1.id) == to_string(at.pipeline_id)))
    step = pipeline && pipeline |> Map.take(Flow.keys()) |> find_step(at.step_id)

    %{
      # A script's message may quote what it read.
      message: at |> Map.get(:message) |> shown_text(show),
      step: %{name: step_name(step, at), pipeline_id: at.pipeline_id, step_id: at.step_id}
    }
  end

  defp shown_text(nil, _show), do: nil

  defp shown_text(text, show),
    do: text |> to_string() |> DataMasker.shown_body(show.tenant_id, show.scope)

  defp step_name(%{"name" => name}, _at) when is_binary(name) and name != "", do: name
  defp step_name(_unnamed, at), do: to_string(at.step_id)

  defp find_step(%{"id" => id} = step, id), do: step
  defp find_step(%{} = map, id), do: map |> Map.values() |> find_step(id)
  defp find_step(list, id) when is_list(list), do: Enum.find_value(list, &find_step(&1, id))
  defp find_step(_other, _id), do: nil

  # -- One difference, or one part that was not compared -------------------------

  defp row(%Difference{} = difference, part, show) do
    %{
      part: part,
      name: difference.name,
      old: value(difference, difference.old, side(show, :old_body)),
      new: value(difference, difference.new, side(show, :new_body)),
      diff: shown_diff(difference.diff, show),
      outcome: if(difference.ignored?, do: :ignored, else: :different),
      note: note(difference)
    }
  end

  defp row(gap, part, _show) do
    %{part: part, name: gap.name, old: nil, new: nil, outcome: :not_compared, note: reason(gap)}
  end

  defp note(%{ignored?: true}), do: "Ignored by the tenant's rules"
  defp note(%{change: :added}), do: "Only the new pipeline has it"
  defp note(%{change: :removed}), do: "Only the old platform has it"
  defp note(_changed), do: nil

  defp reason(%{reason: :redacted}), do: "The value is redacted, so it may differ"

  defp reason(%{reason: reason}) do
    "The body " <> RecordedBody.describe(reason)
  rescue
    FunctionClauseError -> "It could not be compared"
  end

  defp part_word(:url), do: "URL"
  defp part_word(part), do: part |> to_string() |> String.capitalize()

  defp value(_difference, nil, _show), do: nil

  defp value(%{part: :header, name: name}, value, show),
    do: %{name => value} |> DataMasker.shown_headers(show.tenant_id, show.scope) |> Map.get(name)

  defp value(%{part: :query, name: name}, value, show),
    do:
      %{name => value}
      |> DataMasker.shown_query_params(show.tenant_id, show.scope)
      |> Map.get(name)
      |> List.wrap()
      |> Enum.join(", ")

  # A body pattern reads the whole text, so a value is shown only when masking
  # leaves the body it is from alone, or leaves the value in it and in the
  # field's own place.
  defp value(%{part: :body, name: name}, value, show) do
    shown? =
      case show.body do
        :unmasked -> true
        {:masked, body} -> holds?(body, value) and not masked?(nested(name, value), show)
      end

    if shown?, do: Jason.encode!(value), else: DataMasker.mask_value()
  end

  defp value(_difference, value, _show), do: to_string(value)

  # What masking does to each side's body, read once for all its values.
  defp with_bodies(show, old, new) do
    Map.merge(show, %{
      old_body: masked_body(old, show),
      new_body: masked_body(new, show),
      old_lines: shown_lines(old, show),
      new_lines: shown_lines(new, show)
    })
  end

  # The lines of a body as masking leaves them, nil when it leaves all of them.
  defp shown_lines(text, show) do
    shown = DataMasker.shown_body(text, show.tenant_id, show.scope)
    if shown != text, do: shown |> String.split("\n") |> MapSet.new(&String.trim/1)
  end

  # A body pattern may span lines, which it no longer does in a diff, where each
  # line has a mark before it. So a line is shown only when masking left it in
  # the whole body it is from. An unchanged line is in both.
  defp shown_diff(nil, _show), do: nil

  defp shown_diff(diff, show) do
    sides = %{"-" => [show[:old_lines]], "+" => [show[:new_lines]]}
    both = [show[:old_lines], show[:new_lines]]

    if both == [nil, nil] do
      diff
    else
      diff
      |> String.split("\n")
      |> Enum.map_join("\n", fn line ->
        {mark, text} = String.split_at(line, 1)

        if Enum.all?(Map.get(sides, mark, both), &(&1 == nil or String.trim(text) in &1)),
          do: line,
          else: mark <> " " <> DataMasker.mask_value()
      end)
    end
  end

  defp side(show, side), do: Map.put(show, :body, Map.get(show, side, :unmasked))

  defp masked_body(text, show) do
    shown = DataMasker.shown_body(text, show.tenant_id, show.scope)

    if shown == text do
      :unmasked
    else
      case Jason.decode(shown) do
        {:ok, json} -> {:masked, json}
        {:error, _masked_out_of_shape} -> {:masked, nil}
      end
    end
  end

  defp masked?(json, show) do
    text = Jason.encode!(json)
    DataMasker.shown_body(text, show.tenant_id, show.scope) != text
  end

  defp holds?(value, value), do: true
  defp holds?(%{} = map, value), do: map |> Map.values() |> holds?(value)
  defp holds?(list, value) when is_list(list), do: Enum.any?(list, &holds?(&1, value))
  defp holds?(_other, _value), do: false

  # `$.tokens[0].id` with a value, as the JSON around it: an item alone in its
  # array.
  defp nested(name, value) do
    path = name |> to_string() |> String.trim_leading("$")

    Regex.scan(~r/\[[^\]]*\]|[^.\[\]]+/, path)
    |> List.foldr(value, fn
      ["[" <> _index], inner -> [inner]
      [key], inner -> %{key => inner}
    end)
  end

  # -- Bodies --------------------------------------------------------------------

  defp body(exchange, show) do
    case RecordedBody.read(exchange, :request) do
      {:ok, ""} -> nil
      {:ok, body} -> cut(body, show)
      {:error, reason} -> "(the body #{RecordedBody.describe(reason)})"
    end
  end

  defp body_start(exchange, show) do
    if body = response(exchange), do: body |> cut(show) |> String.slice(0, 400)
  end

  defp request(exchange), do: text(RecordedBody.read(exchange, :request))

  # The body the client got, a pipeline's rewrite included.
  defp response(exchange) do
    case rewritten(exchange) do
      :none -> text(RecordedBody.read(exchange, :response))
      {:ok, body, _type} -> body
      {:error, _reason} -> nil
    end
  end

  defp text({:ok, body}), do: body
  defp text({:error, _reason}), do: nil

  defp rewritten(%HttpExchange{} = exchange), do: RewrittenBodies.read(exchange, :response)
  defp rewritten(_not_recorded), do: :none

  defp cut(body, show) do
    if String.valid?(body) do
      body
      |> DataMasker.shown_body(show.tenant_id, show.scope)
      |> pretty()
      |> String.slice(0, @body_max)
    else
      "(#{byte_size(body)} bytes that are not text)"
    end
  end

  defp pretty(text) do
    case Jason.decode(text, objects: :ordered_objects) do
      {:ok, json} when is_map(json) or is_list(json) -> Jason.encode!(json, pretty: true)
      _not_json -> text
    end
  end
end
