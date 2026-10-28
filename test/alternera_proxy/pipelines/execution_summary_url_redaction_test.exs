defmodule AlterneraProxy.Pipelines.ExecutionSummaryUrlRedactionTest do
  @moduledoc """
  A Request step's summary names the URLs it called (`calls`). When the
  execution is recorded their query is redacted as the exchange's URL is
  (`StepVars.redact_summary/2`), in the step's own entry, a later phase's
  entry and a called pipeline's entries; the executions views show them
  masked as the exchange's URL (`PipelineExecutionComponents.step_outcomes/1`).
  """
  use AlterneraProxy.DataCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.DataRedactor
  alias AlterneraProxy.Pipelines.StepVars
  alias AlterneraProxyWeb.Components.PipelineExecutionComponents

  setup do
    tenant =
      create_tenant(%{
        redaction_enabled: true,
        redact_query_params: ["sig"],
        mask_query_params: ["token"]
      })

    %{tenant: tenant}
  end

  defp call(url), do: %{exchange_id: "c1", method: "GET", url: url, status: 200, attempt: 1}

  test "the query of every call URL is redacted when the execution is recorded", %{tenant: tenant} do
    summary = %{
      steps: [
        %{
          id: "call-service",
          plugin: "request",
          outcome: :applied,
          summary: %{calls: [call("https://api.test/x?sig=s3cret&page=2")], attempts: 1},
          response_body: %{summary: %{calls: [call("https://api.test/y?sig=again")]}},
          calls: [
            %{
              id: "inner",
              plugin: "request",
              summary: %{calls: [call("https://api.test/z?sig=deep")]}
            }
          ]
        }
      ]
    }

    [entry] = StepVars.redact_summary(summary, tenant.id).steps
    redacted = DataRedactor.redacted_value()

    [own] = entry.summary.calls
    assert own.url =~ "page=2"
    refute own.url =~ "s3cret"
    assert own.url =~ URI.encode_www_form(redacted) or own.url =~ redacted

    [phase] = entry.response_body.summary.calls
    refute phase.url =~ "again"

    [inner] = entry.calls
    [deep] = inner.summary.calls
    refute deep.url =~ "deep"
  end

  test "a summary without URLs is left as it is", %{tenant: tenant} do
    summary = %{steps: [%{id: "t", plugin: "transform", summary: %{changed: true}}]}
    assert StepVars.redact_summary(summary, tenant.id) == summary
  end

  test "the executions view masks a call URL's masked query params", %{tenant: tenant} do
    steps = [
      %{
        "id" => "call-service",
        "plugin" => "request",
        "outcome" => "applied",
        "summary" => %{"calls" => [%{"url" => "https://api.test/x?token=t0k3n&page=2"}]}
      }
    ]

    html =
      render_component(&PipelineExecutionComponents.step_outcomes/1,
        id: "steps",
        steps: steps,
        vars_scope: tenant.id
      )

    refute html =~ "t0k3n"
    assert html =~ "page=2"
  end
end
