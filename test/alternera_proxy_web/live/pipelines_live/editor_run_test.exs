defmodule AlterneraProxyWeb.PipelinesLive.EditorRunTest do
  @moduledoc """
  Running a step that reaches outside the proxy from its card in the
  pipeline editor: the cue on the step card and in the picker, Run for an
  editor of a saved pipeline (not for a read-only member, whose events are
  refused), the saved output with its status on the card and, read-only,
  in the preview, Stale once the step changes, Forget, and Use the
  recorded call when the pipeline's execution for the exchange recorded a
  call.

  async: false: the forward side's stub is installed through the
  application env.
  """
  use AlterneraProxyWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.PipelineFactory
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.PipelineExecution
  alias AlterneraProxy.Proxy.HttpExchange

  require Ash.Query

  defmodule StubCall do
    @moduledoc false

    # Tells the test, whose pid the env holds, that a call went out.
    def request(call, _opts) do
      send(Application.fetch_env!(:alternera_proxy, :editor_run_test_pid), {:called, call})

      {:ok,
       %{
         status: 201,
         headers: [{"content-type", "application/json"}],
         body: ~s({"ok":true}),
         exchange_id: Application.fetch_env!(:alternera_proxy, :editor_run_test_call_id)
       }}
    end
  end

  @card "pipeline-step-before-0"

  setup %{conn: conn} do
    previous = Application.get_env(:alternera_proxy, :forward_call)
    Application.put_env(:alternera_proxy, :forward_call, StubCall)
    Application.put_env(:alternera_proxy, :editor_run_test_pid, self())
    Application.put_env(:alternera_proxy, :editor_run_test_call_id, Ecto.UUID.generate())

    on_exit(fn ->
      Application.delete_env(:alternera_proxy, :editor_run_test_pid)
      Application.delete_env(:alternera_proxy, :editor_run_test_call_id)

      if previous,
        do: Application.put_env(:alternera_proxy, :forward_call, previous),
        else: Application.delete_env(:alternera_proxy, :forward_call)
    end)

    tenant = create_tenant(%{name: "Run Tenant #{System.unique_integer([:positive])}"})

    bot =
      create_proxy_user(tenant, %{
        display_name: "Lookup bot",
        auth_methods: [:password],
        auth_match: :any,
        pipelines_may_act_as: true
      })

    exchange = exchange(tenant, "https://shop.example.test/orders/7")

    pipeline =
      create_pipeline(tenant, %{
        source_exchange_id: exchange.id,
        on_receive: [
          %{
            "id" => "lookup",
            "plugin" => "request",
            "settings" => %{
              "method" => "GET",
              "url" => "https://api.example.test/lookup",
              "target" => %{"in" => "vars", "name" => "result"},
              "proxy_user_id" => bot.id
            }
          }
        ]
      })

    {:ok, conn: conn, tenant: tenant, exchange: exchange, pipeline: pipeline}
  end

  defp exchange(tenant, url, attrs \\ %{}) do
    HttpExchange
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          method: "GET",
          url: url,
          status_code: 200,
          request_headers: %{},
          response_headers: %{"content-type" => "application/json"},
          response_text_body: ~s({"ok":true}),
          response_content_type: "application/json",
          client_ip: "127.0.0.1",
          requested_at: DateTime.utc_now()
        },
        attrs
      )
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp create_pipeline(tenant, attrs) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      PipelineFactory.to_flow(
        Map.merge(
          %{
            tenant_id: tenant.id,
            name: "Run #{System.unique_integer([:positive])}",
            host_pattern: "shop.example.test",
            priority: 50
          },
          attrs
        )
      ),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp sign_in(conn, tenant, role), do: log_in_user(conn, MaskingFixtures.member(tenant, role))

  defp edit(conn, pipeline) do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    view
  end

  defp stored_outputs(pipeline) do
    id = pipeline.id

    Pipeline
    |> Ash.Query.filter(id == ^id)
    |> Ash.Query.select([:id, :step_outputs])
    |> Ash.read_one!(tenant: pipeline.tenant_id, authorize?: false)
    |> Map.fetch!(:step_outputs)
  end

  defp run(view) do
    view |> element("#pipeline-step-run-lookup") |> render_click()
    render_async(view)
  end

  test "the cue marks a step that reaches outside, on its card and in the picker", %{
    conn: conn,
    pipeline: pipeline
  } do
    view = conn |> sign_in(pipeline_tenant(pipeline), "tenant_admin") |> edit(pipeline)

    assert has_element?(
             view,
             "##{@card}-title ##{@card}-outside[title='Reaches outside the proxy']"
           )

    assert has_element?(view, "#pipeline-preview-request-steps [data-outside]")

    assert has_element?(
             view,
             "#pipeline-add-step-before option[value='request'][data-outside]"
           )

    refute has_element?(
             view,
             "#pipeline-add-step-before option[value='rewrite'][data-outside]"
           )

    view
    |> element("#pipeline-add-step-before")
    |> render_change(%{
      "_target" => ["add_step", "before"],
      "add_step" => %{"before" => "rewrite"}
    })

    assert has_element?(view, "#pipeline-step-before-1[data-plugin='rewrite']")
    refute has_element?(view, "#pipeline-step-before-1-outside")
    refute has_element?(view, "#pipeline-step-before-1 [id^='pipeline-step-run-']")
  end

  test "Run on the card sends the call and keeps the output; Forget drops it", %{
    conn: conn,
    pipeline: pipeline
  } do
    view = conn |> sign_in(pipeline_tenant(pipeline), "tenant_admin") |> edit(pipeline)

    assert has_element?(view, "##{@card} #pipeline-step-run-lookup:not([disabled])", "Run")
    refute has_element?(view, "#pipeline-step-run-lookup", "Run again")

    # Before Run the step runs dry, and both places say so.
    assert has_element?(
             view,
             "##{@card} #pipeline-step-state-lookup[data-state='dry']",
             "Dry run · writes nothing"
           )

    assert has_element?(
             view,
             "#pipeline-preview #pipeline-preview-state-lookup[data-state='dry']"
           )

    refute has_element?(view, "#pipeline-preview-request-steps [class*='border-l-2']")
    refute has_element?(view, "#pipeline-step-output-lookup")
    refute has_element?(view, "#pipeline-preview-output-lookup")
    refute has_element?(view, "#pipeline-step-run-use-recorded-lookup")
    # The preview row offers no buttons.
    refute has_element?(view, "#pipeline-preview [phx-click='run_step']")
    refute_received {:called, _call}

    run(view)

    assert_received {:called, call}
    assert call.url == "https://api.example.test/lookup"

    # On the card: the line, its link and Forget.
    assert has_element?(
             view,
             "##{@card} #pipeline-step-output-lookup[data-source='run']",
             "201"
           )

    assert has_element?(view, "#pipeline-step-output-lookup", "ran")
    assert has_element?(view, "#pipeline-step-run-lookup", "Run again")

    assert has_element?(
             view,
             "#pipeline-step-state-lookup[data-state='ran']",
             "Using output of a run"
           )

    assert has_element?(
             view,
             "#pipeline-preview-state-lookup[data-state='ran']",
             "Using output of a run"
           )

    # The row on real data gets a blue edge.
    assert has_element?(view, "#pipeline-preview-request-steps [class*='border-blue-400']")

    assert has_element?(
             view,
             "#pipeline-step-output-exchange-lookup[href^='/search?exchange_id=']"
           )

    assert has_element?(view, "##{@card} #pipeline-step-output-forget-lookup")
    refute has_element?(view, "#pipeline-step-stale-reason-lookup")
    refute has_element?(view, "#pipeline-step-output-dropped-lookup")

    # In the preview: the same line, read-only, and the call as saved.
    assert has_element?(view, "#pipeline-preview #pipeline-preview-output-lookup", "201")

    assert has_element?(
             view,
             "#pipeline-preview-output-exchange-lookup[href^='/search?exchange_id=']"
           )

    refute has_element?(view, "#pipeline-preview [phx-click='forget_step_output']")
    refute has_element?(view, "#pipeline-preview-stale-reason-lookup")
    assert has_element?(view, "details#pipeline-preview-output-copy-lookup:not([open])")

    assert has_element?(
             view,
             "#pipeline-preview-output-copy-lookup-request",
             "GET https://api.example.test/lookup"
           )

    assert has_element?(view, "#pipeline-preview-output-copy-lookup-response-body", ~s("ok"))
    # The saved output is not listed as a raw summary entry.
    refute render(view) =~ "saved_output"
    refute render(view) =~ "fingerprint"
    refute render(view) =~ "call: %{"
    assert %{"lookup" => _entry} = stored_outputs(pipeline)

    view |> element("#pipeline-step-output-forget-lookup") |> render_click()

    refute has_element?(view, "#pipeline-step-output-lookup")
    refute has_element?(view, "#pipeline-preview-output-lookup")
    assert stored_outputs(pipeline) == %{}
  end

  test "an output reads stale on the card and in the preview once the step's call changes", %{
    conn: conn,
    pipeline: pipeline
  } do
    view = conn |> sign_in(pipeline_tenant(pipeline), "tenant_admin") |> edit(pipeline)
    run(view)
    assert_received {:called, _call}
    refute has_element?(view, "#pipeline-step-stale-reason-lookup")
    refute has_element?(view, "#pipeline-preview-stale-reason-lookup")

    view
    |> element("##{@card}-url")
    |> render_change(%{
      "_target" => ["#{@card}-url"],
      "#{@card}-url" => "https://api.example.test/other"
    })

    for prefix <- ["pipeline-step", "pipeline-preview"] do
      assert has_element?(
               view,
               "##{prefix}-state-lookup[data-state='stale']",
               "Using output of a run · stale"
             )

      assert has_element?(
               view,
               "##{prefix}-stale-reason-lookup",
               "The step now calls GET https://api.example.test/other; " <>
                 "this output came from GET https://api.example.test/lookup."
             )
    end

    assert has_element?(view, "#pipeline-preview-request-steps [class*='border-amber-400']")
    assert has_element?(view, "#pipeline-step-output-lookup")
    assert has_element?(view, "#pipeline-preview-output-lookup")
  end

  test "Run is disabled on the card of an unsaved pipeline", %{
    conn: conn,
    tenant: tenant,
    exchange: exchange
  } do
    conn = sign_in(conn, tenant, "tenant_admin")

    {:ok, view, _html} =
      live(
        conn,
        "/pipelines/new/flow?pipeline_layout=parallel&" <>
          URI.encode_query(from_exchange: exchange.id)
      )

    view
    |> element("#pipeline-add-step-before")
    |> render_change(%{
      "_target" => ["add_step", "before"],
      "add_step" => %{"before" => "request"}
    })

    assert has_element?(
             view,
             "##{@card} button[id^='pipeline-step-run-'][disabled][title^='Save the pipeline first']"
           )
  end

  test "a read-only member sees the output on the card but no buttons, and has the events refused",
       %{conn: conn, pipeline: pipeline} do
    tenant = pipeline_tenant(pipeline)
    admin_view = build_conn() |> sign_in(tenant, "tenant_admin") |> edit(pipeline)
    run(admin_view)
    assert_received {:called, _call}

    view = conn |> sign_in(tenant, "log_viewer") |> edit(pipeline)

    assert has_element?(view, "#pipeline-preview-request-steps [data-outside]")
    assert has_element?(view, "##{@card} #pipeline-step-output-lookup", "ran")
    assert has_element?(view, "##{@card} #pipeline-step-state-lookup[data-state='ran']")
    assert has_element?(view, "#pipeline-preview-output-lookup")
    refute has_element?(view, "#pipeline-step-run-lookup")
    refute has_element?(view, "#pipeline-step-output-forget-lookup")
    refute has_element?(view, "#pipeline-step-run-use-recorded-lookup")

    editor = with_target(view, "[id^='pipeline-editor-component-']")

    # The test env runs at `level: :none`; the refusal's module is let through.
    Logger.put_module_level(AlterneraProxyWeb.PipelineWriteAccess, :warning)
    on_exit(fn -> Logger.delete_module_level(AlterneraProxyWeb.PipelineWriteAccess) end)

    log =
      capture_log(fn ->
        for event <- ["run_step", "forget_step_output", "use_recorded_call"] do
          render_click(editor, event, %{"step-id" => "lookup"})
        end

        render_async(view)
      end)

    assert log =~ "PipelinesLive.Editor run_step refused"
    assert log =~ "PipelinesLive.Editor forget_step_output refused"
    assert log =~ "PipelinesLive.Editor use_recorded_call refused"
    refute_received {:called, _call}
    assert %{"lookup" => _entry} = stored_outputs(pipeline)
  end

  test "Use the recorded call is offered when the exchange's execution recorded one", %{
    conn: conn,
    tenant: tenant,
    exchange: exchange,
    pipeline: pipeline
  } do
    view = conn |> sign_in(tenant, "tenant_admin") |> edit(pipeline)
    refute has_element?(view, "#pipeline-step-run-use-recorded-lookup")

    call =
      exchange(tenant, "https://api.example.test/lookup", %{
        status_code: 202,
        response_text_body: ~s({"recorded":true})
      })

    PipelineExecution
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      pipeline_id: pipeline.id,
      exchange_id: exchange.id,
      method: "GET",
      original_url: exchange.url,
      transformed_url: exchange.url,
      conditions_matched: true,
      success: true,
      summary: %{
        "steps" => [%{"id" => "lookup", "summary" => %{"calls" => [%{"exchange_id" => call.id}]}}]
      }
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)

    view = edit(conn |> sign_in(tenant, "tenant_admin"), pipeline)
    assert has_element?(view, "##{@card} #pipeline-step-run-use-recorded-lookup")
    refute has_element?(view, "#pipeline-preview [phx-click='use_recorded_call']")

    view |> element("#pipeline-step-run-use-recorded-lookup") |> render_click()

    for prefix <- ["pipeline-step", "pipeline-preview"] do
      assert has_element?(
               view,
               "##{prefix}-state-lookup[data-state='recorded']",
               "Using recorded call"
             )
    end

    refute_received {:called, _call}

    assert has_element?(
             view,
             "#pipeline-step-output-lookup[data-source='recorded']",
             "from live traffic"
           )

    assert has_element?(
             view,
             "#pipeline-preview-output-lookup[data-source='recorded']",
             "from live traffic"
           )
  end

  defp pipeline_tenant(pipeline),
    do: Ash.get!(AlterneraProxy.Accounts.Tenant, pipeline.tenant_id, authorize?: false)
end
