defmodule AlterneraProxyWeb.PipelinesLive.EditorLinkedExchangeCopyTest do
  @moduledoc """
  The copy a pipeline keeps of its linked exchange
  (`linked_exchange_snapshot`) in the editor: taken when Save writes a new
  link (Update, Link to last match), cleared when Save writes Clear, and
  used by the preview, the selector, the step editors' defaults and the
  "Connected exchange" line once the exchange is no longer stored.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  require Ash.Query

  alias AlterneraProxy.Partition.UUIDv7
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.Repo

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "u#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp exchange(tenant, path) do
    HttpExchange
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      method: "GET",
      url: "https://copy.example.test#{path}",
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
  end

  defp pipeline(tenant, attrs \\ %{}) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "Copy #{System.unique_integer([:positive])}",
          host_pattern: "copy.example.test",
          priority: 100,
          enabled: true,
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        attrs
      ),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp execution(tenant, pipeline, exchange) do
    at = DateTime.add(DateTime.utc_now(), -60, :second)

    Repo.insert_all("pipeline_executions", [
      %{
        id: Ecto.UUID.dump!(UUIDv7.from_datetime(at)),
        tenant_id: Ecto.UUID.dump!(tenant.id),
        pipeline_id: Ecto.UUID.dump!(pipeline.id),
        exchange_id: Ecto.UUID.dump!(exchange.id),
        request_id: "req-#{System.unique_integer([:positive])}",
        method: "GET",
        original_url: exchange.url,
        transformed_url: exchange.url,
        conditions_matched: true,
        summary: %{},
        execution_time_us: 100,
        success: true,
        inserted_at: DateTime.to_naive(at)
      }
    ])
  end

  defp delete_exchange(exchange) do
    Repo.query!("DELETE FROM http_exchanges WHERE tenant_id = $1 AND id = $2", [
      Ecto.UUID.dump!(exchange.tenant_id),
      Ecto.UUID.dump!(exchange.id)
    ])
  end

  defp edit(conn, pipeline) do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    view
  end

  defp save(view) do
    view |> element("#pipeline-editor-form") |> render_submit(%{"pipeline" => %{}})
  end

  defp copy(pipeline) do
    Pipeline
    |> Ash.Query.filter(id == ^pipeline.id)
    |> Ash.Query.select([:linked_exchange_snapshot, :linked_exchange_snapshot_at])
    |> Ash.read_one!(authorize?: false, tenant: pipeline.tenant_id)
  end

  test "Save after Connect last match takes a copy; Save after Clear removes it",
       %{conn: conn, tenant: tenant} do
    matched = exchange(tenant, "/matched")
    pipeline = pipeline(tenant)
    execution(tenant, pipeline, matched)

    view = edit(conn, pipeline)
    view |> element("#pipeline-linked-exchange-last-match") |> render_click()
    save(view)

    assert %{linked_exchange_snapshot: %{"exchange_id" => id}, linked_exchange_snapshot_at: at} =
             copy(pipeline)

    assert id == matched.id
    assert %DateTime{} = at

    view = edit(conn, pipeline)
    view |> element("#pipeline-linked-exchange-clear") |> render_click()
    save(view)

    assert %{linked_exchange_snapshot: nil, linked_exchange_snapshot_at: nil} = copy(pipeline)
  end

  test "once the linked exchange is gone, the editor previews against the copy",
       %{conn: conn, tenant: tenant} do
    linked = exchange(tenant, "/items")
    pipeline = pipeline(tenant, %{source_exchange_id: linked.id})
    delete_exchange(linked)

    view = edit(conn, pipeline)

    assert has_element?(view, "#pipeline-preview-option-source", "Connected exchange · copy from")
    assert has_element?(view, "#pipeline-preview-exchange", "GET https://copy.example.test/items")
    assert has_element?(view, "#pipeline-preview-copy")
    refute has_element?(view, "#pipeline-preview-gone")
    refute has_element?(view, "#pipeline-preview-view-exchange")

    activity = "#pipeline-editor-activity-#{pipeline.id}"
    assert has_element?(view, "#{activity}-source-gone", "Connected exchange no longer stored")
    assert has_element?(view, "#{activity}-source-copy", "preview uses the copy from")
    refute has_element?(view, "#{activity}-source-link")

    # The copy also gives a new step's editor its completions; its side
    # is its place's: After's picker, on the response.
    view
    |> element("#pipeline-add-step-after")
    |> render_change(%{
      "_target" => ["add_step", "after"],
      "add_step" => %{"after" => "transform"}
    })

    assert has_element?(
             view,
             "#pipeline-step-after-0 [data-step-editor='transform'][data-side='response']"
           )
  end

  test "a stored linked exchange is previewed itself, not the copy",
       %{conn: conn, tenant: tenant} do
    linked = exchange(tenant, "/items")
    pipeline = pipeline(tenant, %{source_exchange_id: linked.id})

    view = edit(conn, pipeline)

    refute has_element?(view, "#pipeline-preview-option-source", "copy from")
    refute has_element?(view, "#pipeline-preview-copy")
    assert has_element?(view, "#pipeline-preview-view-exchange")
    refute has_element?(view, "#pipeline-editor-activity-#{pipeline.id}-source-gone")
  end

  test "without a copy, a gone exchange still reads as gone", %{conn: conn, tenant: tenant} do
    linked = exchange(tenant, "/items")
    pipeline = pipeline(tenant, %{source_exchange_id: linked.id})

    Repo.query!(
      "UPDATE pipelines SET linked_exchange_snapshot = NULL, linked_exchange_snapshot_at = NULL WHERE id = $1",
      [Ecto.UUID.dump!(pipeline.id)]
    )

    delete_exchange(linked)

    view = edit(conn, pipeline)

    assert has_element?(view, "#pipeline-preview-gone")
    activity = "#pipeline-editor-activity-#{pipeline.id}"
    assert has_element?(view, "#{activity}-source-gone")
    refute has_element?(view, "#{activity}-source-copy")
  end
end
