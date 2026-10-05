defmodule ReactiveProxyWeb.PipelinesLive.ExecutionsBodyViewsTest do
  @moduledoc """
  An execution of a pipeline with body transformations shows, in its expanded
  row, what they did on each side (applied, unchanged or skipped, why, and
  the actions that were skipped) and, on demand, the exchange's body before
  and after the pipelines side by side, masked like the monitor masks it. An
  exchange retention has removed says so.
  """

  # async: false — the LiveView process reads the application-wide settings
  # cache, so the tenant's mask patterns have to be in the global one.
  use ReactiveProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers
  import ReactiveProxy.PipelineFactory

  alias ReactiveProxy.MaskingFixtures
  alias ReactiveProxy.Pipelines.PipelineExecution
  alias ReactiveProxy.Proxy.HttpExchange
  alias ReactiveProxy.SettingsCache

  @mask ReactiveProxy.Settings.default_mask_value()
  @card "4111-2222-3333"

  @outcome %{
    "body" => %{
      "request" => %{
        "status" => "applied",
        "skipped" => [%{"action" => "replace", "reason" => "pattern does not compile"}]
      },
      "response" => %{"status" => "skipped", "reason" => "body over the cap"}
    }
  }

  setup %{conn: conn} do
    tenant =
      create_tenant(%{
        mask_body_patterns: [~s("card":\\s*"[^"]*")],
        allow_filter_on_masked_data: false
      })

    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    admin = MaskingFixtures.member(tenant, "tenant_admin")

    pipeline =
      insert_pipeline(%{
        tenant_id: tenant.id,
        name: "Body Pipeline",
        host_pattern: "body.example.test",
        priority: 10
      })

    {:ok, conn: log_in_user(conn, admin), tenant: tenant, admin: admin, pipeline: pipeline}
  end

  defp exchange(tenant) do
    request = ~s({"note": "before-marker", "card": "#{@card}"})
    after_pipelines = ~s({"note": "after-marker", "card": "#{@card}"})

    HttpExchange
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      method: "POST",
      url: "https://body.example.test/pay",
      status_code: 200,
      response_time_us: 1_000,
      client_ip: "127.0.0.1",
      client_protocol: "HTTP/1.1",
      upstream_protocol: "HTTP/1.1",
      direction: :forward,
      request_headers: %{"content-type" => "application/json"},
      response_headers: %{"content-type" => "application/json"},
      query_params: %{},
      request_storage_type: :inline_text,
      request_text_body: request,
      request_body_size: byte_size(request),
      request_content_type: "application/json",
      response_body_size: 0,
      requested_at: DateTime.utc_now(),
      responded_at: DateTime.utc_now()
    })
    |> Ash.Changeset.force_change_attribute(:rewritten_bodies, %{
      "request" => %{
        "size" => byte_size(after_pipelines),
        "content_type" => "application/json",
        "storage_type" => "inline_text",
        "text" => after_pipelines
      }
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp execution(ctx, exchange_id) do
    PipelineExecution
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: ctx.tenant.id,
      pipeline_id: ctx.pipeline.id,
      exchange_id: exchange_id,
      method: "POST",
      original_url: "https://body.example.test/pay",
      transformed_url: "https://body.example.test/pay",
      conditions_matched: true,
      summary: @outcome,
      execution_time_us: 900,
      success: true
    })
    |> Ash.create!(tenant: ctx.tenant.id, authorize?: false)
  end

  defp open_row(conn, execution_id) do
    {:ok, view, _html} = live(conn, "/pipelines?pipelines_tab=executions&time_range=60")
    assert_row_rendered(view, execution_id)

    view
    |> element("#pipeline-executions-tab [data-row-id='#{execution_id}'] .main-row-content")
    |> render_click()

    view
  end

  defp text_of(view, selector), do: view |> element(selector) |> render()

  test "shows each side's outcome, then the body before and after on demand", ctx do
    ex = exchange(ctx.tenant)
    exec = execution(ctx, ex.id)
    view = open_row(ctx.conn, exec.id)

    base = "#body-transformation-#{exec.id}"

    request = text_of(view, "#{base}-request")
    assert request =~ "applied"
    assert request =~ "skipped replace: pattern does not compile"

    response = text_of(view, "#{base}-response")
    assert response =~ "skipped"
    assert response =~ "body over the cap"

    # Nothing is read until asked for.
    refute has_element?(view, "#{base}-request-bodies")

    view |> element("#{base}-toggle") |> render_click()

    before = text_of(view, "#{base}-request-bodies-before")
    assert before =~ "before-marker"
    refute before =~ "after-marker"

    after_pipelines = text_of(view, "#{base}-request-bodies-after")
    assert after_pipelines =~ "after-marker"
    refute after_pipelines =~ "before-marker"

    # Masked on both sides, as the monitor masks them.
    refute before =~ @card
    refute after_pipelines =~ @card
    assert after_pipelines =~ @mask

    # The response was not rewritten (and had no body).
    response_bodies = text_of(view, "#{base}-response-bodies")
    assert response_bodies =~ "no body was sent"
    assert response_bodies =~ "left this body as it was"

    # Neither pane offers the monitor's Prettify / Raw buttons, which this
    # page does not handle.
    refute has_element?(view, "#{base} [phx-click='show_raw_body']")
    refute has_element?(view, "#{base} [phx-click='prettify_body']")

    # A second click hides them again.
    view |> element("#{base}-toggle") |> render_click()
    refute has_element?(view, "#{base}-request-bodies")
  end

  test "an exchange that is no longer stored says so", ctx do
    exec = execution(ctx, Ash.UUIDv7.generate())
    view = open_row(ctx.conn, exec.id)

    base = "#body-transformation-#{exec.id}"
    view |> element("#{base}-toggle") |> render_click()

    assert text_of(view, "#{base}-request-bodies") =~ "no longer stored"
  end

  test "an execution without an exchange shows the outcome and no button", ctx do
    exec = execution(ctx, nil)
    view = open_row(ctx.conn, exec.id)

    base = "#body-transformation-#{exec.id}"
    assert has_element?(view, "#{base}-request")
    refute has_element?(view, "#{base}-toggle")
  end

  defp assert_row_rendered(view, id, tries \\ 50) do
    if render(view) =~ "data-row-id=\"#{id}\"" do
      :ok
    else
      if tries == 0 do
        flunk("row #{id} never appeared")
      else
        Process.sleep(20)
        assert_row_rendered(view, id, tries - 1)
      end
    end
  end
end
