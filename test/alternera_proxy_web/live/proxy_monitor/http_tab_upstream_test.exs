defmodule AlterneraProxyWeb.ProxyMonitor.HttpTabUpstreamTest do
  @moduledoc """
  Monitor HTTP tab "Upstream" and "On error" filters, and the badges in the
  Pipelines column.

  `http_exchanges.upstream` says what happened to the upstream ("called",
  "not_called", "failed", "replaced"); `on_error` whether a pipeline's On
  error ran ("answered", "ran"). Each has a filter that narrows loaded rows
  and live rows and survives in the URL, like `termination`. The Pipelines
  column badges "failed" and "replaced", never "called" or "not_called"
  (an answer-only site has no upstream to call); the expanded row says it
  in words.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.ListFixtures, only: [create_http_exchange: 2]
  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]

  alias AlterneraProxyWeb.Components.HttpExchangeComponents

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

    {:ok, tenant: tenant, conn: log_in_user(conn, user), rows: rows}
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
      render_async(view, 5_000)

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
      render_async(view, 5_000)
      assert shown(view, rows) == names(rows)
    end

    test "each upstream value narrows to its rows", %{conn: conn, rows: rows} do
      {:ok, view, _html} = live(conn, "/monitor")
      render_async(view, 5_000)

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
      render_async(view, 5_000)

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
      render_async(view, 5_000)

      assert has_element?(view, "#upstream-filter option[value='failed'][selected]")
      assert has_element?(view, "#on-error-filter option[value='ran'][selected]")
      assert shown(view, rows) == [:failed_ran]
    end

    test "form changes are written back to the URL", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor")
      render_async(view, 5_000)

      change(view, %{"upstream" => "not_called"})

      assert_patch(view)
      |> then(fn path -> assert path =~ "upstream=not_called" end)
    end

    test "Clear resets both to All", %{conn: conn, rows: rows} do
      {:ok, view, _html} = live(conn, "/monitor?upstream=failed&on_error=any")
      render_async(view, 5_000)

      view |> element("[phx-click='clear_filters']") |> render_click()

      assert has_element?(view, "#upstream-filter option[value=''][selected]")
      assert has_element?(view, "#on-error-filter option[value=''][selected]")
      assert shown(view, rows) == names(rows)
    end

    test "unknown values are ignored", %{conn: conn, rows: rows} do
      {:ok, view, _html} = live(conn, "/monitor?upstream=nobody&on_error=sometimes")
      render_async(view, 5_000)
      assert shown(view, rows) == names(rows)
    end
  end

  describe "the filters on live exchanges" do
    test "an upstream filter admits a matching broadcast and hides a keyless one",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor?upstream=not_called")
      render_async(view, 5_000)

      keyless = broadcast_exchange(view, "https://live.example.test/no-key", %{})

      local =
        broadcast_exchange(view, "https://live.example.test/local", %{upstream: "not_called"})

      assert has_element?(view, row(local.id))
      refute has_element?(view, row(keyless.id))
    end

    test "an On error filter admits a broadcast whose On error ran", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor?on_error=any")
      render_async(view, 5_000)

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

    test "a failed or replaced upstream has its badge" do
      assert badge("failed", nil) |> text("#upstream-e1[data-upstream='failed']") =~
               "Upstream failed"

      assert badge("replaced", nil) |> text("#upstream-e1[data-upstream='replaced']") =~
               "Replaced"

      for upstream <- ["called", "not_called", nil, "elsewhere"] do
        assert badge(upstream, nil) |> LazyHTML.query("[data-upstream]") |> Enum.count() == 0
      end
    end

    test "On error has a badge of its own" do
      doc = badge("failed", "ran")
      assert text(doc, "#upstream-e1") =~ "Upstream failed"
      assert text(doc, "#on-error-e1[data-on-error='ran']") =~ "On error ran"

      doc = badge("not_called", "answered")
      assert text(doc, "#on-error-e1[data-on-error='answered']") =~ "On error"
      assert doc |> LazyHTML.query("[data-upstream]") |> Enum.count() == 0

      assert badge("called", nil) |> LazyHTML.query("[data-on-error]") |> Enum.count() == 0
    end

    test "the monitor row carries them in its Pipelines column", %{conn: conn, rows: rows} do
      {:ok, view, _html} = live(conn, "/monitor")
      render_async(view, 5_000)

      assert has_element?(view, "#upstream-#{rows.failed_ran.id}", "Upstream failed")
      assert has_element?(view, "#on-error-#{rows.failed_ran.id}", "On error ran")
      refute has_element?(view, "#upstream-#{rows.called.id}")
      refute has_element?(view, "#upstream-#{rows.not_called.id}")
      refute has_element?(view, "#upstream-#{rows.legacy.id}")
    end

    test "the Pipelines cell stays blank when no pipeline ran", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor")
      render_async(view, 5_000)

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
      render_async(view, 5_000)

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
          upstream: "replaced",
          pipelines_applied: true,
          pipeline_evaluation_mode: :interpreted
        })

      assert has_element?(view, "#upstream-#{single.id}", "Replaced")
      refute has_element?(view, "#pipelines-badge-#{single.id}.text-\\[10px\\]")

      # Answered on the request: no upstream pill, the timing badge alone.
      answered =
        broadcast_exchange(view, "https://live.example.test/answered", %{
          upstream: "not_called",
          answered_by: "pipeline",
          pipelines_applied: true,
          pipeline_evaluation_mode: :interpreted
        })

      assert has_element?(view, "#pipelines-badge-#{answered.id}")
      refute has_element?(view, "#pipelines-badge-#{answered.id}.text-\\[10px\\]")
      refute has_element?(view, "#upstream-#{answered.id}")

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
             }) == "The proxy refused the request before contacting the upstream."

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

    test "Transport has no Upstream line for an upstream a pipeline left uncalled",
         %{conn: conn, tenant: tenant, rows: rows} do
      refused =
        create_http_exchange(tenant, %{
          url: "https://up.example.test/refused",
          upstream: "not_called",
          termination: :proxy_refused
        })

      {:ok, view, _html} = live(conn, "/monitor")
      render_async(view, 5_000)

      for exchange <- [rows.not_called, refused] do
        view
        |> element("[data-row-id='#{exchange.id}'] .main-row-content")
        |> render_click()
      end

      assert has_element?(view, "#exchange-termination-#{rows.not_called.id}")
      refute has_element?(view, "#exchange-upstream-#{rows.not_called.id}")

      assert has_element?(
               view,
               "#exchange-upstream-#{refused.id}",
               "The proxy refused the request before contacting the upstream."
             )

      refute has_element?(view, "#exchange-upstream-#{refused.id} [data-upstream]")
    end

    test "the expanded Pipelines group says who answered, with no upstream pill",
         %{conn: conn, tenant: tenant} do
      pipeline = insert_pipeline(%{tenant_id: tenant.id, name: "Answer only"})

      exchange =
        create_http_exchange(tenant, %{
          url: "https://up.example.test/answer-only",
          upstream: "not_called",
          answered_by: "pipeline",
          applied_pipeline_ids: [pipeline.id]
        })

      {:ok, view, _html} = live(conn, "/monitor")
      render_async(view, 5_000)

      view
      |> element("[data-row-id='#{exchange.id}'] .main-row-content")
      |> render_click()

      outcome = "#exchange-pipeline-outcome-#{exchange.id}"
      assert has_element?(view, outcome, "Answered on the request by")
      refute has_element?(view, "#{outcome} [data-upstream]")
      refute has_element?(view, "#upstream-#{exchange.id}")
    end

    test "a mock in a pipeline's place: the Pipelines group says so (spec 067)",
         %{conn: conn, tenant: tenant} do
      pipeline = insert_pipeline(%{tenant_id: tenant.id, name: "Maintenance"})

      exchange =
        create_http_exchange(tenant, %{
          url: "https://up.example.test/maintenance",
          upstream: "not_called",
          answered_by: "mock",
          executed_test_id: Ecto.UUID.generate(),
          applied_pipeline_ids: [pipeline.id]
        })

      {:ok, view, _html} = live(conn, "/monitor")
      render_async(view, 5_000)

      view
      |> element("[data-row-id='#{exchange.id}'] .main-row-content")
      |> render_click()

      outcome = "#exchange-pipeline-outcome-#{exchange.id}"
      assert has_element?(view, outcome, "Answered on the request by a mock")
      refute has_element?(view, "#{outcome} [data-upstream]")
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
               "Answered on the request by step answer-hello of Demo 01."

      mock = %{
        upstream: "not_called",
        answered_by: "mock",
        pipelines_applied: true,
        pipeline_stop: %{
          "answered_by" => %{"test_id" => "t1"},
          "replaced_answer_of" => %{"pipeline_id" => "p1", "step_id" => "answer-hello"}
        }
      }

      assert HttpExchangeComponents.pipeline_outcome_text(mock, info) ==
               "Answered on the request by a mock, in place of the answer of " <>
                 "step answer-hello of Demo 01."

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
               "Step deny failed (blocked) and nothing answered, " <>
                 "so the proxy answered 502."

      # Without the error's step the failure still opens the sentence.
      assert HttpExchangeComponents.pipeline_outcome_text(
               %{upstream: "not_called", pipelines_applied: true},
               info
             ) == "A step failed and nothing answered, so the proxy answered 502."

      # On error answering on the request is its own sentence, with nothing
      # in front of it.
      on_error_on_request = %{
        upstream: "not_called",
        on_error: "answered",
        answered_by: "pipeline",
        pipelines_applied: true,
        pipeline_stop: %{
          "answered_by" => %{"pipeline_id" => "p5", "step_id" => "answer-denied"},
          "handled_by" => "p5",
          "error" => %{"type" => "blocked", "step_id" => "deny"}
        }
      }

      assert HttpExchangeComponents.pipeline_outcome_text(on_error_on_request, info) ==
               "On error of Demo 05 answered the error from step deny (blocked) " <>
                 "with step answer-denied."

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
