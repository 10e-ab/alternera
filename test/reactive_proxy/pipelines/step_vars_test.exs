defmodule ReactiveProxy.Pipelines.StepVarsTest do
  @moduledoc """
  A step's variables are treated like headers named after them: the
  tenant's header redaction applies when the execution is recorded, its
  header masking when they are shown, and `step_outcomes/1` lists them
  after the step's last phase that wrote them.
  """
  # async: false — the settings are read from the application-wide cache.
  use ReactiveProxy.DataCase, async: false

  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.DataRedactor
  alias ReactiveProxy.Pipelines.StepVars
  alias ReactiveProxy.SettingsCache
  alias ReactiveProxyWeb.Components.PipelineExecutionComponents

  setup do
    tenant =
      create_tenant()
      |> Ash.Changeset.for_update(
        :update,
        %{mask_headers: ["token"], redaction_enabled: true, redact_headers: ["secret"]},
        authorize?: false
      )
      |> Ash.update!(authorize?: false)

    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    {:ok, tenant: tenant}
  end

  test "recorded: a variable named like a redacted header is redacted, in every phase", ctx do
    summary = %{
      steps: [
        %{vars: %{"secret" => "s3cr3t", "user" => "ann"}},
        %{response_body: %{vars: %{"Secret" => %{"a" => 1}}}}
      ]
    }

    %{steps: [first, second]} = StepVars.redact_summary(summary, ctx.tenant.id)
    assert first.vars == %{"secret" => DataRedactor.redacted_value(), "user" => "ann"}
    assert second.response_body.vars["Secret"] == DataRedactor.redacted_value()
  end

  test "shown: a masked name's value is masked, a JSON value is JSON text", ctx do
    shown = StepVars.shown(%{"token" => "t", "ids" => [1, 2]}, ctx.tenant.id, ctx.tenant.id)
    assert shown["ids"] == "[1,2]"
    refute shown["token"] == "t"
    assert StepVars.shown(%{"token" => "t"}, ctx.tenant.id, :unmasked)["token"] == "t"
  end

  test "step_outcomes/1 lists the variables after the step's last phase, masked", ctx do
    steps = [
      %{
        "plugin" => "transform",
        "outcome" => "applied",
        "vars" => %{"token" => "t-1"},
        "response" => %{"outcome" => "applied", "vars" => %{"token" => "t-2", "n" => 3}}
      }
    ]

    html =
      render_component(&PipelineExecutionComponents.step_outcomes/1,
        id: "s",
        steps: steps,
        vars_scope: ctx.tenant.id
      )

    doc = LazyHTML.from_fragment(html)
    assert doc |> LazyHTML.query("#s-1-vars [data-var='n']") |> LazyHTML.text() =~ "n = 3"
    token = doc |> LazyHTML.query("#s-1-vars [data-var='token']") |> LazyHTML.text()
    refute token =~ "t-2"
    refute token =~ "t-1"
  end
end
