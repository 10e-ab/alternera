defmodule AlterneraProxyWeb.Components.PipelineStepContextDisplayTest do
  @moduledoc """
  The context a step wrote (spec 063, T047) as `step_outcomes/1` shows it:
  under the step, each as `context.<name>`, folded and masked as its
  variables are.
  """
  # async: false — the masking settings are read from the application-wide cache.
  use AlterneraProxy.DataCase, async: false

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.SettingsCache
  alias AlterneraProxyWeb.Components.PipelineExecutionComponents

  setup do
    tenant =
      create_tenant()
      |> Ash.Changeset.for_update(:update, %{mask_headers: ["token"]}, authorize?: false)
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

  test "the context written is listed as context.<name>, a JSON value folded, masked", ctx do
    steps = [
      %{
        "id" => "request-id",
        "plugin" => "script",
        "outcome" => "applied",
        "context" => %{
          "request_id" => "abc-1",
          "doc" => %{"items" => [1, 2]},
          "token" => "t-1"
        }
      }
    ]

    doc = render_steps(steps, ctx.tenant.id)

    assert text(doc, "#s-1-context span[data-context='context.request_id']") =~
             "context.request_id = abc-1"

    assert Enum.count(LazyHTML.query(doc, "#s-1-context details[data-context='context.doc']")) ==
             1

    token = text(doc, "#s-1-context [data-context='context.token']")
    assert token =~ "context.token"
    refute token =~ "t-1"
  end

  test "a step that wrote no context has no line" do
    doc = render_steps([%{"plugin" => "transform", "outcome" => "applied"}], nil)
    assert Enum.empty?(LazyHTML.query(doc, "#s-1-context"))
  end
end
