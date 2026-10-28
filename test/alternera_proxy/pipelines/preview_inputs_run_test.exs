defmodule AlterneraProxy.Pipelines.PreviewInputsRunTest do
  @moduledoc """
  `Preview.run/3` with `:inputs` (`Pipelines.PreviewInputs`): the variables
  the outer pipelines set reach the steps from the start, and those the
  inner pipelines set are put in at a Continue, before After, which a
  pipeline previewed alone would otherwise never see. An Upstream, or an
  answer the request side gave, never reached inner pipelines, so they get
  none.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.Preview

  @tenant "00000000-0000-0000-0000-000000000000"

  defp exchange do
    %{
      id: "019a0000-0000-7000-8000-000000000001",
      tenant_id: @tenant,
      method: "GET",
      url: "https://api.example.com/health",
      request_headers: %{"accept" => "application/json"},
      status_code: 200,
      response_headers: %{"content-type" => "application/json"},
      response_text_body: ~s({})
    }
  end

  defp pipeline(sections) do
    Map.merge(
      %{
        id: "p",
        name: "health",
        tenant_id: @tenant,
        host_pattern: "api.example.com",
        conditions: [],
        before: [],
        implementation: [],
        after: [],
        on_error: []
      },
      sections
    )
  end

  # A Script step copying variable `name` to header `x-<name>` of `side`.
  defp copy_var(id, name, side) do
    %{
      "id" => id,
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" => "return vars.#{name}",
        "target" => %{"in" => "#{side}_headers", "name" => "x-#{name}"}
      }
    }
  end

  defp continue, do: %{"id" => "continue", "plugin" => "continue", "settings" => %{}}
  defp upstream, do: %{"id" => "upstream", "plugin" => "upstream", "settings" => %{}}

  defp run(pipeline, inputs),
    do:
      Preview.run(pipeline, exchange(),
        body_transformations_enabled: true,
        body_cap: 10_000,
        inputs: inputs
      )

  defp response_header(result, name), do: get_in(result, [:response, :after, :headers, name])
  defp request_header(result, name), do: get_in(result, [:request, :after, :headers, name])

  test "the start variables reach the request side" do
    result =
      run(
        pipeline(%{
          before: [copy_var("id", "request_id", "request")],
          implementation: [continue()]
        }),
        %{start: %{"request_id" => "r-1"}, inner: %{}}
      )

    assert request_header(result, "x-request_id") == "r-1"
  end

  test "the inner variables are put in at the Continue, before After" do
    result =
      run(
        pipeline(%{
          before: [copy_var("before-health", "health", "request")],
          implementation: [continue()],
          after: [copy_var("after-health", "health", "response")]
        }),
        %{start: %{}, inner: %{"health" => "up"}}
      )

    # Before ran before the inner pipelines: it did not see it.
    assert request_header(result, "x-health") == nil
    assert response_header(result, "x-health") == "up"
  end

  test "an Upstream never reached inner pipelines: no inner variables" do
    result =
      run(
        pipeline(%{implementation: [upstream()], after: [copy_var("h", "health", "response")]}),
        %{start: %{}, inner: %{"health" => "up"}}
      )

    assert response_header(result, "x-health") == nil
  end

  test "without inputs the preview runs as before" do
    result =
      Preview.run(
        pipeline(%{implementation: [continue()], after: [copy_var("h", "health", "response")]}),
        exchange()
      )

    assert response_header(result, "x-health") == nil
  end
end
