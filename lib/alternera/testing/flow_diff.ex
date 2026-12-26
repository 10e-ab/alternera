defmodule Alternera.Testing.FlowDiff do
  @moduledoc """
  Compares two flows: the answer to the client, and the backend calls made
  for it. Nothing here knows what produced a flow, so two recordings of one
  platform compare as well as an old platform against a new pipeline.

  A flow is a map with:

    * `:inbound` — the exchange with the client, an `HttpExchange` or a map
      with its fields;
    * `:calls` — the backend calls, the same way, in the order they were made;
    * `:ambiguous?` — true when more than one inbound exchange claims the
      calls. Such a flow is not compared. Absent is false;
    * `:complete?` — false while calls may still arrive. Not compared
      either, since a late call would read as a missing one. Absent is true.

  Nothing is read from the database; a body kept in a file is read from the
  tenant's storage.

  ## The answer

  Two answers are compared by `ResponseDiffer`'s rules: statuses the ignore
  rules do not call one outcome are the only difference reported
  (`ResponseComparability`), and its volatile headers are left out. It is
  not called for the whole answer, because it gives one text diff for a body
  and takes two redacted values for equal: the headers and body go through
  `MessageDiffer`, which reports each field and calls `ResponseDiffer` for a
  body that is not JSON. The body is the one the client got, after a
  pipeline's rewrite. An answer that did not reach the client whole
  is not comparable. A termination alone does not say that: a refusal by the
  proxy reaches the client whole, and so does the answer a pipeline's
  On error gives when the upstream fails.

  ## The calls

  `CallPairing` pairs them and `RequestDiffer` compares each pair. A call
  without a counterpart is a difference of its own. The backends' answers
  are not compared: they are what the two flows were given, not what they
  did.

  Calls that changed places are one `:order` difference. Two calls
  that overlapped in time on the old side, or that it gave the same sequence
  number, had no order to change. Neither do two calls to one endpoint
  whose content changed: which answers to which is then a guess.

  ## Keys

  Each difference's key starts with where it is (`answer`, or the call's
  method and `EndpointTemplate`, ids replaced by `{}`) and holds no value but
  a status, so the same difference counted over many flows is one key.

  Options: `:rules`, the merged ignore rules
  (`IgnoreRuleMatcher.merge_ignore_rules/2`), which apply to requests and
  answers alike, and `:correlation_header`, the header that ties the flow
  together, left out of the comparison.
  """

  alias Alternera.Proxy.RecordedBody
  alias Alternera.Proxy.RewrittenBodies
  alias Alternera.Testing.CallPairing
  alias Alternera.Testing.Difference
  alias Alternera.Testing.EndpointTemplate
  alias Alternera.Testing.MessageDiffer
  alias Alternera.Testing.RequestDiffer
  alias Alternera.Testing.ResponseComparability, as: Comparability
  alias Alternera.Testing.ResponseDiffer

  @type flow :: %{
          required(:inbound) => map(),
          required(:calls) => [map()],
          optional(:ambiguous?) => boolean(),
          optional(:complete?) => boolean(),
          optional(atom()) => term()
        }

  @typedoc """
  One backend call: the exchanges paired, and how they compare. `endpoint` is
  what the keys of its differences start with.
  """
  @type call :: %{
          endpoint: String.t(),
          old: map() | nil,
          new: map() | nil,
          match: CallPairing.match(),
          result: Difference.result(),
          differences: [Difference.t()],
          not_comparable: [Difference.gap()]
        }

  @typedoc """
  `differences` and `not_comparable` list those of the answer, the calls and
  their order together. `reason` says why the flows were not compared at
  all, `:ambiguous` or `:incomplete`; then there is no answer and no call.
  """
  @type t :: %{
          result: Difference.result(),
          reason: :ambiguous | :incomplete | nil,
          answer: RequestDiffer.diff() | nil,
          calls: [call()],
          order: Difference.t() | nil,
          differences: [Difference.t()],
          not_comparable: [Difference.gap()]
        }

  @doc "Compares two flows. See the module doc."
  @spec diff(flow(), flow(), keyword()) :: t()
  def diff(old, new, opts \\ []) do
    case refusal(old) || refusal(new) do
      nil -> compare(old, new, opts)
      reason -> not_compared(reason)
    end
  end

  defp refusal(flow) do
    cond do
      Map.get(flow, :ambiguous?, false) -> :ambiguous
      not Map.get(flow, :complete?, true) -> :incomplete
      true -> nil
    end
  end

  defp not_compared(reason) do
    %{
      result: :not_comparable,
      reason: reason,
      answer: nil,
      calls: [],
      order: nil,
      differences: [],
      not_comparable: []
    }
  end

  defp compare(old, new, opts) do
    answer = answer(old.inbound, new.inbound, opts)

    old_calls = Enum.map(old.calls, &{&1, RequestDiffer.read(&1)})
    new_calls = Enum.map(new.calls, &{&1, RequestDiffer.read(&1)})
    pairs = CallPairing.pair(requests(old_calls), requests(new_calls))

    old_calls = List.to_tuple(old_calls)
    new_calls = List.to_tuple(new_calls)
    calls = Enum.map(pairs, &call(&1, old_calls, new_calls, opts))
    order = order(pairs, old_calls)

    differences =
      answer.differences ++ Enum.flat_map(calls, & &1.differences) ++ List.wrap(order)

    gaps = answer.not_comparable ++ Enum.flat_map(calls, & &1.not_comparable)

    %{
      result: Difference.result(differences, gaps),
      reason: nil,
      answer: answer,
      calls: calls,
      order: order,
      differences: differences,
      not_comparable: gaps
    }
  end

  defp requests(calls), do: Enum.map(calls, &elem(&1, 1))

  # -- The answer --------------------------------------------------------------

  defp answer(old, new, opts) do
    rules = Keyword.get(opts, :rules) || %{}

    outcomes =
      cond do
        not answered?(old) or not answered?(new) ->
          [{[], [Difference.gap(:answer, nil, :not_completed)]}]

        Comparability.statuses_comparable?(old.status_code, new.status_code, rules) ->
          [
            {status(old.status_code, new.status_code, true), []},
            answer_headers(old, new, rules, opts),
            MessageDiffer.body(answer_body(old), answer_body(new), rules)
          ]

        true ->
          [{status(old.status_code, new.status_code, false), []}]
      end

    outcomes |> RequestDiffer.summary() |> scoped("answer")
  end

  defp answered?(exchange),
    do: is_integer(Map.get(exchange, :status_code)) and delivered?(exchange)

  @doc """
  Whether the answer `exchange` records reached its client whole: a status
  alone does not say so, since the proxy records one for a call that failed.
  """
  @spec delivered?(map()) :: boolean()
  def delivered?(exchange) do
    case Map.get(exchange, :termination) do
      :proxy_refused ->
        true

      :upstream_aborted ->
        Map.get(exchange, :answered_by) == "pipeline" and
          Map.get(exchange, :termination_phase) != :response_body

      termination ->
        Comparability.completed?(termination)
    end
  end

  defp status(same, same, _ignored?), do: []

  defp status(old, new, ignored?) do
    [
      Difference.new(:status, nil, :changed,
        old: old,
        new: new,
        ignored?: ignored?,
        key: "status|#{old}|#{new}"
      )
    ]
  end

  defp answer_headers(old, new, rules, opts) do
    skip? = &(RequestDiffer.skip_header?(&1, opts) or ResponseDiffer.volatile_header?(&1))

    RequestDiffer.compare_headers(
      MessageDiffer.by_lower_name(Map.get(old, :response_headers)),
      MessageDiffer.by_lower_name(Map.get(new, :response_headers)),
      rules,
      skip?
    )
  end

  # The `response_*` body columns keep the upstream's body; a pipeline's
  # rewrite of it is what the client got.
  defp answer_body(exchange) do
    content_type =
      Map.get(exchange, :response_content_type) ||
        MessageDiffer.by_lower_name(Map.get(exchange, :response_headers))["content-type"]

    case RewrittenBodies.read(exchange, :response) do
      :none -> MessageDiffer.prepare_body(RecordedBody.read(exchange, :response), content_type)
      {:ok, body, type} -> MessageDiffer.prepare_body({:ok, body}, type || content_type)
      {:error, reason} -> MessageDiffer.prepare_body({:error, reason}, content_type)
    end
  end

  # -- The calls ---------------------------------------------------------------

  defp call(%{match: :missing, old: at}, old_calls, _new_calls, _opts) do
    {exchange, request} = elem(old_calls, at)
    unpaired(:missing, :removed, request, old: exchange)
  end

  defp call(%{match: :extra, new: at}, _old_calls, new_calls, _opts) do
    {exchange, request} = elem(new_calls, at)
    unpaired(:extra, :added, request, new: exchange)
  end

  defp call(%{match: match, old: old_at, new: new_at}, old_calls, new_calls, opts) do
    {old_exchange, old} = elem(old_calls, old_at)
    {new_exchange, new} = elem(new_calls, new_at)

    old
    |> RequestDiffer.compare(new, opts)
    |> scoped(endpoint(old))
    |> Map.merge(%{
      endpoint: endpoint(old),
      old: old_exchange,
      new: new_exchange,
      match: match
    })
  end

  defp unpaired(match, change, request, exchanges) do
    endpoint = endpoint(request)

    Map.merge(
      %{
        endpoint: endpoint,
        old: nil,
        new: nil,
        match: match,
        result: :different,
        differences: [Difference.new(:call, endpoint, change)],
        not_comparable: []
      },
      Map.new(exchanges)
    )
  end

  defp scoped(diff, scope) do
    %{
      diff
      | differences: Enum.map(diff.differences, &Difference.scoped(&1, scope)),
        not_comparable: Enum.map(diff.not_comparable, &Difference.scoped(&1, scope))
    }
  end

  # The method, host and path of a call, with what looks like an id replaced.
  defp endpoint(request) do
    path =
      case EndpointTemplate.derive("http://" <> request.host <> request.path) do
        nil -> request.path
        template -> Enum.map_join(template.segments, &("/" <> segment(&1)))
      end

    "#{request.method} #{request.host}#{path}"
  end

  defp segment({:literal, segment}), do: segment
  defp segment({:keyed, name}), do: name <> "({})"
  defp segment(:var), do: "{}"

  # -- Order -------------------------------------------------------------------

  # `pairs` is in the old order, so a pair changed places with a later one
  # when its new position is the higher.
  defp order(pairs, old_calls) do
    both = Enum.filter(pairs, &(&1.old != nil and &1.new != nil))

    moved =
      for first <- both,
          second <- both,
          first.old < second.old and first.new > second.new,
          not at_once?(elem(old_calls, first.old), elem(old_calls, second.old)),
          not guessed?(first, second, old_calls),
          pair <- [first, second],
          uniq: true,
          do: pair

    if moved != [] do
      name = fn %{old: at} -> old_calls |> elem(at) |> elem(1) |> endpoint() end
      endpoints = moved |> Enum.map(name) |> Enum.uniq() |> Enum.sort() |> Enum.join(", ")

      Difference.new(:order, endpoints, :changed,
        old: moved |> Enum.sort_by(& &1.old) |> Enum.map(name),
        new: moved |> Enum.sort_by(& &1.new) |> Enum.map(name)
      )
    end
  end

  defp guessed?(%{match: :closest} = first, %{match: :closest} = second, old_calls) do
    {_exchange, one} = elem(old_calls, first.old)
    {_exchange, other} = elem(old_calls, second.old)
    {one.method, one.host, one.path} == {other.method, other.host, other.path}
  end

  defp guessed?(_first, _second, _old_calls), do: false

  defp at_once?({first, first_request}, {second, second_request}) do
    same_number? =
      first_request.sequence != nil and first_request.sequence == second_request.sequence

    same_number? or overlapped?(span(first), span(second))
  end

  defp overlapped?({first_start, first_end}, {second_start, second_end}) do
    DateTime.before?(second_start, first_end) and DateTime.before?(first_start, second_end)
  end

  defp overlapped?(_first, _second), do: false

  # From the request to its answer; nil without a time.
  defp span(call) do
    with %DateTime{} = started <- Map.get(call, :requested_at) do
      case {Map.get(call, :responded_at), Map.get(call, :response_time_us)} do
        {%DateTime{} = ended, _} -> {started, ended}
        {_, us} when is_integer(us) -> {started, DateTime.add(started, us, :microsecond)}
        _ -> {started, started}
      end
    end
  end
end
