defmodule AlterneraProxyWeb.Components.PipelineStepOutputsDisplayTest do
  @moduledoc """
  A step's outputs (`Pipelines.StepOutputs`) as `step_outcomes/1` shows
  them: beside its variables, folded the same way, masked as values with
  the `headers` output's entries masked each as its header; and the
  preview's saved-output line saying when a replayed call left no body.
  """
  # async: false — the masking settings are read from the application-wide cache.
  use AlterneraProxy.DataCase, async: false

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.SettingsCache
  alias AlterneraProxyWeb.Components.PipelineExecutionComponents
  alias AlterneraProxyWeb.PipelinesLive.PreviewPanel

  setup do
    tenant =
      create_tenant()
      |> Ash.Changeset.for_update(:update, %{mask_headers: ["token", "authorization"]},
        authorize?: false
      )
      |> Ash.update!(authorize?: false)

    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    {:ok, tenant: tenant}
  end

  defp render_steps(steps, scope) do
    render_component(&PipelineExecutionComponents.step_outcomes/1,
      id: "s",
      steps: steps,
      vars_scope: scope
    )
    |> LazyHTML.from_fragment()
  end

  defp text(doc, selector), do: doc |> LazyHTML.query(selector) |> LazyHTML.text()

  test "outputs are listed, a JSON value folded, the headers masked as headers", ctx do
    steps = [
      %{
        "id" => "langs",
        "plugin" => "request",
        "outcome" => "applied",
        "outputs" => %{
          "status" => 200,
          "body" => %{"items" => [1, 2]},
          "headers" => %{"token" => "t-1", "etag" => "v1"}
        }
      }
    ]

    doc = render_steps(steps, ctx.tenant.id)

    assert text(doc, "#s-1-outputs span[data-output='status']") =~ "status = 200"
    assert Enum.count(LazyHTML.query(doc, "#s-1-outputs details[data-output='body']")) == 1
    headers = text(doc, "#s-1-outputs [data-output='headers']")
    assert headers =~ "v1"
    refute headers =~ "t-1"
  end

  test "a header map shows in the monitor's header list, masked as the monitor masks", ctx do
    steps = [
      %{
        "id" => "call",
        "plugin" => "request",
        "outcome" => "applied",
        # A variable the step wrote from the response's headers.
        "header_vars" => %{"resp_headers" => "*"},
        "vars" => %{"resp_headers" => %{"Authorization" => "Bearer s3cret", "etag" => "v2"}},
        "outputs" => %{
          "headers" => %{"authorization" => "Bearer s3cret", "etag" => "v1", "via" => ["a", "b"]}
        }
      }
    ]

    doc = render_steps(steps, ctx.tenant.id)

    folded = LazyHTML.query(doc, "#s-1-outputs details[data-output='headers']")
    assert LazyHTML.attribute(folded, "data-output-kind") == ["headers"]
    assert text(doc, "#s-1-outputs [data-output='headers'] summary") =~ "3 headers"

    # `details_kv_list/1`'s rows: the masked value is the mask token, in
    # the monitor's red; the others as they are, a repeated one per value.
    rows = LazyHTML.query(doc, "#s-1-outputs [data-output='headers'] [data-kv-list]")
    assert Enum.count(rows) == 1
    shown = text(doc, "#s-1-outputs [data-output='headers'] dl")
    refute shown =~ "s3cret"
    assert shown =~ AlterneraProxy.DataMasker.mask_value()
    assert shown =~ "v1"

    masked =
      doc
      |> LazyHTML.query("#s-1-outputs [data-output='headers'] dd[data-kv-value]")
      |> Enum.filter(&(LazyHTML.text(&1) == AlterneraProxy.DataMasker.mask_value()))

    assert [cell] = masked
    assert LazyHTML.attribute(cell, "class") |> hd() =~ "text-red-600"

    assert doc
           |> LazyHTML.query("#s-1-outputs [data-output='headers'] dd[data-kv-value]")
           |> Enum.map(&LazyHTML.text/1)
           |> Enum.filter(&(&1 in ["a", "b"])) == ["a", "b"]

    # The variable holding the response's headers: the same list, masked
    # by name whatever its case.
    var = LazyHTML.query(doc, "#s-1-vars details[data-var='resp_headers']")
    assert LazyHTML.attribute(var, "data-var-kind") == ["headers"]
    refute text(doc, "#s-1-vars [data-var='resp_headers']") =~ "s3cret"
    assert text(doc, "#s-1-vars [data-var='resp_headers'] dl") =~ "v2"
  end

  test "no outputs, no line; unmasked as they come without a scope" do
    doc = render_steps([%{"plugin" => "transform", "outcome" => "applied"}], nil)
    assert Enum.empty?(LazyHTML.query(doc, "#s-1-outputs"))

    doc =
      render_steps(
        [%{"plugin" => "script", "outcome" => "applied", "outputs" => %{"body" => "hi"}}],
        nil
      )

    assert text(doc, "#s-1-outputs [data-output='body']") =~ "body = hi"
  end

  test "the saved-output line says when the replay left no body" do
    ids = %{line: "line", stale_reason: "stale", exchange: "ex", dropped: "dropped"}

    doc =
      render_component(&PreviewPanel.saved_output/1,
        ids: ids,
        saved: %{status: 200, source: "run", body_output: false}
      )
      |> LazyHTML.from_fragment()

    assert text(doc, "#line-no-body") =~ "read no body"

    without =
      render_component(&PreviewPanel.saved_output/1,
        ids: ids,
        saved: %{status: 200, source: "run"}
      )
      |> LazyHTML.from_fragment()

    assert Enum.empty?(LazyHTML.query(without, "#line-no-body"))
  end
end
