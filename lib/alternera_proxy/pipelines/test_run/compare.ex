defmodule AlterneraProxy.Pipelines.TestRun.Compare do
  @moduledoc """
  A pipeline test's expectations against what its run observed (spec 067,
  research R13), and the expectations a run's result makes (the snapshot
  saving takes).

  Expectations are an `Testing.Assertions.Evaluator` tree. The run's
  observations are handed to it as a mock's are:

    * the request as the pipelines sent it upstream is the `request`, so
      `request_method`, `request_url`, `request_header`, `request_query`
      and `request_body` check it;
    * what the client got is the `response` (`status_code`,
      `response_header`, `response_body`), with `answered_by` and
      `store_writes` beside it for those two assertion types;
    * a call test's call (`TestRun`'s observed `call`) is the response's
      `call`, which `call_outcome` and `call_result` check; the request
      checks read the request as the call left it;
    * the step assertions (`step_called`, `step_outcome`, `step_summary`,
      and a spy's `step_input` and `step_output`) name a step and read
      `pipeline_steps`, every step outcome of the run (`Assertions.StepRuns`).

  Ignored body paths (`global_ignore_fields`) drop fields that change on
  every run from both sides of every body comparison.
  """

  alias AlterneraProxy.Testing.Assertions.CallResultAssertion
  alias AlterneraProxy.Testing.Assertions.Evaluator
  alias AlterneraProxy.Testing.Assertions.IgnoreFields
  alias AlterneraProxy.Testing.Assertions.StepSpyAssertion

  @doc """
  `{:passed, results}` or `{:failed, results, failed}`, where `failed`
  lists each failing assertion: `%{id, type, expected, actual, reason}`,
  and a body's with `paths`, the JSON paths on which the two bodies
  disagree (`IgnoreFields.suggest/2`; `[]` when either is not JSON).
  `ignore` is a list of body path patterns (`IgnoreFields.apply_global/2`).
  """
  @spec compare(map(), map(), [map() | String.t()] | nil) ::
          {:passed, map()} | {:failed, map(), [map()]}
  def compare(expectations, observed, ignore \\ []) do
    {status, results} =
      Evaluator.evaluate(expectations, request(observed), response(observed),
        global_ignore_fields: ignore || []
      )

    case status do
      :success -> {:passed, results}
      :failure -> {:failed, results, failed(results, IgnoreFields.paths(ignore))}
    end
  end

  defp request(%{upstream_request: %{} = sent}) do
    uri = URI.parse(sent.url || "")

    %{
      method: sent.method,
      url: sent.url,
      headers: sent.headers || %{},
      query_string: uri.query || "",
      query_params: decode_query(uri.query),
      body: sent.body
    }
  end

  defp request(_observed), do: %{}

  defp response(observed) do
    answer = Map.get(observed, :response) || %{}

    %{
      status: Map.get(answer, :status),
      headers: Map.get(answer, :headers) || %{},
      response_text_body: Map.get(answer, :body),
      answered_by: Map.get(observed, :answered_by),
      # A call test's call (`call_outcome`, `call_result`).
      call: Map.get(observed, :call),
      store_writes: Map.get(observed, :store_writes) || [],
      pipeline_steps: Map.get(observed, :pipeline_steps) || %{}
    }
  end

  defp decode_query(nil), do: %{}
  defp decode_query(""), do: %{}

  defp decode_query(query) do
    URI.decode_query(query)
  rescue
    _malformed -> %{}
  end

  @doc """
  How each assertion in `results` (`compare/3`'s) went, by its id, leaving
  out the disabled: `%{passed, actual, reason}`, `actual` nil where the
  assertion reports none.
  """
  @spec results(map() | nil) :: %{String.t() => map()}
  def results(%{} = group) do
    own =
      for %{} = assertion <- Map.get(group, :assertions, []),
          not Map.get(assertion, :skipped, false),
          id = Map.get(assertion, :assertion_id),
          id != nil,
          into: %{} do
        {id,
         %{
           passed: Map.get(assertion, :passed) == true,
           actual: Map.get(assertion, :actual, detail_actual(assertion[:details])),
           reason: Map.get(assertion, :reason)
         }}
      end

    group
    |> Map.get(:groups, [])
    |> Enum.reduce(own, &Map.merge(&2, results(&1)))
  end

  def results(_none), do: %{}

  # A passed assertion's details are its own: a step's a map, others a line.
  defp detail_actual(%{actual: actual}), do: actual
  defp detail_actual(_other), do: nil

  @doc "Every assertion of a tree, its groups' too."
  @spec all_assertions(map() | nil) :: [map()]
  def all_assertions(%{} = group) do
    List.wrap(group["assertions"]) ++
      Enum.flat_map(List.wrap(group["groups"]), &all_assertions/1)
  end

  def all_assertions(_none), do: []

  @step_types ~w(step_called step_outcome step_summary step_input step_output)
  @spy_types ~w(step_input step_output)

  @doc "Whether `assertion` names a step of the run."
  @spec step_assertion?(map()) :: boolean()
  def step_assertion?(%{"type" => type}), do: type in @step_types
  def step_assertion?(_assertion), do: false

  @doc "The step assertions in `expectations`, its groups' too, in order."
  @spec step_assertions(term()) :: [map()]
  def step_assertions(%{} = group) do
    Enum.filter(List.wrap(group["assertions"]), &step_assertion?/1) ++
      Enum.flat_map(List.wrap(group["groups"]), &step_assertions/1)
  end

  def step_assertions(_other), do: []

  @doc """
  The expectations of `snapshot/1` for `observed`, keeping the step
  assertions of `expectations`: a person wrote those, a run's result holds
  nothing that could stand in for them, but for the expected value of a
  spy's equality row that fails (`StepSpyAssertion.renewed/2`). Take result
  as expectations and Accept new result go through here.
  """
  @spec retake(term(), map()) :: map()
  def retake(expectations, observed) do
    kept = expectations |> step_assertions() |> Enum.map(&renewed(&1, observed))
    Map.update!(snapshot(observed), "assertions", &(&1 ++ kept))
  end

  @doc """
  `expectations` with only the row `id` taken from `observed`, as `retake/2`
  would take it, dropped when its header is gone from `observed`; nil when
  that row holds no one value `observed` can give it.
  """
  @spec retake_row(map(), String.t(), map()) :: map() | nil
  def retake_row(expectations, id, observed) do
    with %{} = row <- expectations |> all_assertions() |> Enum.find(&(&1["id"] == id)),
         taken when taken != nil <- taken_row(row, observed) do
      put_row(expectations, id, taken)
    else
      nil -> nil
    end
  end

  defp taken_row(%{"type" => type} = row, observed) when type in @spy_types do
    case StepSpyAssertion.renewed(row, observed) do
      ^row -> nil
      renewed -> renewed
    end
  end

  defp taken_row(%{"operator" => "equals"} = row, observed) do
    observed
    |> snapshot()
    |> Map.fetch!("assertions")
    |> Enum.find(&(row_key(&1) == row_key(row)))
    |> case do
      nil -> if row["header_name"], do: :gone
      taken -> Map.merge(row, Map.drop(taken, ~w(id enabled description)))
    end
  end

  defp taken_row(_row, _observed), do: nil

  defp row_key(row), do: {row["type"], String.downcase(row["header_name"] || "")}

  defp put_row(group, id, taken) do
    group
    |> Map.update("assertions", [], fn rows ->
      Enum.flat_map(rows, fn
        %{"id" => ^id} -> if taken == :gone, do: [], else: [taken]
        row -> [row]
      end)
    end)
    |> Map.update("groups", [], fn groups -> Enum.map(groups, &put_row(&1, id, taken)) end)
  end

  defp renewed(%{"type" => type} = row, observed) when type in ["step_input", "step_output"],
    do: StepSpyAssertion.renewed(row, observed)

  defp renewed(row, _observed), do: row

  defp failed(%{} = group, ignored) do
    own =
      for %{passed: false, type: :assertion} = assertion <- Map.get(group, :assertions, []) do
        %{
          id: Map.get(assertion, :assertion_id),
          type: assertion.assertion_type,
          expected: Map.get(assertion, :expected),
          actual: Map.get(assertion, :actual),
          reason: Map.get(assertion, :reason)
        }
        |> with_paths(ignored)
      end

    own ++ Enum.flat_map(Map.get(group, :groups, []), &failed(&1, ignored))
  end

  # Where two bodies disagree, without the paths the tenant ignores: the
  # comparison dropped those already.
  defp with_paths(%{type: type} = failure, ignored)
       when type in ["request_body", "response_body", "call_result"] do
    ignore = Enum.join(ignored, ",")

    paths =
      case {decoded(failure.expected), decoded(failure.actual)} do
        {{:ok, expected}, {:ok, actual}} ->
          IgnoreFields.suggest(
            IgnoreFields.strip(expected, ignore),
            IgnoreFields.strip(actual, ignore)
          )

        _not_json ->
          []
      end

    Map.put(failure, :paths, paths)
  end

  defp with_paths(failure, _ignored), do: failure

  defp decoded(body) when is_binary(body), do: Jason.decode(body)
  defp decoded(body) when is_map(body) or is_list(body), do: {:ok, body}
  defp decoded(_body), do: :error

  @doc """
  The expectations that hold exactly for `observed`: which pipeline
  answered or forwarded, the request sent upstream (method, URL, every
  header, the body), what the client got (status, every header, the
  body) and every store write. Saving a test, and Accept new result, take
  them; ignore rules then leave out what changes on every run.
  """
  @spec snapshot(map()) :: map()
  def snapshot(%{call: %{outcome: _} = call} = observed) do
    assertions =
      List.flatten([
        outcome(call),
        returned(call),
        if(call.outcome == :answered, do: answered(Map.get(observed, :response)), else: []),
        changed(Map.get(call, :given), Map.get(observed, :upstream_request)),
        writes(Map.get(observed, :store_writes) || [])
      ])

    %{"combinator" => "and", "enabled" => true, "assertions" => assertions, "groups" => []}
  end

  def snapshot(observed) do
    assertions =
      List.flatten([
        answered_by(observed),
        sent(Map.get(observed, :upstream_request)),
        answered(Map.get(observed, :response)),
        writes(Map.get(observed, :store_writes) || [])
      ])

    %{"combinator" => "and", "enabled" => true, "assertions" => assertions, "groups" => []}
  end

  defp answered_by(%{answered_by: %{pipeline_id: id, kind: kind} = by}) do
    [
      assertion("answered_by", "equals", %{
        "pipeline_id" => to_string(id),
        "pipeline_name" => Map.get(by, :pipeline_name),
        "kind" => to_string(kind)
      })
    ]
  end

  defp answered_by(_observed), do: []

  # A call test's: how the call ended, what it returned, and what it did
  # to the request it was given (only what it changed: the rest is the
  # test's own input).
  defp outcome(%{outcome: :failed} = call) do
    type = get_in(call, [:error, :type])

    [
      assertion("call_outcome", "equals", %{"value" => "failed"})
      |> then(&if(is_binary(type), do: Map.put(&1, "error_type", type), else: &1))
    ]
  end

  defp outcome(%{outcome: outcome}),
    do: [assertion("call_outcome", "equals", %{"value" => to_string(outcome)})]

  defp returned(%{outcome: :returned, result: result}) when result not in [nil, ""] do
    [
      assertion("call_result", "equals", %{
        "value" => CallResultAssertion.text(result),
        "normalize_json" => not is_binary(result)
      })
    ]
  end

  defp returned(_call), do: []

  defp changed(%{} = given, %{} = left) do
    given_headers = Map.new(given.headers, fn {name, value} -> {String.downcase(name), value} end)

    [
      if(left.method != given.method,
        do: assertion("request_method", "equals", %{"value" => left.method}),
        else: []
      ),
      if(left.url != given.url,
        do: assertion("request_url", "equals", %{"value" => left.url}),
        else: []
      ),
      headers(
        "request_header",
        Enum.reject(left.headers || %{}, fn {name, value} ->
          Map.get(given_headers, String.downcase(to_string(name))) == value
        end)
      ),
      removed(given_headers, left.headers || %{}),
      if((left.body || "") != given.body,
        do: body("request_body", left.body, header(left.headers, "content-type")),
        else: []
      )
    ]
  end

  defp changed(_given, _left), do: []

  # The headers the test gave that the call removed, each checked absent.
  defp removed(given_headers, left_headers) do
    left = MapSet.new(left_headers, fn {name, _value} -> String.downcase(to_string(name)) end)

    given_headers
    |> Map.keys()
    |> Enum.reject(&MapSet.member?(left, &1))
    |> Enum.sort()
    |> Enum.map(&assertion("request_header", "absent", %{"header_name" => &1}))
  end

  defp sent(nil), do: []

  defp sent(%{} = sent) do
    [
      assertion("request_method", "equals", %{"value" => sent.method}),
      assertion("request_url", "equals", %{"value" => sent.url}),
      headers("request_header", sent.headers),
      body("request_body", sent.body, header(sent.headers, "content-type"))
    ]
  end

  defp answered(nil), do: []

  defp answered(%{} = answer) do
    [
      assertion("status_code", "equals", %{"value" => answer.status}),
      headers("response_header", answer.headers),
      body("response_body", answer.body, header(answer.headers, "content-type"))
    ]
  end

  defp writes([]), do: []

  defp writes(writes) do
    value =
      Enum.map(writes, fn write ->
        %{
          "store" => write.store,
          "key" => write.key,
          "value" => write.value,
          "deleted" => write.deleted
        }
      end)

    [assertion("store_writes", "equals", %{"value" => value})]
  end

  defp headers(type, headers) do
    headers
    |> Kernel.||(%{})
    |> Enum.sort_by(fn {name, _value} -> String.downcase(to_string(name)) end)
    |> Enum.map(fn {name, value} ->
      assertion(type, "equals", %{
        "header_name" => String.downcase(to_string(name)),
        "value" => to_string(value)
      })
    end)
  end

  defp body(_type, body, _content_type) when body in [nil, ""], do: []

  # Compared as JSON (key order and spacing aside) only when the body is
  # JSON: a type that says JSON over a body that is not would fail its own
  # snapshot.
  defp body(type, body, content_type) do
    json? =
      is_binary(content_type) and String.contains?(String.downcase(content_type), "json") and
        match?({:ok, _}, Jason.decode(body))

    [assertion(type, "equals", %{"value" => body, "normalize_json" => json?})]
  end

  defp assertion(type, operator, fields) do
    Map.merge(
      %{
        "id" => Ecto.UUID.generate(),
        "type" => type,
        "operator" => operator,
        "enabled" => true
      },
      fields
    )
  end

  defp header(headers, name) do
    Enum.find_value(headers || %{}, fn {key, value} ->
      if String.downcase(to_string(key)) == name, do: value
    end)
  end
end
