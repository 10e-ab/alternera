defmodule AlterneraProxyWeb.PipelinesLive.ExecutionsRowChangesTest do
  @moduledoc """
  An expanded row of the Pipelines page's Executions tab is laid out like the
  Pipeline Executions modal: the pipeline's steps and the execution's details
  on one side, what the pipelines changed on the exchange on the other, the
  View Exchange / Edit Pipeline actions under both. The exchange is read
  only when a row expands; one retention has removed says so, and an
  execution without an exchange shows no changes at all.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.PipelineFactory

  alias AlterneraProxy.Pipelines.PipelineExecution
  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxyWeb.Live.Shared.ExpansionIds

  @original "https://changes.example.test/old"
  @transformed "https://changes.example.test/new"

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "rowchanges#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    pipeline =
      insert_pipeline(%{
        tenant_id: tenant.id,
        name: "Changes Pipeline",
        host_pattern: "changes.example.test",
        priority: 10
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant, pipeline: pipeline}
  end

  defp exchange(tenant) do
    HttpExchange
    |> Ash.Changeset.for_create(:create, %{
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
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp execution(ctx, exchange_id) do
    PipelineExecution
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: ctx.tenant.id,
      pipeline_id: ctx.pipeline.id,
      exchange_id: exchange_id,
      method: "GET",
      original_url: @original,
      transformed_url: @transformed,
      conditions_matched: true,
      summary: %{
        "steps" => [
          %{"plugin" => "rewrite", "outcome" => "applied", "summary" => %{}}
        ]
      },
      execution_time_us: 900,
      success: true
    })
    |> Ash.create!(tenant: ctx.tenant.id, authorize?: false)
  end

  defp open_row(conn, execution_id) do
    {:ok, view, _html} = live(conn, "/pipelines?pipelines_tab=executions&time_range=60")
    assert_row_rendered(view, execution_id)

    # Collapsed: no exchange is read, nothing of the details is rendered.
    refute has_element?(view, "#pipeline-changes-#{execution_id}")

    view
    |> element("#pipeline-executions-tab [data-row-id='#{execution_id}'] .main-row-content")
    |> render_click()

    view
  end

  test "an expanded row shows the steps, the details and the changes on the exchange", ctx do
    ex = exchange(ctx.tenant)
    exec = execution(ctx, ex.id)
    view = open_row(ctx.conn, exec.id)

    row = "#pipeline-execution-row-#{exec.id}"

    # Left: the steps, listed open with their outcome badges, and the details.
    assert has_element?(view, "#{row} #steps-#{exec.id}-list-1[data-step-outcome='applied']")
    assert has_element?(view, "#{row} #copy-execution-id-#{exec.id}")
    # The old URL Transformation column is gone.
    refute has_element?(view, "#{row} #copy-transformed-url-#{exec.id}")

    # Right: what the pipelines changed on the exchange.
    assert has_element?(view, "#{row} #pipeline-changes-#{exec.id}[data-state='ok']")

    assert view |> element("#pipeline-changes-#{exec.id}-request-url") |> render() =~
             "/new"

    # The actions stay, under both columns.
    assert has_element?(
             view,
             "#pipeline-execution-actions-#{exec.id} a[href='/search?exchange_id=#{ex.id}']" <>
               "[data-workbench-open='exchange:#{ex.id}']"
           )

    assert has_element?(
             view,
             "#pipeline-execution-actions-#{exec.id} " <>
               "a[href^='/pipelines/#{ctx.pipeline.id}/flow?exchange=#{ex.id}']",
             "View pipeline"
           )

    # Collapsing drops the details again.
    view
    |> element("#pipeline-executions-tab [data-row-id='#{exec.id}'] .main-row-content")
    |> render_click()

    refute has_element?(view, "#pipeline-changes-#{exec.id}")
  end

  test "an exchange that is no longer stored says so", ctx do
    exec = execution(ctx, Ash.UUIDv7.generate())
    view = open_row(ctx.conn, exec.id)

    assert has_element?(view, "#pipeline-changes-#{exec.id}[data-state='gone']")
    assert has_element?(view, "#pipeline-changes-#{exec.id}-gone")
    assert has_element?(view, "#steps-#{exec.id}-list-1")
  end

  test "an execution without an exchange shows its steps and no changes", ctx do
    exec = execution(ctx, nil)
    view = open_row(ctx.conn, exec.id)

    assert has_element?(view, "#steps-#{exec.id}-list-1")
    refute has_element?(view, "#pipeline-changes-#{exec.id}")
    refute has_element?(view, "#pipeline-execution-actions-#{exec.id} a", "View Exchange")
  end

  test "a body transformation shows each side's outcome; the bodies are in the changes", ctx do
    before = ~s({"note": "before-marker"})
    after_pipelines = ~s({"note": "after-marker"})

    ex =
      HttpExchange
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: ctx.tenant.id,
        method: "POST",
        url: @transformed,
        status_code: 200,
        response_time_us: 1_000,
        client_ip: "127.0.0.1",
        client_protocol: "HTTP/1.1",
        upstream_protocol: "HTTP/1.1",
        direction: :forward,
        request_headers: %{"content-type" => "application/json"},
        response_headers: %{},
        query_params: %{},
        request_storage_type: :inline_text,
        request_text_body: before,
        request_body_size: byte_size(before),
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
      |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)

    exec =
      PipelineExecution
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: ctx.tenant.id,
        pipeline_id: ctx.pipeline.id,
        exchange_id: ex.id,
        method: "POST",
        original_url: @transformed,
        transformed_url: @transformed,
        conditions_matched: true,
        summary: %{
          "body" => %{
            "request" => %{
              "status" => "applied",
              "skipped" => [%{"action" => "replace", "reason" => "pattern does not compile"}]
            },
            "response" => %{"status" => "skipped", "reason" => "body over the cap"}
          }
        },
        execution_time_us: 900,
        success: true
      })
      |> Ash.create!(tenant: ctx.tenant.id, authorize?: false)

    view = open_row(ctx.conn, exec.id)
    base = "#body-transformation-#{exec.id}"

    # Left: what the body transformation did on each side.
    request = view |> element("#{base}-request") |> render()
    assert request =~ "applied"
    assert request =~ "skipped replace: pattern does not compile"

    response = view |> element("#{base}-response") |> render()
    assert response =~ "skipped"
    assert response =~ "body over the cap"

    # The outcome carries no body toggle of its own: the bodies before and
    # after are in the changes beside it.
    refute has_element?(view, "#{base} button")

    body = "#pipeline-changes-#{exec.id}-request-body"
    assert has_element?(view, "#{body}[data-changed='true']")
    assert view |> element(body) |> render() =~ "after-marker"
  end

  test "a row expanded from the URL reads its changes on load", ctx do
    ex = exchange(ctx.tenant)
    exec = execution(ctx, ex.id)
    expanded = ExpansionIds.to_param(MapSet.new([to_string(exec.id)]))

    {:ok, view, _html} =
      live(
        ctx.conn,
        "/pipelines?pipelines_tab=executions&time_range=60&pipelines_exec_expanded=#{expanded}"
      )

    assert_row_rendered(view, exec.id)
    assert has_element?(view, "#pipeline-changes-#{exec.id}[data-state='ok']")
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
