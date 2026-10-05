defmodule ReactiveProxyWeb.ProxyMonitor.ExpandedRowPipelineChangesTest do
  @moduledoc """
  An expanded exchange on the monitor's HTTP tab and on the search page shows
  what the pipelines did to it in its Response column, in a collapsible
  Pipelines group like Request Content: the Applied Pipelines list, then the
  Changes view (`ExchangeChanges`) the Pipeline Executions modal shows, with
  a plain label instead of the modal's section heading. The changes are computed when the row's full exchange is
  loaded, so a collapsed row carries none of it, and an exchange no pipeline
  applied to shows neither.
  """

  use ReactiveProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers
  import ReactiveProxy.PipelineFactory

  alias ReactiveProxy.Pipelines.PipelineExecution
  alias ReactiveProxy.Proxy.HttpExchange
  alias ReactiveProxyWeb.ProxyMonitor.Shared.RowExpansion

  @original "https://rowchanges.example.test/old"
  @transformed "https://rowchanges.example.test/new"

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "expandedchanges#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id,
        role: :tenant_admin,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    pipeline =
      insert_pipeline(%{
        tenant_id: tenant.id,
        name: "Row Changes Pipeline",
        host_pattern: "rowchanges.example.test",
        priority: 10
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant, pipeline: pipeline}
  end

  defp exchange(tenant, attrs) do
    HttpExchange
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          method: "GET",
          url: @transformed,
          status_code: 200,
          response_time_us: 1_000,
          client_ip: "127.0.0.1",
          client_protocol: "HTTP/1.1",
          upstream_protocol: "HTTP/1.1",
          direction: :forward,
          request_headers: %{},
          response_headers: %{},
          query_params: %{},
          request_body_size: 0,
          response_body_size: 0,
          requested_at: DateTime.utc_now(),
          responded_at: DateTime.utc_now()
        },
        attrs
      )
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp transformed_exchange(ctx) do
    ex =
      exchange(ctx.tenant, %{
        pipelines_applied: true,
        applied_pipeline_ids: [ctx.pipeline.id]
      })

    PipelineExecution
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: ctx.tenant.id,
      pipeline_id: ctx.pipeline.id,
      exchange_id: ex.id,
      method: "GET",
      original_url: @original,
      transformed_url: @transformed,
      conditions_matched: true,
      summary: %{
        "steps" => [
          %{"plugin" => "request_transform", "outcome" => "applied", "summary" => %{}}
        ]
      },
      execution_time_us: 900,
      success: true
    })
    |> Ash.create!(tenant: ctx.tenant.id, authorize?: false)

    ex
  end

  defp assert_pipelines_in_response_column(view, id) do
    resp = "#resp-section-#{id}"
    section = "#exchange-pipelines-section-#{id}"

    # A group of its own, with the same toggle as Request/Response Content.
    assert has_element?(
             view,
             "#{resp} #{section}-toggle[data-details-group-toggle='pipelines']",
             "Pipelines"
           )

    assert has_element?(view, "#{section}-chevron[data-details-group-chevron='pipelines']")
    assert has_element?(view, "#{section}-content #exchange-applied-pipelines-#{id}")
    assert has_element?(view, "#{section}-content #exchange-pipeline-changes-#{id}")

    # Embedded, the changes carry a plain label, not the modal's heading.
    assert has_element?(view, "#exchange-pipeline-changes-#{id}-label")
    refute has_element?(view, "#exchange-pipeline-changes-#{id} h2")

    assert has_element?(view, "#{resp} #exchange-applied-pipelines-#{id}")
    assert has_element?(view, "#{resp} #show-pipeline-executions-#{id}")
    assert has_element?(view, "#{resp} #exchange-applied-pipelines-#{id}", "Row Changes Pipeline")

    assert has_element?(
             view,
             "#{resp} #exchange-pipeline-changes-#{id}[data-state='ok']"
           )

    assert view |> element("#exchange-pipeline-changes-#{id}-request-url") |> render() =~ "/new"
    assert has_element?(view, "#exchange-pipeline-changes-#{id}-response")

    # Not in the Request column any more.
    refute has_element?(view, "#req-section-#{id} #exchange-applied-pipelines-#{id}")
  end

  defp toggle_monitor_row(view, id) do
    view
    |> element("#http-tab [data-row-id='#{id}'] .main-row-content")
    |> render_click()
  end

  describe "monitor HTTP tab" do
    test "an expanded row shows Applied Pipelines and the changes in its Response column; a collapsed row neither",
         ctx do
      ex = transformed_exchange(ctx)
      other = transformed_exchange(ctx)

      {:ok, view, _html} = live(ctx.conn, "/monitor?monitor_tab=http&time_range=60")
      assert_row_rendered(view, ex.id)
      assert_row_rendered(view, other.id)

      refute has_element?(view, "#exchange-applied-pipelines-#{ex.id}")
      refute has_element?(view, "#exchange-pipeline-changes-#{ex.id}")

      toggle_monitor_row(view, ex.id)
      assert_pipelines_in_response_column(view, ex.id)

      # The other row stays collapsed and carries none of it.
      refute has_element?(view, "#exchange-applied-pipelines-#{other.id}")
      refute has_element?(view, "#exchange-pipeline-changes-#{other.id}")

      toggle_monitor_row(view, ex.id)
      refute has_element?(view, "#exchange-pipeline-changes-#{ex.id}")
    end

    test "the Pipelines group collapses and expands like the other groups",
         ctx do
      ex = transformed_exchange(ctx)

      {:ok, view, _html} = live(ctx.conn, "/monitor?monitor_tab=http&time_range=60")
      assert_row_rendered(view, ex.id)
      toggle_monitor_row(view, ex.id)

      refute has_element?(view, "[data-collapsed-groups~='pipelines']")

      view |> element("#exchange-pipelines-section-#{ex.id}-toggle") |> render_click()
      assert has_element?(view, "[data-collapsed-groups~='pipelines']")

      view |> element("#exchange-pipelines-section-#{ex.id}-toggle") |> render_click()
      refute has_element?(view, "[data-collapsed-groups~='pipelines']")
    end

    test "a row restored expanded from the URL shows the changes too", ctx do
      ex = transformed_exchange(ctx)

      {:ok, view, _html} =
        live(
          ctx.conn,
          "/monitor?monitor_tab=http&time_range=60&http_expanded=#{RowExpansion.to_param(MapSet.new([ex.id]))}"
        )

      assert_row_rendered(view, ex.id)
      assert_pipelines_in_response_column(view, ex.id)
    end

    test "an exchange no pipeline applied to shows neither", ctx do
      ex = exchange(ctx.tenant, %{})

      {:ok, view, _html} = live(ctx.conn, "/monitor?monitor_tab=http&time_range=60")
      assert_row_rendered(view, ex.id)
      toggle_monitor_row(view, ex.id)

      assert has_element?(view, "#resp-section-#{ex.id}")
      refute has_element?(view, "#exchange-applied-pipelines-#{ex.id}")
      refute has_element?(view, "#exchange-pipeline-changes-#{ex.id}")
    end
  end

  describe "search page" do
    test "an expanded exchange shows Applied Pipelines and the changes in its Response column",
         ctx do
      ex = transformed_exchange(ctx)

      {:ok, view, _html} = live(ctx.conn, "/search?url=rowchanges.example.test&time_range=1440")
      assert_row_rendered(view, ex.id)
      refute has_element?(view, "#exchange-pipeline-changes-#{ex.id}")

      render_click(view, "toggle_expand", %{"id" => ex.id})
      assert_pipelines_in_response_column(view, ex.id)
    end
  end

  defp assert_row_rendered(view, id, tries \\ 200) do
    cond do
      has_element?(view, "[data-row-id='#{id}']") -> :ok
      tries == 0 -> flunk("row #{id} never appeared in the view")
      true -> Process.sleep(20) && assert_row_rendered(view, id, tries - 1)
    end
  end
end
