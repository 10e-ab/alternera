defmodule AlterneraProxyWeb.PipelinesLive.FlowLinkedCopyTest do
  @moduledoc """
  The flow's preview once the pipeline's linked exchange is no longer
  stored: it runs on the pipeline's copy of it (`linked_exchange_snapshot`,
  `PreviewSetup.load/5`), as the editor's preview does, so Configuration's
  live preview and Preview still show what the steps do.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.Repo

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "u#{System.unique_integer([:positive])}@example.com",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    linked =
      HttpExchange
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        method: "GET",
        url: "https://copy.example.test/items",
        status_code: 200,
        client_ip: "127.0.0.1",
        request_headers: %{"x-trace" => "abc"},
        response_headers: %{"content-type" => "application/json"},
        response_text_body: ~s({"items":[{"id":1}]}),
        response_body_size: 20,
        response_storage_type: :inline_text,
        response_content_type: "application/json",
        requested_at: DateTime.utc_now()
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Copy #{System.unique_integer([:positive])}",
          host_pattern: "copy.example.test",
          priority: 100,
          enabled: true,
          source_exchange_id: linked.id,
          before: [
            %{
              "id" => "tag",
              "plugin" => "rewrite",
              "settings" => %{
                "rewrites" => [%{"type" => "headers", "set" => %{"X-Copy" => "yes"}}]
              }
            }
          ],
          implementation: [%{"id" => "upstream", "plugin" => "upstream"}]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    Repo.query!("DELETE FROM http_exchanges WHERE tenant_id = $1 AND id = $2", [
      Ecto.UUID.dump!(tenant.id),
      Ecto.UUID.dump!(linked.id)
    ])

    {:ok, conn: log_in_user(conn, user), pipeline: pipeline}
  end

  test "Configuration previews on the copy of the gone linked exchange",
       %{conn: conn, pipeline: pipeline} do
    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")

    assert has_element?(view, "#pipeline-flow-preview-bar", "Linked exchange · copy from")
    assert has_element?(view, ~s|[data-flow-node="before/0"] .ap-pill|, "applied")

    render_hook(view, "select_node", %{"path" => "before/0"})
    assert has_element?(view, "#pipeline-flow-live #pipeline-flow-preview-changes", "X-Copy")
  end

  test "Preview runs on the copy too", %{conn: conn, pipeline: pipeline} do
    {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
    view |> element("#pipeline-flow-mode [phx-value-tab='preview']") |> render_click()

    render_hook(view, "select_node", %{"path" => "before/0"})
    assert has_element?(view, "#pipeline-flow-preview-changes", "X-Copy")
  end
end
