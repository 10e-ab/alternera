defmodule Alternera.Mcp.EditingToolsApiDefinitionTest do
  @moduledoc """
  The MCP editing tools on an API definition's draft
  (`Editing.Kinds.ApiDefinition`): an agent joins it as text, sets the
  text, the person in the tab sees it, and the save goes through the
  session; a save around the draft (`save_api_definition`) is refused while
  someone has unsaved changes in it.
  """

  # Each test's editing sessions are keyed by its own tenant and stopped
  # when it exits, so the application's registry and supervisor are
  # shared without one test seeing another's.
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Editing.Session
  alias Alternera.Editing.Sessions
  alias Alternera.Mcp.ApiDefinitionTools
  alias Alternera.Mcp.EditingTools
  alias Alternera.Pipelines.ApiDefinition
  alias Alternera.SystemActor

  @source """
  openapi: 3.1.0
  info: {title: Shop, version: "1"}
  paths: {}
  """

  setup do
    tenant = create_tenant(%{name: "API drafts #{System.unique_integer([:positive])}"})
    ada = create_user(%{name: "Ada"})
    create_membership(ada, tenant, "tenant_admin")
    bob = create_user(%{name: "Bob"})
    create_membership(bob, tenant, "tenant_admin")

    {:ok, definition} =
      ApiDefinition.create(
        %{tenant_id: tenant.id, name: "Shop", namespace: "shop", hosts: [], source: @source},
        actor: ada,
        tenant: tenant.id
      )

    key = Sessions.key(tenant.id, :api_definition, definition.id)

    on_exit(fn ->
      if pid = Sessions.lookup(key),
        do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
    end)

    %{tenant: tenant, ada: ada, bob: bob, definition: definition, key: key}
  end

  defp agent(user),
    do: %{
      user
      | __metadata__:
          Map.put(user.__metadata__ || %{}, :api_key, %{role: :tenant_admin, name: "dev-agent"})
    }

  defp call(module \\ EditingTools, action, args, actor, tenant) do
    module
    |> Ash.ActionInput.for_action(action, args, actor: actor, tenant: tenant.id)
    |> Ash.run_action()
    |> case do
      {:ok, result} -> {:ok, result}
      {:error, error} -> {:error, Exception.message(error)}
    end
  end

  test "an agent joins as text, sets it, and the save goes through the session", ctx do
    {:ok, pid} = Sessions.open(ctx.key)
    {:ok, ada_participant, _snap} = Session.join(pid, ctx.ada)

    # Ada has an unsaved change: the agent's save around the draft is refused.
    {:ok, _rev} =
      Session.apply(pid, ada_participant, %{
        "type" => "set_field",
        "field" => "description",
        "value" => "Ada's"
      })

    assert {:error, message} =
             call(
               ApiDefinitionTools,
               :save_api_definition,
               %{name: "Shop", source: @source <> "# mine\n"},
               agent(ctx.bob),
               ctx.tenant
             )

    assert message =~ "editing_session_open"
    assert message =~ "API definition"

    assert {:ok, joined} =
             call(
               :join_editing_session,
               %{kind: "api_definition", document_id: ctx.definition.id, text: true},
               agent(ctx.bob),
               ctx.tenant
             )

    assert joined["text"] == @source
    assert joined["document"]["description"] == "Ada's"
    refute Map.has_key?(joined["document"], "source")

    text = @source <> "# from the agent\n"

    assert {:ok, %{"changes" => 1, "errors" => %{}}} =
             call(
               :apply_editing_text,
               %{token: joined["token"], text: text},
               agent(ctx.bob),
               ctx.tenant
             )

    assert Session.snapshot(pid).document["source"] == text

    assert {:ok, %{"api_definition_id" => _id}} =
             call(:commit_editing_session, %{token: joined["token"]}, agent(ctx.bob), ctx.tenant)

    saved =
      Ash.get!(ApiDefinition, ctx.definition.id, actor: SystemActor.new(), tenant: ctx.tenant.id)

    assert saved.source == text
    assert saved.description == "Ada's"
  end

  test "list_editing_sessions names an API definition's draft", ctx do
    {:ok, pid} = Sessions.open(ctx.key)
    {:ok, _participant, _snap} = Session.join(pid, ctx.ada)

    assert {:ok, %{"sessions" => [session]}} =
             call(:list_editing_sessions, %{kind: "api_definition"}, agent(ctx.bob), ctx.tenant)

    assert session["kind"] == "api_definition"
    assert session["name"] == "Shop"
  end
end
