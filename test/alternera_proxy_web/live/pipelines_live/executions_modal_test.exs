defmodule AlterneraProxyWeb.PipelinesLive.ExecutionsModalTest do
  @moduledoc """
  The Pipeline Executions modal on the Pipelines page,
  `/pipelines?pipeline_executions=<exchange id>` (spec 066): its home, where
  it and the pipeline editor are one LiveView (`PipelinesLive.Index`), so its
  Edit and the editor's Close back to it are live patches.
  """

  # async: false — the editor's editing sessions run under the application's
  # supervisor and registry.
  use AlterneraProxyWeb.ConnCase, async: false

  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest

  import AlterneraProxy.TestHelpers
  import AlterneraProxy.PipelineFactory

  alias AlterneraProxy.Editing.Sessions
  alias AlterneraProxy.Pipelines.PipelineExecution
  alias AlterneraProxy.Proxy.HttpExchange

  @original "https://pipelinesexec.example.test/old"
  @transformed "https://pipelinesexec.example.test/new"
  @modal "#pipelines-pipeline-executions-modal"

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "pipelinesexec#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id,
        role: :tenant_admin,
        timezone: "UTC"
      })

    pipeline =
      insert_pipeline(%{
        tenant_id: tenant.id,
        name: "Pipelines Exec Pipeline",
        host_pattern: "pipelinesexec.example.test",
        priority: 10
      })

    on_exit(fn ->
      if pid = Sessions.lookup(Sessions.key(tenant.id, :pipeline, pipeline.id)),
        do: DynamicSupervisor.terminate_child(AlterneraProxy.Editing.SessionSupervisor, pid)
    end)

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

  defp record_execution(ctx, ex) do
    PipelineExecution
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: ctx.tenant.id,
      pipeline_id: ctx.pipeline.id,
      exchange_id: ex.id,
      method: "GET",
      original_url: @original,
      transformed_url: @transformed,
      conditions_matched: true,
      summary: %{"steps" => [%{"plugin" => "rewrite", "outcome" => "applied", "summary" => %{}}]},
      execution_time_us: 900,
      success: true
    })
    |> Ash.create!(tenant: ctx.tenant.id, authorize?: false)
  end

  defp transformed_exchange(ctx) do
    ex = exchange(ctx.tenant, %{applied_pipeline_ids: [ctx.pipeline.id]})
    record_execution(ctx, ex)
    ex
  end

  defp home(ex), do: "/pipelines?pipeline_executions=#{ex.id}"

  defp query(url),
    do: url |> URI.parse() |> Map.get(:query) |> Kernel.||("") |> URI.decode_query()

  defp edit_href(view) do
    view
    |> element("#{@modal}-edit")
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.attribute("href")
    |> List.first()
  end

  test "the URL opens it, on the modal stack, patching to the editor's routes", ctx do
    ex = transformed_exchange(ctx)

    {:ok, view, _html} = live(ctx.conn, home(ex))

    assert has_element?(view, "#pipeline-executions-modal-content")

    stack = "#{@modal}-stack[data-stack-key='executions:#{ex.id}']"
    assert has_element?(view, stack <> "[data-stack-param='pipeline_executions']")
    assert has_element?(view, stack <> "[data-stack-patch~='/pipelines/:id/edit']")
    # It is home already: nothing to move to.
    refute has_element?(view, "#{@modal}-stack[data-stack-home]")

    # The editor is not open beside it.
    refute has_element?(view, "#pipeline-editor-form")
  end

  test "a value that opens nothing is refused and taken out, other parameters kept", ctx do
    without = exchange(ctx.tenant, %{})

    for {value, reason} <- [
          {"not-an-id", "not an exchange id"},
          {Uniq.UUID.uuid7(), "not readable"},
          {without.id, "no pipeline ran"}
        ] do
      log =
        capture_log(fn ->
          {:ok, view, _html} =
            live(ctx.conn, "/pipelines?pipelines_view=table&pipeline_executions=#{value}")

          refute has_element?(view, "#pipeline-executions-modal-content"), value

          patched = assert_patch(view)
          assert URI.parse(patched).path == "/pipelines"
          assert query(patched) == %{"pipelines_view" => "table"}
        end)

      assert log =~ "pipeline_executions=#{inspect(value)}", "#{value}: #{log}"
      assert log =~ reason, "#{value}: #{log}"
    end
  end

  test "Escape takes the parameter out and keeps the others", ctx do
    ex = transformed_exchange(ctx)

    {:ok, view, _html} =
      live(ctx.conn, "/pipelines?pipelines_view=table&pipeline_executions=#{ex.id}")

    assert has_element?(view, "#pipeline-executions-modal-content")

    view |> element(@modal) |> render_keydown(%{"key" => "Escape"})

    refute has_element?(view, "#pipeline-executions-modal-content")
    patched = assert_patch(view)
    assert query(patched) == %{"pipelines_view" => "table"}
  end

  test "Close takes the parameter out", ctx do
    ex = transformed_exchange(ctx)

    {:ok, view, _html} = live(ctx.conn, home(ex))

    view |> element("#{@modal} button", "Close") |> render_click()

    refute has_element?(view, "#pipeline-executions-modal-content")
    assert_patch(view, "/pipelines")
  end

  test "Edit opens the editor as a patch, and its Close patches back to the modal", ctx do
    ex = transformed_exchange(ctx)

    {:ok, view, _html} = live(ctx.conn, home(ex))

    href = edit_href(view)
    assert URI.parse(href).path == "/pipelines/#{ctx.pipeline.id}/edit"
    assert href =~ "return_to=%2Fpipelines%3Fpipeline_executions%3D#{ex.id}"
    assert query(href)["return_to"] == home(ex)
    assert has_element?(view, "#{@modal}-edit[data-return-to-current]")

    # The same LiveView serves the editor: the link's URL is a patch away.
    render_patch(view, href)

    assert has_element?(view, "#pipeline-editor-form")
    refute has_element?(view, "#pipeline-executions-modal-content")

    view |> element("#pipeline-editor-cancel") |> render_click()
    assert_patch(view, home(ex))

    refute has_element?(view, "#pipeline-editor-form")
    assert has_element?(view, "#pipeline-executions-modal-content")
    assert has_element?(view, "#{@modal}-stack[data-stack-key='executions:#{ex.id}']")
  end
end
