defmodule ReactiveProxyWeb.ProxyMonitor.HttpTabUpstreamTest do
  @moduledoc """
  Monitor HTTP tab "Upstream" and "On error" filters, and the badges in the
  Pipelines column.

  `http_exchanges.upstream` says what happened to the upstream ("called",
  "not_called", "failed", "replaced"); `on_error` whether a pipeline's On
  error ran ("answered", "ran"). Each has a filter that narrows loaded rows
  and live rows and survives in the URL, like `termination`. The Pipelines
  column badges every value but "called"; the expanded row says it in
  words.
  """

  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers
  import ReactiveProxy.ListFixtures, only: [create_http_exchange: 2]

  alias ReactiveProxyWeb.Components.HttpExchangeComponents

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "Upstream User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    rows = %{
      called:
        create_http_exchange(tenant, %{url: "https://up.example.test/called", upstream: "called"}),
      not_called:
        create_http_exchange(tenant, %{
          url: "https://up.example.test/not-called",
          upstream: "not_called",
          answered_by: "pipeline"
        }),
      failed_answered:
        create_http_exchange(tenant, %{
          url: "https://up.example.test/failed-answered",
          upstream: "failed",
          on_error: "answered",
          answered_by: "pipeline"
        }),
      failed_ran:
        create_http_exchange(tenant, %{
          url: "https://up.example.test/failed-ran",
          upstream: "failed",
          on_error: "ran"
        }),
      replaced:
        create_http_exchange(tenant, %{
          url: "https://up.example.test/replaced",
          upstream: "replaced",
          answered_by: "pipeline"
        }),
      legacy: create_http_exchange(tenant, %{url: "https://up.example.test/legacy"})
    }

    {:ok, conn: log_in_user(conn, user), rows: rows}
  end

  defp row(id), do: "[data-row-id='#{id}']"

  defp shown(view, rows),
    do: rows |> Enum.filter(fn {_name, r} -> has_element?(view, row(r.id)) end) |> names()

  defp names(rows), do: rows |> Enum.map(&elem(&1, 0)) |> Enum.sort()

  defp change(view, filters) do
    view |> form("#filter-form", %{"filters" => filters}) |> render_change()
  end

  # Mirrors what the recorder broadcasts through StreamBuffer for a completed
  # exchange (see http_tab_termination_test.exs).
  defp broadcast_exchange(view, url, overrides) do
    exchange =
      Map.merge(
        %{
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

  describe "the filters" do
    test "both selects are in the filter form with every option", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor")

      for {value, label} <- [
            {"", "All"},
            {"called", "Called"},
            {"not_called", "Not called"},
            {"failed", "Failed"},
            {"replaced", "Replaced"}
          ] do
        assert has_element?(view, "#filter-form #upstream-filter option[value='#{value}']", label)
      end

      for {value, label} <- [
            {"", "All"},
            {"any", "Ran"},
            {"answered", "Answered"},
            {"ran", "Ran, did not answer"}
          ] do
        assert has_element?(view, "#filter-form #on-error-filter option[value='#{value}']", label)
      end
    end

    test "All shows every row", %{conn: conn, rows: rows} do
      {:ok, view, _html} = live(conn, "/monitor")
      assert shown(view, rows) == names(rows)
    end

    test "each upstream value narrows to its rows", %{conn: conn, rows: rows} do
      {:ok, view, _html} = live(conn, "/monitor")

      for {value, expected} <- [
            {"called", [:called]},
            {"not_called", [:not_called]},
            {"failed", [:failed_answered, :failed_ran]},
            {"replaced", [:replaced]}
          ] do
        change(view, %{"upstream" => value})
        assert shown(view, rows) == expected, "upstream=#{value}"
      end
    end

    test "On error is apart from Failed", %{conn: conn, rows: rows} do
      {:ok, view, _html} = live(conn, "/monitor")

      for {value, expected} <- [
            {"any", [:failed_answered, :failed_ran]},
            {"answered", [:failed_answered]},
            {"ran", [:failed_ran]}
          ] do
        change(view, %{"on_error" => value})
        assert shown(view, rows) == expected, "on_error=#{value}"
      end
    end

    test "round-trip through URL params", %{conn: conn, rows: rows} do
      {:ok, view, _html} = live(conn, "/monitor?upstream=failed&on_error=ran")

      assert has_element?(view, "#upstream-filter option[value='failed'][selected]")
      assert has_element?(view, "#on-error-filter option[value='ran'][selected]")
      assert shown(view, rows) == [:failed_ran]
    end

    test "form changes are written back to the URL", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor")

      change(view, %{"upstream" => "not_called"})

      assert_patch(view)
      |> then(fn path -> assert path =~ "upstream=not_called" end)
    end

    test "Clear resets both to All", %{conn: conn, rows: rows} do
      {:ok, view, _html} = live(conn, "/monitor?upstream=failed&on_error=any")

      view |> element("[phx-click='clear_filters']") |> render_click()

      assert has_element?(view, "#upstream-filter option[value=''][selected]")
      assert has_element?(view, "#on-error-filter option[value=''][selected]")
      assert shown(view, rows) == names(rows)
    end

    test "unknown values are ignored", %{conn: conn, rows: rows} do
      {:ok, view, _html} = live(conn, "/monitor?upstream=nobody&on_error=sometimes")
      assert shown(view, rows) == names(rows)
    end
  end

  describe "the filters on live exchanges" do
    test "an upstream filter admits a matching broadcast and hides a keyless one",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor?upstream=not_called")

      keyless = broadcast_exchange(view, "https://live.example.test/no-key", %{})

      local =
        broadcast_exchange(view, "https://live.example.test/local", %{upstream: "not_called"})

      assert has_element?(view, row(local.id))
      refute has_element?(view, row(keyless.id))
    end

    test "an On error filter admits a broadcast whose On error ran", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor?on_error=any")

      failed =
        broadcast_exchange(view, "https://live.example.test/failed", %{upstream: "failed"})

      ran =
        broadcast_exchange(view, "https://live.example.test/ran", %{
          upstream: "failed",
          on_error: "ran"
        })

      assert has_element?(view, row(ran.id))
      refute has_element?(view, row(failed.id))
    end
  end

  describe "the badges" do
    defp badge(upstream, on_error) do
      render_component(&HttpExchangeComponents.upstream_badge/1,
        upstream: upstream,
        on_error: on_error,
        exchange_id: "e1"
      )
      |> LazyHTML.from_fragment()
    end

    defp text(doc, selector), do: doc |> LazyHTML.query(selector) |> LazyHTML.text()

    test "every upstream value but called has its badge" do
      assert badge("not_called", nil) |> text("#upstream-e1[data-upstream='not_called']") =~
               "Not called"

      assert badge("failed", nil) |> text("#upstream-e1[data-upstream='failed']") =~
               "Upstream failed"

      assert badge("replaced", nil) |> text("#upstream-e1[data-upstream='replaced']") =~
               "Replaced"

      for upstream <- ["called", nil, "elsewhere"] do
        assert badge(upstream, nil) |> LazyHTML.query("[data-upstream]") |> Enum.count() == 0
      end
    end

    test "On error has a badge of its own" do
      doc = badge("failed", "ran")
      assert text(doc, "#upstream-e1") =~ "Upstream failed"
      assert text(doc, "#on-error-e1[data-on-error='ran']") =~ "On error ran"

      assert badge("not_called", "answered") |> text("#on-error-e1[data-on-error='answered']") =~
               "On error"

      assert badge("called", nil) |> LazyHTML.query("[data-on-error]") |> Enum.count() == 0
    end

    test "the monitor row carries them in its Pipelines column", %{conn: conn, rows: rows} do
      {:ok, view, _html} = live(conn, "/monitor")

      assert has_element?(view, "#upstream-#{rows.failed_ran.id}", "Upstream failed")
      assert has_element?(view, "#on-error-#{rows.failed_ran.id}", "On error ran")
      refute has_element?(view, "#upstream-#{rows.called.id}")
      refute has_element?(view, "#upstream-#{rows.legacy.id}")
    end

    test "the Pipelines cell stays blank when no pipeline ran", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor")

      mock =
        broadcast_exchange(view, "https://live.example.test/mock", %{
          upstream: "not_called",
          test_executed: true
        })

      failed = broadcast_exchange(view, "https://live.example.test/down", %{upstream: "failed"})

      assert has_element?(view, row(mock.id))
      refute has_element?(view, "#upstream-#{mock.id}")
      refute has_element?(view, "#upstream-#{failed.id}")
    end

    test "the pills sit under the timing badge, compact only with two of them",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor")

      applied =
        broadcast_exchange(view, "https://live.example.test/applied", %{
          upstream: "failed",
          on_error: "answered",
          pipelines_applied: true,
          pipeline_evaluation_mode: :interpreted
        })

      plain =
        broadcast_exchange(view, "https://live.example.test/plain", %{
          upstream: "called",
          pipelines_applied: true,
          pipeline_evaluation_mode: :interpreted
        })

      assert has_element?(view, "#pipelines-badge-#{applied.id}.text-\\[10px\\]")
      assert has_element?(view, "#upstream-#{applied.id}", "Upstream failed")
      assert has_element?(view, "#on-error-#{applied.id}", "On error")

      single =
        broadcast_exchange(view, "https://live.example.test/single", %{
          upstream: "not_called",
          pipelines_applied: true,
          pipeline_evaluation_mode: :interpreted
        })

      assert has_element?(view, "#upstream-#{single.id}", "Not called")
      refute has_element?(view, "#pipelines-badge-#{single.id}.text-\\[10px\\]")

      assert has_element?(view, "#pipelines-badge-#{plain.id}")
      refute has_element?(view, "#pipelines-badge-#{plain.id}.text-\\[10px\\]")
      refute has_element?(view, "#upstream-#{plain.id}")
    end

    test "Transport says what the upstream did when no pipeline or mock explains it" do
      assert HttpExchangeComponents.transport_upstream_text(%{upstream: "called"}) ==
               "The upstream answered."

      assert HttpExchangeComponents.transport_upstream_text(%{
               upstream: "failed",
               on_error: "ran"
             }) ==
               "The upstream failed; Termination says how."

      assert HttpExchangeComponents.transport_upstream_text(%{
               upstream: "not_called",
               termination: :proxy_refused
             }) =~ "the proxy refused the request"

      # A pipeline's answer, a replaced response and a mock are told elsewhere.
      for exchange <- [
            %{upstream: "not_called", answered_by: "pipeline", pipelines_applied: true},
            %{upstream: "replaced", answered_by: "pipeline"},
            %{upstream: "not_called", test_executed: true},
            %{}
          ] do
        assert HttpExchangeComponents.transport_upstream_text(exchange) == nil
      end
    end

    test "Pipelines names the pipeline and the step" do
      info = [%{id: "p1", name: "Demo 01"}, %{id: "p5", name: "Demo 05"}]

      answered = %{
        upstream: "not_called",
        answered_by: "pipeline",
        pipelines_applied: true,
        pipeline_stop: %{"answered_by" => %{"pipeline_id" => "p1", "step_id" => "answer-hello"}}
      }

      assert HttpExchangeComponents.pipeline_outcome_text(answered, info) ==
               "Not called: answered on the request by step answer-hello of Demo 01."

      on_error = %{
        upstream: "failed",
        on_error: "answered",
        answered_by: "pipeline",
        pipelines_applied: true,
        pipeline_stop: %{
          "answered_by" => %{"pipeline_id" => "p5", "step_id" => "answer-down"},
          "handled_by" => "p5",
          "error" => %{"type" => "connection", "message" => "DNS resolution failed"}
        }
      }

      assert HttpExchangeComponents.pipeline_outcome_text(on_error, info) ==
               "On error of Demo 05 answered the upstream failure " <>
                 "(connection: DNS resolution failed) with step answer-down."

      ran = %{
        upstream: "failed",
        on_error: "ran",
        pipelines_applied: true,
        pipeline_stop: %{"handled_by" => "p5"}
      }

      assert HttpExchangeComponents.pipeline_outcome_text(ran, info) ==
               "On error of Demo 05 ran on the upstream failure and did not answer, " <>
                 "so the error stood."

      fail_closed = %{
        upstream: "not_called",
        pipelines_applied: true,
        pipeline_stop: %{"error" => %{"type" => "blocked", "step_id" => "deny"}}
      }

      assert HttpExchangeComponents.pipeline_outcome_text(fail_closed, info) ==
               "Not called: step deny failed (blocked) and nothing answered, " <>
                 "so the proxy answered 502."

      replaced = %{
        upstream: "replaced",
        answered_by: "pipeline",
        pipelines_applied: true,
        pipeline_stop: %{"answered_by" => %{"pipeline_id" => "p1", "step_id" => "swap"}}
      }

      assert HttpExchangeComponents.pipeline_outcome_text(replaced, info) ==
               "The upstream answered and step swap of Demo 01 replaced its response."

      assert HttpExchangeComponents.pipeline_outcome_text(
               %{upstream: "called", pipelines_applied: true},
               info
             ) == nil
    end
  end
end
