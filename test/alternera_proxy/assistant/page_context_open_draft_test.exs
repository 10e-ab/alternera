defmodule AlterneraProxy.Assistant.PageContextOpenDraftTest do
  @moduledoc """
  The page context of a Workbench tab whose document has a shared draft
  with unsaved changes: the line says so, with who is in it, and tells the
  agent to join it (an API definition's by name and kind).
  """

  # async: false — the session is registered in the application-wide registry.
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Assistant.PageContext
  alias AlterneraProxy.Editing.Session
  alias AlterneraProxy.Editing.Sessions
  alias AlterneraProxy.Pipelines.ApiDefinition

  setup do
    tenant = create_tenant()
    ada = create_user(%{name: "Ada"})
    create_membership(ada, tenant, "tenant_admin")

    {:ok, definition} =
      ApiDefinition.create(
        %{
          tenant_id: tenant.id,
          name: "Shop",
          namespace: "shop",
          hosts: [],
          source: "openapi: 3.1.0\ninfo: {title: Shop, version: '1'}\npaths: {}\n"
        },
        actor: ada,
        tenant: tenant.id
      )

    key = Sessions.key(tenant.id, :api_definition, definition.id)

    on_exit(fn ->
      if pid = Sessions.lookup(key),
        do: DynamicSupervisor.terminate_child(AlterneraProxy.Editing.SessionSupervisor, pid)
    end)

    %{tenant: tenant, ada: ada, definition: definition, key: key}
  end

  defp line(ctx) do
    %{
      tenant_id: ctx.tenant.id,
      workbench_tab: "api-definition:#{ctx.tenant.id}:#{ctx.definition.id}"
    }
    |> PageContext.new()
    |> PageContext.api_message("hi")
  end

  test "names the definition, and says nothing of a draft without changes", ctx do
    message = line(ctx)
    assert message =~ "API definition Shop (get_api_definition name = Shop)"
    refute message =~ "unsaved changes"
  end

  test "a draft with unsaved changes: join it, kind api_definition, as text", ctx do
    {:ok, pid} = Sessions.open(ctx.key)
    {:ok, client, _snap} = Session.join(pid, ctx.ada)

    {:ok, _rev} =
      Session.apply(pid, client, %{
        "type" => "set_field",
        "field" => "description",
        "value" => "x"
      })

    message = line(ctx)
    assert message =~ "shared draft with unsaved changes (in it: Ada)"

    assert message =~
             "join_editing_session (kind api_definition, document_id #{ctx.definition.id}, text: true)"
  end
end
