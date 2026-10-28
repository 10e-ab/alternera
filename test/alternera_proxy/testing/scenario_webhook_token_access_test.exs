defmodule AlterneraProxy.Testing.ScenarioWebhookTokenAccessTest do
  @moduledoc """
  A scenario's webhook token is enough to run it, unauthenticated, with the
  tenant's auth-profile credentials (`AlterneraProxyWeb.WebhookController`).
  Running a scenario by hand needs a test-writing role, but the token was
  readable by every member: in the scenario editor, over the JSON:API and
  over MCP. It is now visible to the roles that may run the scenario.
  """

  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Testing.Scenario

  setup do
    set_feature_flag(:scenarios_enabled, true)

    tenant = create_tenant()

    scenario =
      Scenario
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "nightly",
        steps: [],
        webhook_enabled: true
      })
      |> Ash.create!(actor: AlterneraProxy.SystemActor.new(), tenant: tenant.id)

    %{tenant: tenant, scenario: scenario}
  end

  defp token_as(role, ctx) do
    user = create_user(%{})
    create_membership(user, ctx.tenant, role)
    Ash.get!(Scenario, ctx.scenario.id, actor: user, tenant: ctx.tenant.id).webhook_token
  end

  test "a log viewer does not get the token", ctx do
    assert is_binary(ctx.scenario.webhook_token)
    assert %Ash.ForbiddenField{} = token_as("log_viewer", ctx)
  end

  test "a test admin does", ctx do
    assert token_as("test_admin", ctx) == ctx.scenario.webhook_token
  end
end
