defmodule AlterneraProxyWeb.PipelinesLive.ActivityLinksTest do
  @moduledoc """
  The linked-exchange and last-match links of a pipeline
  (`PipelinesLive.ActivityLinks`), in the expanded details panel on
  /pipelines and in the editor header: a View exchange link to the exchange
  the pipeline was made from, or a note once it is no longer stored; and
  the newest recorded execution of this pipeline in the last day, or "No
  match in the last day".
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.PipelineFactory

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

  defp exchange(tenant) do
    HttpExchange
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      method: "GET",
      url: "https://activity.example.test/things",
      status_code: 200,
      client_ip: "127.0.0.1",
      request_headers: %{},
      response_headers: %{},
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
          name: "Activity #{System.unique_integer([:positive])}",
          host_pattern: "activity.example.test",
          priority: 100,
          enabled: true
        },
        attrs
      ),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp delete_exchange(exchange) do
    Repo.delete_all(from(e in "http_exchanges", where: e.id == type(^exchange.id, :binary_id)))
  end

  # An execution recorded `seconds_ago`: its UUIDv7 id carries the time, so
  # it is written directly rather than through the create action, which
  # mints the id from now.
  defp backdated_execution(tenant_id, pipeline_id, exchange_id, seconds_ago) do
    at = DateTime.add(DateTime.utc_now(), -seconds_ago, :second)

    Repo.insert_all("pipeline_executions", [
      %{
        id: Ecto.UUID.dump!(UUIDv7.from_datetime(at)),
        tenant_id: Ecto.UUID.dump!(tenant_id),
        pipeline_id: Ecto.UUID.dump!(pipeline_id),
        exchange_id: exchange_id && Ecto.UUID.dump!(exchange_id),
        request_id: "req-#{System.unique_integer([:positive])}",
        method: "GET",
        original_url: "https://activity.example.test/things",
        transformed_url: "https://activity.example.test/things",
        conditions_matched: true,
        summary: %{},
        execution_time_us: 100,
        success: true,
        inserted_at: DateTime.to_naive(at)
      }
    ])
  end

  defp open_details(conn, pipeline) do
    {:ok, view, _html} = live(conn, "/pipelines?pipelines_view=table")
    render_click(view, "toggle_expand", %{"id" => pipeline.id})
    view
  end

  defp details(pipeline), do: "#pipeline-details-activity-#{pipeline.id}"
  defp editor(pipeline), do: "#pipeline-editor-activity-#{pipeline.id}"

  describe "the linked exchange" do
    test "links to the exchange the pipeline was made from", %{conn: conn, tenant: tenant} do
      exchange = exchange(tenant)
      pipeline = pipeline(tenant, %{source_exchange_id: exchange.id})

      view = open_details(conn, pipeline)

      assert has_element?(
               view,
               "#{details(pipeline)}-source-link[href='/search?exchange_id=#{exchange.id}']",
               "View exchange"
             )

      assert has_element?(
               view,
               "#{details(pipeline)}-source-link[data-workbench-open='exchange:#{exchange.id}']"
             )

      refute has_element?(view, "#{details(pipeline)}-source-gone")

      {:ok, editor_view, _html} =
        live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      assert has_element?(
               editor_view,
               "#{editor(pipeline)}-source-link[href='/search?exchange_id=#{exchange.id}']"
             )
    end

    test "says so once the exchange is no longer stored", %{conn: conn, tenant: tenant} do
      exchange = exchange(tenant)
      pipeline = pipeline(tenant, %{source_exchange_id: exchange.id})
      delete_exchange(exchange)

      view = open_details(conn, pipeline)

      assert has_element?(
               view,
               "#{details(pipeline)}-source-gone",
               "Connected exchange no longer stored"
             )

      refute has_element?(view, "#{details(pipeline)}-source-link")

      # The pipeline copied the exchange when it was linked.
      assert has_element?(
               view,
               "#{details(pipeline)}-source-copy",
               "preview uses the copy from"
             )

      {:ok, editor_view, _html} =
        live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      assert has_element?(editor_view, "#{editor(pipeline)}-source-gone")
      assert has_element?(editor_view, "#{editor(pipeline)}-source-copy")
    end

    test "is absent for a pipeline not made from an exchange", %{conn: conn, tenant: tenant} do
      pipeline = pipeline(tenant)

      view = open_details(conn, pipeline)

      assert has_element?(view, details(pipeline))
      refute has_element?(view, "#{details(pipeline)}-source")

      {:ok, editor_view, _html} =
        live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      assert has_element?(editor_view, editor(pipeline))
      refute has_element?(editor_view, "#{editor(pipeline)}-source")
    end
  end

  describe "the last match" do
    test "links to the exchange of an execution within the hour", %{conn: conn, tenant: tenant} do
      exchange = exchange(tenant)
      pipeline = pipeline(tenant)
      # An older execution of the same pipeline: the newest one wins.
      backdated_execution(tenant.id, pipeline.id, Ecto.UUID.generate(), 30 * 60)

      insert_pipeline_execution(%{
        tenant_id: tenant.id,
        pipeline_id: pipeline.id,
        exchange_id: exchange.id
      })

      view = open_details(conn, pipeline)

      assert has_element?(view, "#{details(pipeline)}-last-match-at[title]", "Last matched")

      assert has_element?(
               view,
               "#{details(pipeline)}-last-match-link[href='/search?exchange_id=#{exchange.id}']",
               "View exchange"
             )

      assert has_element?(
               view,
               "#{details(pipeline)}-last-match-link[data-workbench-open='exchange:#{exchange.id}']"
             )

      refute has_element?(view, "#{details(pipeline)}-last-match-none")

      {:ok, editor_view, _html} =
        live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      assert has_element?(
               editor_view,
               "#{editor(pipeline)}-last-match-link[href='/search?exchange_id=#{exchange.id}']"
             )
    end

    test "shows the relative time of a match earlier in the hour", %{
      conn: conn,
      tenant: tenant
    } do
      exchange = exchange(tenant)
      pipeline = pipeline(tenant)
      backdated_execution(tenant.id, pipeline.id, exchange.id, 12 * 60 + 5)

      view = open_details(conn, pipeline)

      assert has_element?(view, "#{details(pipeline)}-last-match-at", "Last matched 12 min ago")
      assert has_element?(view, "#{details(pipeline)}-last-match-link")
    end

    test "says the exchange is no longer stored", %{conn: conn, tenant: tenant} do
      pipeline = pipeline(tenant)

      insert_pipeline_execution(%{
        tenant_id: tenant.id,
        pipeline_id: pipeline.id,
        exchange_id: Ecto.UUID.generate()
      })

      view = open_details(conn, pipeline)

      assert has_element?(view, "#{details(pipeline)}-last-match-at", "Last matched")

      assert has_element?(
               view,
               "#{details(pipeline)}-last-match-gone",
               "exchange no longer stored"
             )

      refute has_element?(view, "#{details(pipeline)}-last-match-link")
    end

    test "a match earlier in the day counts", %{conn: conn, tenant: tenant} do
      exchange = exchange(tenant)
      pipeline = pipeline(tenant)
      backdated_execution(tenant.id, pipeline.id, exchange.id, 2 * 3600)

      view = open_details(conn, pipeline)

      assert has_element?(view, "#{details(pipeline)}-last-match-at", "2 h ago")
    end

    test "is no match when the newest execution is older than a day", %{
      conn: conn,
      tenant: tenant
    } do
      exchange = exchange(tenant)
      pipeline = pipeline(tenant)
      backdated_execution(tenant.id, pipeline.id, exchange.id, 25 * 3600)

      view = open_details(conn, pipeline)

      assert has_element?(
               view,
               "#{details(pipeline)}-last-match-none",
               "No match in the last day"
             )

      refute has_element?(view, "#{details(pipeline)}-last-match-at")

      {:ok, editor_view, _html} =
        live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      assert has_element?(editor_view, "#{editor(pipeline)}-last-match-none")
    end

    test "is no match without any execution", %{conn: conn, tenant: tenant} do
      pipeline = pipeline(tenant)

      view = open_details(conn, pipeline)

      assert has_element?(view, "#{details(pipeline)}-last-match-none")
    end

    test "does not count another pipeline's executions", %{conn: conn, tenant: tenant} do
      exchange = exchange(tenant)
      pipeline = pipeline(tenant)
      other = pipeline(tenant)

      insert_pipeline_execution(%{
        tenant_id: tenant.id,
        pipeline_id: other.id,
        exchange_id: exchange.id
      })

      view = open_details(conn, pipeline)

      assert has_element?(view, "#{details(pipeline)}-last-match-none")
    end

    test "never sees another tenant's executions", %{conn: conn, tenant: tenant} do
      pipeline = pipeline(tenant)
      other_tenant = create_tenant(%{name: "O#{System.unique_integer([:positive])}"})
      other_exchange = exchange(other_tenant)

      # Recorded under the other tenant, naming this tenant's pipeline id.
      insert_pipeline_execution(%{
        tenant_id: other_tenant.id,
        pipeline_id: pipeline.id,
        exchange_id: other_exchange.id
      })

      view = open_details(conn, pipeline)

      assert has_element?(view, "#{details(pipeline)}-last-match-none")
      refute has_element?(view, "#{details(pipeline)}-last-match-link")
    end
  end

  test "the list rows read nothing until a row is expanded", %{conn: conn, tenant: tenant} do
    pipeline = pipeline(tenant)

    {:ok, view, _html} = live(conn, "/pipelines?pipelines_view=table")

    refute has_element?(view, details(pipeline))
  end
end
