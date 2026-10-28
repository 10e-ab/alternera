defmodule AlterneraProxyWeb.ProxyMonitor.ExpandedRowPipelineChangesTest do
  @moduledoc """
  An expanded exchange on the monitor's HTTP tab and on the search page shows
  what the pipelines did to it in its Response column, in a collapsible
  Pipelines group like Request Content: the Applied Pipelines list, then the
  Changes view (`ExchangeChanges`) the Pipeline Executions modal shows, with
  a plain label instead of the modal's section heading. The changes are computed when the row's full exchange is
  loaded, so a collapsed row carries none of it, and an exchange no pipeline
  applied to shows neither.

  An exchange a pipeline applied to shows the changes even without pipeline
  executions (not written yet, or not recorded): the exchange's own
  `original_request` and `rewritten_bodies` give the request and body diffs.
  A panel built before the executions may arrive is provisional and is not
  cached, so the row shows the full panel once they exist.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest

  import AlterneraProxy.TestHelpers
  import AlterneraProxy.PipelineFactory
  import Ecto.Query, only: [from: 2]

  alias AlterneraProxy.Pipelines.PipelineExecution
  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.Repo
  alias AlterneraProxyWeb.Components.ExchangeChanges
  alias AlterneraProxyWeb.Live.Shared.ExchangePipelineChanges
  alias AlterneraProxyWeb.ProxyMonitor.Shared.RowExpansion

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

    {:ok, conn: log_in_user(conn, user), user: user, tenant: tenant, pipeline: pipeline}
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
        applied_pipeline_ids: [ctx.pipeline.id]
      })

    record_execution(ctx, ex)
    ex
  end

  defp record_execution(
         ctx,
         ex,
         steps \\ [
           %{"plugin" => "rewrite", "outcome" => "applied", "summary" => %{}}
         ]
       ) do
    PipelineExecution
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: ctx.tenant.id,
      pipeline_id: ctx.pipeline.id,
      exchange_id: ex.id,
      method: "GET",
      original_url: @original,
      transformed_url: @transformed,
      conditions_matched: true,
      summary: %{"steps" => steps},
      execution_time_us: 900,
      success: true
    })
    |> Ash.create!(tenant: ctx.tenant.id, authorize?: false)
  end

  # An exchange a pipeline changed whose executions were not recorded: the
  # request head before the pipelines and the rewritten request body are
  # on the exchange itself.
  defp exchange_without_executions(ctx) do
    ex =
      exchange(ctx.tenant, %{
        method: "POST",
        applied_pipeline_ids: [ctx.pipeline.id],
        request_headers: %{"content-type" => "text/plain"},
        original_request: %{
          "method" => "POST",
          "url" => @original,
          "headers" => %{"content-type" => "text/plain"}
        },
        request_storage_type: :inline_text,
        request_text_body: "before the pipeline",
        request_body_size: 19,
        request_content_type: "text/plain"
      })

    {1, _} =
      Repo.update_all(
        from(e in "http_exchanges",
          where:
            e.id == type(^ex.id, Ecto.UUID) and e.tenant_id == type(^ctx.tenant.id, Ecto.UUID)
        ),
        set: [
          rewritten_bodies: %{
            "request" => %{
              "storage_type" => "inline_text",
              "text" => "after the pipeline",
              "content_type" => "text/plain",
              "size" => 18
            }
          }
        ]
      )

    ex
  end

  defp assert_changes_without_executions(view, id) do
    changes = "#exchange-pipeline-changes-#{id}"

    assert has_element?(view, "#resp-section-#{id} #{changes}[data-state='ok']")
    assert view |> element("#{changes}-request-url") |> render() =~ "/old"
    assert has_element?(view, "#{changes}-request-body[data-changed='true']")
    assert view |> element("#{changes}-request-body-diff") |> render() =~ "after the pipeline"
    # The full bodies are the row's After/Before pipelines switch, not a
    # toggle of the Changes view.
    refute has_element?(view, "#{changes}-request-body-toggle")
    refute has_element?(view, "#{changes}-request-body-full")
    refute has_element?(view, "#{changes}-request-none")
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
      render_async(view, 5_000)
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

    test "an expanded row says how many step entries were not applied", ctx do
      ex =
        exchange(ctx.tenant, %{applied_pipeline_ids: [ctx.pipeline.id]})

      record_execution(ctx, ex, [
        %{
          "plugin" => "rewrite",
          "outcome" => "applied",
          "summary" => %{},
          "skipped_entries" => ["rewrites[1]: one", "rewrites[2]: two"]
        }
      ])

      plain = transformed_exchange(ctx)

      {:ok, view, _html} = live(ctx.conn, "/monitor?monitor_tab=http&time_range=60")
      render_async(view, 5_000)
      assert_row_rendered(view, ex.id)

      toggle_monitor_row(view, ex.id)

      assert view |> element("#exchange-pipelines-skipped-#{ex.id}") |> render() =~
               "2 step entries were not applied"

      toggle_monitor_row(view, plain.id)
      assert has_element?(view, "#exchange-applied-pipelines-#{plain.id}")
      refute has_element?(view, "#exchange-pipelines-skipped-#{plain.id}")
    end

    test "the Pipelines group collapses and expands like the other groups",
         ctx do
      ex = transformed_exchange(ctx)

      {:ok, view, _html} = live(ctx.conn, "/monitor?monitor_tab=http&time_range=60")
      render_async(view, 5_000)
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

      render_async(view, 5_000)

      assert_row_rendered(view, ex.id)
      assert_pipelines_in_response_column(view, ex.id)
    end

    test "the Pipelines badge opens the executions modal without expanding the row", ctx do
      ex = transformed_exchange(ctx)

      {:ok, view, _html} = live(ctx.conn, "/monitor?monitor_tab=http&time_range=60")
      render_async(view, 5_000)
      assert_row_rendered(view, ex.id)
      refute has_element?(view, "#pipeline-executions-modal-content")

      view |> element("#http-tab #pipelines-badge-#{ex.id}") |> render_click()

      assert has_element?(view, "#pipeline-executions-modal-content")
      refute has_element?(view, "#exchange-applied-pipelines-#{ex.id}")
    end

    test "an exchange no pipeline applied to shows neither", ctx do
      ex = exchange(ctx.tenant, %{})

      {:ok, view, _html} = live(ctx.conn, "/monitor?monitor_tab=http&time_range=60")
      render_async(view, 5_000)
      assert_row_rendered(view, ex.id)
      toggle_monitor_row(view, ex.id)

      assert has_element?(view, "#resp-section-#{ex.id}")
      refute has_element?(view, "#exchange-applied-pipelines-#{ex.id}")
      refute has_element?(view, "#exchange-pipeline-changes-#{ex.id}")
    end
  end

  describe "without pipeline executions" do
    test "the monitor shows the request and body changes the exchange records", ctx do
      ex = exchange_without_executions(ctx)

      {:ok, view, _html} = live(ctx.conn, "/monitor?monitor_tab=http&time_range=60")
      render_async(view, 5_000)
      assert_row_rendered(view, ex.id)
      toggle_monitor_row(view, ex.id)

      assert_changes_without_executions(view, ex.id)
    end

    test "the search page shows the request and body changes the exchange records", ctx do
      ex = exchange_without_executions(ctx)

      {:ok, view, _html} = live(ctx.conn, "/search?url=rowchanges.example.test&time_range=1440")
      render_async(view, 5_000)
      assert_row_rendered(view, ex.id)

      render_click(view, "toggle_expand", %{"id" => ex.id})
      assert_changes_without_executions(view, ex.id)
    end

    test "a row expanded before its executions exist shows the full panel once they do", ctx do
      ex =
        exchange(ctx.tenant, %{
          applied_pipeline_ids: [ctx.pipeline.id]
        })

      {:ok, view, _html} = live(ctx.conn, "/monitor?monitor_tab=http&time_range=60")
      render_async(view, 5_000)
      assert_row_rendered(view, ex.id)
      toggle_monitor_row(view, ex.id)

      # Nothing on the exchange itself records a change yet: the panel says so.
      assert has_element?(view, "#exchange-pipeline-changes-#{ex.id}[data-state='ok']")
      assert has_element?(view, "#exchange-pipeline-changes-#{ex.id}-request-none")
      refute has_element?(view, "#exchange-pipeline-changes-#{ex.id}-request-url")

      record_execution(ctx, ex)

      toggle_monitor_row(view, ex.id)
      toggle_monitor_row(view, ex.id)

      assert view |> element("#exchange-pipeline-changes-#{ex.id}-request-url") |> render() =~
               "/new"
    end
  end

  describe "ExchangePipelineChanges.put/3" do
    defp loaded(ex, tenant) do
      HttpExchange
      |> Ash.get!(ex.id,
        tenant: tenant.id,
        authorize?: false,
        load: [:pipelines_applied]
      )
    end

    test "a recent exchange without executions gets a provisional panel; with them, a final one",
         ctx do
      ex =
        exchange(ctx.tenant, %{applied_pipeline_ids: [ctx.pipeline.id]})

      row = ExchangePipelineChanges.put(loaded(ex, ctx.tenant), ctx.user, ctx.tenant.id)

      assert %{state: :ok, pipeline_count: 1, provisional?: true} = row.pipeline_changes
      assert ExchangePipelineChanges.provisional?(row)

      record_execution(ctx, ex)
      row = ExchangePipelineChanges.put(loaded(ex, ctx.tenant), ctx.user, ctx.tenant.id)

      assert %{state: :ok, pipeline_count: 1} = row.pipeline_changes
      refute ExchangePipelineChanges.provisional?(row)
    end

    test "an exchange stored long ago without executions gets a final panel", ctx do
      ex =
        exchange(ctx.tenant, %{applied_pipeline_ids: [ctx.pipeline.id]})

      long_ago = DateTime.add(DateTime.utc_now(), -3600, :second)

      row =
        ex
        |> loaded(ctx.tenant)
        |> Map.put(:created_at, long_ago)
        |> ExchangePipelineChanges.put(ctx.user, ctx.tenant.id)

      assert %{state: :ok, pipeline_count: 1, provisional?: false} = row.pipeline_changes
      refute ExchangePipelineChanges.provisional?(row)
    end

    # The recording keeps the client's URL and Host; without executions the
    # forwarded address is the upstream connection's.
    defp client_addressed_exchange(ctx, attrs) do
      headers = %{"host" => "rowchanges.example.test", "accept" => "*/*"}

      exchange(
        ctx.tenant,
        Map.merge(
          %{
            url: @original,
            applied_pipeline_ids: [ctx.pipeline.id],
            request_headers: headers,
            original_request: %{"method" => "GET", "url" => @original, "headers" => headers}
          },
          attrs
        )
      )
    end

    test "without executions the forwarded address comes from the upstream connection", ctx do
      connection =
        AlterneraProxy.ListFixtures.create_outbound_connection(ctx.tenant, %{
          host: "localhost",
          port: 8113
        })

      # The recorder writes the protocol name ("https1"), which the
      # attribute's `one_of` does not list; a read must still take it.
      {1, _} =
        Repo.update_all(
          from(c in "outbound_connections",
            where:
              c.id == type(^connection.id, Ecto.UUID) and
                c.tenant_id == type(^ctx.tenant.id, Ecto.UUID)
          ),
          set: [connection_type: "https1"]
        )

      ex = client_addressed_exchange(ctx, %{outbound_connection_id: connection.id})
      row = ExchangePipelineChanges.put(loaded(ex, ctx.tenant), ctx.user, ctx.tenant.id)

      assert {:diff, %{url: @original}, forwarded, :connection} =
               row.pipeline_changes.request.head

      assert forwarded.url == "https://localhost:8113/old"
      assert forwarded.headers["host"] == "localhost:8113"
    end

    test "without executions or a connection the forwarded URL is unknown", ctx do
      ex = client_addressed_exchange(ctx, %{})
      row = ExchangePipelineChanges.put(loaded(ex, ctx.tenant), ctx.user, ctx.tenant.id)

      assert {:diff, _before, %{url: nil}, :unknown} = row.pipeline_changes.request.head
    end

    test "a reverse-proxied exchange does not take its address from the connection", ctx do
      connection =
        AlterneraProxy.ListFixtures.create_outbound_connection(ctx.tenant, %{
          host: "10.0.0.5",
          port: 8080,
          connection_type: :http
        })

      ex = client_addressed_exchange(ctx, %{outbound_connection_id: connection.id})

      changes =
        ex
        |> loaded(ctx.tenant)
        |> Map.put(:reverse_site_id, Ecto.UUID.generate())
        |> ExchangeChanges.build([], ctx.tenant.id, actor: ctx.user)

      assert {:diff, _before, %{url: nil}, :unknown} = changes.request.head
    end

    test "an exchange no pipeline applied to gets no panel", ctx do
      row =
        ctx.tenant
        |> exchange(%{})
        |> loaded(ctx.tenant)
        |> ExchangePipelineChanges.put(ctx.user, ctx.tenant.id)

      assert row.pipeline_changes == nil
      refute ExchangePipelineChanges.provisional?(row)
    end
  end

  describe "search page" do
    test "an expanded exchange shows Applied Pipelines and the changes in its Response column",
         ctx do
      ex = transformed_exchange(ctx)

      {:ok, view, _html} = live(ctx.conn, "/search?url=rowchanges.example.test&time_range=1440")
      render_async(view, 5_000)
      assert_row_rendered(view, ex.id)
      refute has_element?(view, "#exchange-pipeline-changes-#{ex.id}")

      render_click(view, "toggle_expand", %{"id" => ex.id})
      assert_pipelines_in_response_column(view, ex.id)
    end

    test "the Pipelines badge opens the executions modal", ctx do
      ex = transformed_exchange(ctx)

      {:ok, view, _html} = live(ctx.conn, "/search?url=rowchanges.example.test&time_range=1440")
      render_async(view, 5_000)
      assert_row_rendered(view, ex.id)

      view |> element("#pipelines-badge-#{ex.id}") |> render_click()

      assert has_element?(view, "#pipeline-executions-modal-content")
    end
  end

  # Spec 066: the open executions modal is kept in the URL as
  # `pipeline_executions`, the exchange whose executions it lists.
  describe "the pipeline executions modal in the URL" do
    test "the badge adds the parameter, and closing goes back", ctx do
      ex = transformed_exchange(ctx)
      {:ok, view, _html} = live(ctx.conn, "/monitor?monitor_tab=http&time_range=60")
      render_async(view, 5_000)
      assert_row_rendered(view, ex.id)

      view |> element("#http-tab #pipelines-badge-#{ex.id}") |> render_click()

      assert has_element?(view, "#pipeline-executions-modal-content")
      assert_patch(view) =~ "pipeline_executions=#{ex.id}"

      view |> element("#http-pipeline-executions-modal") |> render_keydown(%{"key" => "Escape"})

      refute has_element?(view, "#pipeline-executions-modal-content")
      assert_push_event(view, "history:back", %{})
    end

    test "the monitor opens it from the URL; Back closes it", ctx do
      ex = transformed_exchange(ctx)

      {:ok, view, _html} =
        live(ctx.conn, "/monitor?monitor_tab=http&time_range=60&pipeline_executions=#{ex.id}")

      render_async(view, 5_000)

      assert has_element?(view, "#pipeline-executions-modal-content")

      # It joins the modal stack, and its Edit link sends the editor's Close
      # back to this modal (the URL at click time, with the parameter).
      assert has_element?(
               view,
               "#http-pipeline-executions-modal-stack[data-stack-key='executions:#{ex.id}']" <>
                 "[data-stack-param='pipeline_executions']"
             )

      assert has_element?(view, "#http-pipeline-executions-modal-edit[data-return-to-current]")
      assert_moves_home(view, "http-pipeline-executions-modal", ex.id)

      render_patch(view, "/monitor?monitor_tab=http&time_range=60")
      refute has_element?(view, "#pipeline-executions-modal-content")
    end

    test "Search opens it from the URL; closing takes the parameter out", ctx do
      ex = transformed_exchange(ctx)

      {:ok, view, _html} =
        live(ctx.conn, "/search?search_type=http&pipeline_executions=#{ex.id}")

      assert has_element?(view, "#pipeline-executions-modal-content")

      # Its Edit link sends the editor's Close back to this modal, as on the
      # monitor.
      assert has_element?(view, "#search-pipeline-executions-modal-edit[data-return-to-current]")
      assert_moves_home(view, "search-pipeline-executions-modal", ex.id)

      view
      |> element("#search-pipeline-executions-modal")
      |> render_keydown(%{"key" => "Escape"})

      refute has_element?(view, "#pipeline-executions-modal-content")
      refute assert_patch(view) =~ "pipeline_executions="
    end

    test "a value that opens nothing is refused and taken out, at both doors", ctx do
      without = exchange(ctx.tenant, %{})

      for path <- ["/monitor?monitor_tab=http&time_range=60", "/search?search_type=http"],
          {value, reason} <- [
            {"not-an-id", "not an exchange id"},
            {Uniq.UUID.uuid7(), "not readable"},
            {without.id, "no pipeline ran"}
          ] do
        log =
          capture_log(fn ->
            {:ok, view, _html} = live(ctx.conn, path <> "&pipeline_executions=#{value}")
            render_async(view, 5_000)

            refute has_element?(view, "#pipeline-executions-modal-content"), "#{path} #{value}"
            refute assert_patch(view) =~ "pipeline_executions="
          end)

        assert log =~ "pipeline_executions=#{inspect(value)}", "#{path} #{value}: #{log}"
        assert log =~ reason, "#{path} #{value}: #{log}"
      end
    end
  end

  # Away from the Pipelines page the modal's stack entry moves home there
  # when Edit opens the editor, and Edit's `return_to` is that home, so the
  # editor's Close patches back to this modal on the editor's own LiveView.
  defp assert_moves_home(view, modal_id, exchange_id) do
    home = "/pipelines?pipeline_executions=#{exchange_id}"

    assert has_element?(view, "##{modal_id}-stack[data-stack-home='#{home}']")

    href =
      view
      |> element("##{modal_id}-edit")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.attribute("href")
      |> List.first()

    assert %URI{path: path, query: query} = URI.parse(href)
    assert path =~ ~r{\A/pipelines/[^/]+/edit\z}
    assert URI.decode_query(query)["return_to"] == home
  end

  defp assert_row_rendered(view, id, tries \\ 200) do
    cond do
      has_element?(view, "[data-row-id='#{id}']") -> :ok
      tries == 0 -> flunk("row #{id} never appeared in the view")
      true -> Process.sleep(20) && assert_row_rendered(view, id, tries - 1)
    end
  end
end
