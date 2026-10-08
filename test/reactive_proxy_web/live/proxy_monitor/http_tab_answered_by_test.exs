defmodule ReactiveProxyWeb.ProxyMonitor.HttpTabAnsweredByTest do
  @moduledoc """
  Monitor HTTP tab "Answered by" filter (feature 043).

  `http_exchanges.answered_by` is `"pipeline"` when a pipeline step (Respond,
  or On error) answered the exchange instead of the upstream, and NULL
  otherwise. The tab offers an `answered_by` filter — "pipeline" or
  "upstream" — that narrows loaded rows and live rows and survives in the
  URL, exactly like `termination`.
  """

  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers
  import ReactiveProxy.ListFixtures, only: [create_http_exchange: 2]

  @pipeline_url "https://answered-by.example.test/pipeline-answered"
  @upstream_url "https://answered-by.example.test/upstream-answered"

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "Answered By User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    pipeline = create_http_exchange(tenant, %{url: @pipeline_url, answered_by: "pipeline"})
    upstream = create_http_exchange(tenant, %{url: @upstream_url})

    {:ok, conn: log_in_user(conn, user), pipeline: pipeline, upstream: upstream}
  end

  defp row(id), do: "[data-row-id='#{id}']"

  # Mirrors what the recorder broadcasts through StreamBuffer for a completed
  # exchange (see http_tab_termination_test.exs).
  defp broadcast_exchange(view, url, overrides \\ %{}) do
    exchange =
      Map.merge(
        %{
          # UUIDv7: the tab's time range bounds the id itself.
          id: Uniq.UUID.uuid7(),
          method: "GET",
          url: url,
          status_code: 200,
          response_time_us: 1000,
          upstream_protocol: "HTTP/1.1",
          client_protocol: "HTTP/1.1",
          request_headers: %{},
          response_headers: %{},
          query_params: %{},
          request_body_preview: nil,
          response_body_preview: nil,
          request_body_size: 0,
          response_body_size: 20,
          requested_at: DateTime.utc_now(),
          responded_at: DateTime.utc_now(),
          direction: :forward,
          pipelines_applied: false,
          applied_pipeline_ids: []
        },
        overrides
      )

    send(
      view.pid,
      {:stream_batch, :http_exchanges,
       %{messages: [{:new_exchange, exchange}], count: 1, dropped: 0}}
    )

    render(view)
    exchange
  end

  describe "answered_by filter" do
    test "select is rendered inside the filter form with every option", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor")

      assert has_element?(view, "#filter-form #answered-by-filter")
      assert has_element?(view, "#answered-by-filter option[value='']", "All")
      assert has_element?(view, "#answered-by-filter option[value='pipeline']", "Pipeline")
      assert has_element?(view, "#answered-by-filter option[value='upstream']", "Upstream")
    end

    test "all shows both rows", %{conn: conn, pipeline: pipeline, upstream: upstream} do
      {:ok, view, _html} = live(conn, "/monitor")

      assert has_element?(view, row(pipeline.id))
      assert has_element?(view, row(upstream.id))
    end

    test "pipeline narrows to the rows a pipeline answered",
         %{conn: conn, pipeline: pipeline, upstream: upstream} do
      {:ok, view, _html} = live(conn, "/monitor")

      view
      |> form("#filter-form", %{"filters" => %{"answered_by" => "pipeline"}})
      |> render_change()

      assert has_element?(view, row(pipeline.id))
      refute has_element?(view, row(upstream.id))
    end

    test "upstream narrows to the rows no pipeline answered",
         %{conn: conn, pipeline: pipeline, upstream: upstream} do
      {:ok, view, _html} = live(conn, "/monitor")

      view
      |> form("#filter-form", %{"filters" => %{"answered_by" => "upstream"}})
      |> render_change()

      assert has_element?(view, row(upstream.id))
      refute has_element?(view, row(pipeline.id))
    end

    test "round-trips through URL params",
         %{conn: conn, pipeline: pipeline, upstream: upstream} do
      {:ok, view, _html} = live(conn, "/monitor?answered_by=pipeline")

      assert has_element?(view, "#answered-by-filter option[value='pipeline'][selected]")
      assert has_element?(view, row(pipeline.id))
      refute has_element?(view, row(upstream.id))
    end

    test "form changes are written back to the URL", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor")

      view
      |> form("#filter-form", %{"filters" => %{"answered_by" => "upstream"}})
      |> render_change()

      assert_patch(view)
      |> then(fn path -> assert path =~ "answered_by=upstream" end)
    end

    test "Clear resets it to All", %{conn: conn, pipeline: pipeline, upstream: upstream} do
      {:ok, view, _html} = live(conn, "/monitor?answered_by=pipeline")

      refute has_element?(view, row(upstream.id))

      view |> element("[phx-click='clear_filters']") |> render_click()

      assert has_element?(view, "#answered-by-filter option[value=''][selected]")
      assert has_element?(view, row(pipeline.id))
      assert has_element?(view, row(upstream.id))
    end

    test "an unknown value is ignored", %{conn: conn, pipeline: pipeline, upstream: upstream} do
      {:ok, view, _html} = live(conn, "/monitor?answered_by=nobody")

      assert has_element?(view, row(pipeline.id))
      assert has_element?(view, row(upstream.id))
    end
  end

  describe "answered_by filter on live exchanges" do
    test "a pipeline filter admits a pipeline-answered broadcast and hides a keyless one",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor?answered_by=pipeline")

      keyless = broadcast_exchange(view, "https://live.example.test/no-key")

      answered =
        broadcast_exchange(view, "https://live.example.test/answered", %{
          answered_by: "pipeline"
        })

      assert has_element?(view, row(answered.id))
      refute has_element?(view, row(keyless.id))
    end

    test "an upstream filter admits a keyless broadcast and hides a pipeline-answered one",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor?answered_by=upstream")

      keyless = broadcast_exchange(view, "https://live.example.test/no-key")

      answered =
        broadcast_exchange(view, "https://live.example.test/answered", %{
          answered_by: "pipeline"
        })

      assert has_element?(view, row(keyless.id))
      refute has_element?(view, row(answered.id))
    end

    test "a filter set through the form applies to live rows", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor")

      view
      |> form("#filter-form", %{"filters" => %{"answered_by" => "pipeline"}})
      |> render_change()

      keyless = broadcast_exchange(view, "https://live.example.test/no-key")

      answered =
        broadcast_exchange(view, "https://live.example.test/answered", %{
          answered_by: "pipeline"
        })

      assert has_element?(view, row(answered.id))
      refute has_element?(view, row(keyless.id))
    end
  end
end
