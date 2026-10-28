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
      `store_writes` beside it for those two assertion types.

  Ignored body paths (`global_ignore_fields`) drop fields that change on
  every run from both sides of every body comparison.
  """

  alias AlterneraProxy.Testing.Assertions.Evaluator
  alias AlterneraProxy.Testing.Assertions.IgnoreFields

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
      store_writes: Map.get(observed, :store_writes) || []
    }
  end

  defp decode_query(nil), do: %{}
  defp decode_query(""), do: %{}

  defp decode_query(query) do
    URI.decode_query(query)
  rescue
    _malformed -> %{}
  end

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
       when type in ["request_body", "response_body"] do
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
