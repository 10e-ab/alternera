defmodule AlterneraProxy.Pipelines.OuterRequestCheckTest do
  @moduledoc """
  A request body step in an outer pipeline's Before (Validate API, which
  checks the request in the request body phase) runs when an inner
  pipeline answers by itself, on a request with no body as on one with:
  the inner answer waits for the request body phase, which can still fail
  the exchange.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Runner

  @definition %{
    "name" => "Orders",
    "revision" => 1,
    "base_path" => "",
    "operations" => [
      %{
        "method" => "GET",
        "path" => "/orders",
        "parameters" => [],
        "request_body" => nil,
        "responses" => %{"200" => %{"content" => %{}, "headers" => []}}
      }
    ]
  }

  @check %{
    "id" => "check-request",
    "plugin" => "validate_api",
    "settings" => %{"api_definition" => @definition}
  }

  @respond %{
    "id" => "answer",
    "plugin" => "respond",
    "settings" => %{"status" => 200, "body" => "answered", "content_type" => "text/plain"}
  }

  defp pipeline(id, priority, sections) do
    Map.merge(
      %{id: id, name: id, priority: priority, continue: false},
      Runner.prepare(sections, %{tenant_id: "t", pipeline_id: id})
    )
  end

  defp outer,
    do:
      pipeline("outer", 10, %{
        before: [@check],
        implementation: [%{"id" => "next", "type" => "continue"}]
      })

  defp request(path),
    do: %{
      id: "exch-1",
      method: "GET",
      host: "h",
      url: "http://h" <> path,
      path: path,
      headers: %{},
      tenant_id: "t"
    }

  defp cascade(pipelines, request) do
    {request, applied} =
      Enum.reduce_while(pipelines, {request, []}, fn pipeline, {request, applied} ->
        {next, one, continue?} = Runner.cascade_step(pipeline, request)
        acc = {next, applied ++ [one]}
        if continue?, do: {:cont, acc}, else: {:halt, acc}
      end)

    Runner.finish_cascade(request, applied)
  end

  defp check(result), do: Enum.find(List.flatten(result.outcomes), &(&1.id == "check-request"))

  test "without an outer body step the inner answer stands on the head" do
    plain =
      pipeline("outer", 10, %{
        before: [],
        implementation: [%{"id" => "next", "type" => "continue"}]
      })

    inner = pipeline("inner", 100, %{implementation: [@respond]})
    {request, _applied} = cascade([plain, inner], request("/missing"))
    assert %{status: :respond} = request.pipeline_result
  end

  for {name, inner} <- [
        {"an Implementation of own steps", %{implementation: [@respond]}},
        {"a Respond in Before",
         %{before: [@respond], implementation: [%{"id" => "up", "type" => "upstream"}]}}
      ] do
    test "an inner pipeline answering with #{name} waits for the outer request check" do
      inner = pipeline("inner", 100, unquote(Macro.escape(inner)))
      {request, applied} = cascade([outer(), inner], request("/missing"))

      refute Map.has_key?(request, :pipeline_result)
      assert Runner.needs_phase?(applied, :request_body)

      result = Runner.run_body(applied, :request_body, "", nil, Runner.exchange(request))
      # Failed by the check, with the status the client gets.
      assert result.status == :error
      assert %{type: "validation", status: 404, declared_status: true} = result.error
      assert %{outcome: :failed} = check(result)
    end

    test "an inner pipeline answering with #{name} answers once the outer check passes" do
      inner = pipeline("inner", 100, unquote(Macro.escape(inner)))
      {request, applied} = cascade([outer(), inner], request("/orders"))
      refute Map.has_key?(request, :pipeline_result)

      result = Runner.run_body(applied, :request_body, "", nil, Runner.exchange(request))
      assert result.status == :respond
      assert %{status: 200, body: "answered"} = result.answer
      assert result.exchange.answered_at == "inner"
      assert %{outcome: :applied, outputs: %{"valid" => true}} = check(result)
    end
  end
end
