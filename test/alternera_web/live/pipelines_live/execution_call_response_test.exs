defmodule AlterneraWeb.PipelinesLive.ExecutionCallResponseTest do
  @moduledoc """
  A step's HTTP calls in an execution's steps (a Request or External step's
  `calls`) each get a Response toggle that reads the call's own exchange
  when opened (`AlterneraWeb.Components.CallResponse`): its status,
  Content-Type and body, masked as the exchange details mask it. Wired in
  the Executions tab and the Pipeline Executions modal; a host that does not
  say who is viewing lists the calls without it.

  `capture_log/1` takes the whole node's log, other async tests' lines
  included, so a log assertion names the exchange id this test made up.
  """

  use AlterneraWeb.ConnCase, async: true

  import ExUnit.CaptureLog
  import Alternera.LogLevelHelpers, only: [raise_module_level: 2]
  import Phoenix.LiveViewTest

  import Alternera.TestHelpers
  import Alternera.PipelineFactory

  alias Alternera.Pipelines.PipelineExecution
  alias Alternera.Proxy.HttpExchange
  alias Alternera.SettingsCache
  alias AlterneraWeb.Components.CallResponse
  alias AlterneraWeb.Components.PipelineExecutionComponents

  @mask Alternera.Settings.default_mask_value()
  @card "4111-5555-6666"
  @call_url "https://callresp.example.test/api/customer"

  setup %{conn: conn} do
    tenant =
      create_tenant(%{
        name: "T#{System.unique_integer([:positive])}",
        mask_body_patterns: [~s("card":\\s*"[^"]*")]
      })

    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    user =
      create_user(%{
        email: "callresp#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id,
        role: :tenant_admin,
        timezone: "UTC"
      })

    pipeline =
      insert_pipeline(%{
        tenant_id: tenant.id,
        name: "Call Response Pipeline",
        host_pattern: "callresp.example.test",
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
          url: "https://callresp.example.test/front",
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

  # The exchange a Request step's call recorded: a JSON answer with a card
  # number the tenant's body patterns mask.
  defp call_exchange(tenant) do
    body = ~s({"name":"Ada","card":"#{@card}"})

    exchange(tenant, %{
      method: "POST",
      url: @call_url,
      status_code: 201,
      response_headers: %{"content-type" => "application/json"},
      response_content_type: "application/json",
      response_storage_type: :inline_text,
      response_text_body: body,
      response_body_size: byte_size(body)
    })
  end

  # The client's exchange, and the execution on it whose Request step made
  # one call, recorded as `call_exchange_id`.
  defp record(ctx, call_exchange_id) do
    front = exchange(ctx.tenant, %{applied_pipeline_ids: [ctx.pipeline.id]})

    execution =
      PipelineExecution
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: ctx.tenant.id,
        pipeline_id: ctx.pipeline.id,
        exchange_id: front.id,
        method: "GET",
        original_url: front.url,
        transformed_url: front.url,
        conditions_matched: true,
        summary: %{
          "steps" => [
            %{
              "plugin" => "request",
              "step_id" => "lookup",
              "outcome" => "applied",
              "summary" => %{
                "calls" => [
                  %{
                    "attempt" => 1,
                    "method" => "POST",
                    "url" => @call_url,
                    "status" => 201,
                    "time_us" => 330_700,
                    "exchange_id" => call_exchange_id
                  }
                ]
              }
            }
          ]
        },
        execution_time_us: 900,
        success: true
      })
      |> Ash.create!(tenant: ctx.tenant.id, authorize?: false)

    {front, execution}
  end

  # The test config mutes logging; unmute this module's, not every test's.
  defp unmute_log, do: raise_module_level(CallResponse, :warning)

  defp gone_logged?(log, exchange_id),
    do:
      log =~ "[CallResponse] The exchange #{exchange_id} of a pipeline step's call is not stored"

  # The Executions tab's expanded row: `steps_section/1`'s list, step 1, its
  # only summary entry, call 0.
  defp tab_call(execution), do: "#steps-#{execution.id}-list-1-summary-0-0-response"

  defp open_tab_row(conn, execution) do
    {:ok, view, _html} = live(conn, "/pipelines?pipelines_tab=executions")

    view
    |> element("#pipeline-executions-stream [phx-value-id='#{execution.id}']")
    |> render_click()

    view
  end

  describe "the Executions tab" do
    # The expanded row is a stream row: LiveViewTest keeps a stream row as it
    # was first rendered and does not apply a later diff of a component
    # inside it (the browser does, by the component's id), so the opened
    # panel is checked in the modal below; here, that the toggle is there,
    # nothing is read before it is pressed, and pressing it reads the
    # exchange.
    test "each call has a toggle, and nothing is read until it is opened", ctx do
      call = call_exchange(ctx.tenant)
      {_front, execution} = record(ctx, call.id)
      panel = tab_call(execution)

      view = open_tab_row(ctx.conn, execution)

      assert has_element?(view, "#{panel}-toggle[aria-expanded='false'][aria-controls]")
      assert has_element?(view, "#{panel}[data-state='unread'][hidden]")
      refute has_element?(view, "#{panel}-status")
      refute has_element?(view, "#{panel}-body")
    end

    test "opening the call of an exchange that is gone reads it and logs that it is gone", ctx do
      gone = Uniq.UUID.uuid7()
      {_front, execution} = record(ctx, gone)
      panel = tab_call(execution)

      view = open_tab_row(ctx.conn, execution)

      unmute_log()
      log = capture_log(fn -> view |> element("#{panel}-toggle") |> render_click() end)

      assert gone_logged?(log, gone)
    end
  end

  describe "the Pipeline Executions modal" do
    test "the toggle opens the call's status, Content-Type and masked body", ctx do
      call = call_exchange(ctx.tenant)
      {front, execution} = record(ctx, call.id)

      {:ok, view, _html} = live(ctx.conn, "/pipelines?pipeline_executions=#{front.id}")

      panel = modal_call(view, execution)
      assert has_element?(view, "#{panel}-toggle[aria-expanded='false']")
      assert has_element?(view, "#{panel}[data-state='unread'][hidden]")

      view |> element("#{panel}-toggle") |> render_click()

      assert has_element?(view, "#{panel}-toggle[aria-expanded='true']")
      assert has_element?(view, "#{panel}[data-state='ok']")
      refute has_element?(view, "#{panel}[hidden]")
      assert view |> element("#{panel}-status") |> render() =~ "201"
      assert view |> element("#{panel}-content-type") |> render() =~ "application/json"

      body = view |> element("#{panel}-body") |> render()
      # Prettified JSON, masked by the tenant's body patterns.
      assert body =~ "&quot;name&quot;: &quot;Ada&quot;"
      refute body =~ @card
      assert body =~ @mask

      # Closing hides it again.
      view |> element("#{panel}-toggle") |> render_click()
      assert has_element?(view, "#{panel}[hidden]")
      assert has_element?(view, "#{panel}-toggle[aria-expanded='false']")
    end

    test "a call whose exchange is gone says so", ctx do
      gone = Uniq.UUID.uuid7()
      {front, execution} = record(ctx, gone)

      {:ok, view, _html} = live(ctx.conn, "/pipelines?pipeline_executions=#{front.id}")
      panel = modal_call(view, execution)

      unmute_log()
      log = capture_log(fn -> view |> element("#{panel}-toggle") |> render_click() end)

      assert has_element?(view, "#{panel}[data-state='gone']")
      assert has_element?(view, "#{panel}-gone")
      refute has_element?(view, "#{panel}-body")
      assert gone_logged?(log, gone)
    end
  end

  describe "the Workbench's Pipeline Executions tab" do
    test "opens the call's response, its ids prefixed", ctx do
      set_feature_flag(:workbench_enabled, true)
      call = call_exchange(ctx.tenant)
      {front, execution} = record(ctx, call.id)

      {:ok, view, _html} = live_isolated(ctx.conn, AlterneraWeb.WorkbenchLive, session: %{})

      render_hook(view, "init", %{
        "url" => "http://localhost/monitor?monitor_tab=http",
        "stored" => nil
      })

      render_hook(view, "open", %{"item" => "pipeline-executions:#{front.id}"})

      panel = modal_call(view, execution, "p0-wb-")
      assert panel =~ "#p0-wb-"

      view |> element("#{panel}-toggle") |> render_click()

      assert has_element?(view, "#{panel}[data-state='ok']")
      assert view |> element("#{panel}-status") |> render() =~ "201"
      refute view |> element("#{panel}-body") |> render() =~ @card
    end
  end

  # The modal's card puts the step under its section's group; the panel is
  # found by its call, the first of the step's only summary entry.
  defp modal_call(view, execution, prefix \\ "") do
    [id] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(
        "##{prefix}pipeline-execution-card-#{execution.id} [data-call-response] > div[id$='-summary-0-0-response']"
      )
      |> LazyHTML.attribute("id")

    "#" <> id
  end

  describe "a host that does not opt in" do
    test "lists the call without the toggle" do
      html =
        render_component(&PipelineExecutionComponents.step_outcomes/1,
          id: "steps",
          steps: [
            %{
              "plugin" => "request",
              "outcome" => "applied",
              "summary" => %{
                "calls" => [
                  %{"method" => "GET", "url" => @call_url, "status" => 200, "exchange_id" => "x"}
                ]
              }
            }
          ]
        )

      doc = LazyHTML.from_fragment(html)
      assert doc |> LazyHTML.query("#steps-1-summary-0-0") |> Enum.count() == 1
      assert doc |> LazyHTML.query("#steps-1-summary-0-0-exchange") |> Enum.count() == 1
      assert doc |> LazyHTML.query("[data-call-response]") |> Enum.count() == 0
      assert doc |> LazyHTML.query("#steps-1-summary-0-0-response-toggle") |> Enum.count() == 0
    end
  end
end
