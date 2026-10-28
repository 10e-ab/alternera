defmodule AlterneraProxyWeb.PipelinesLive.EditorAutotestTest do
  @moduledoc """
  Spec 067 S6 (T059): the editor's **Auto-test** switch. With it on, a
  draft change runs the pipeline's tests after the debounce and the Tests
  toggle's badge says how they fared; two quick changes make one run;
  with it off, a change runs nothing. A run is seen through the
  `[:alternera_proxy, :pipeline_tests, :draft_run]` telemetry event.
  """

  # async: false — the debounce is an application env and the Logger
  # override is process-global.
  use AlterneraProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.ListFixtures
  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Testing.PipelineTests

  @event [:alternera_proxy, :pipeline_tests, :draft_run]

  setup do
    Logger.put_module_level(AlterneraProxyWeb.PipelinesLive.TestsPanel, :warning)
    on_exit(fn -> Logger.delete_module_level(AlterneraProxyWeb.PipelinesLive.TestsPanel) end)

    previous = Application.get_env(:alternera_proxy, :pipeline_autotest_debounce_ms)
    Application.put_env(:alternera_proxy, :pipeline_autotest_debounce_ms, 0)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:alternera_proxy, :pipeline_autotest_debounce_ms, previous),
        else: Application.delete_env(:alternera_proxy, :pipeline_autotest_debounce_ms)
    end)

    test_pid = self()
    handler = "autotest-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      @event,
      fn _event, measurements, metadata, _config ->
        send(test_pid, {:draft_run, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})
    admin = MaskingFixtures.member(tenant, "tenant_admin")

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "p#{System.unique_integer([:positive])}",
        host_pattern: "parts.example",
        priority: 100,
        implementation: [%{"id" => "up", "plugin" => "upstream"}],
        after: [
          %{
            "id" => "tag",
            "plugin" => "rewrite",
            "settings" => %{
              "rewrites" => [%{"type" => "headers", "set" => %{"X-Part" => "1"}}]
            }
          }
        ]
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    exchange =
      ListFixtures.create_http_exchange(tenant, %{
        url: "http://parts.example/parts/1",
        direction: :reverse,
        request_headers: %{"accept" => "application/json"},
        status_code: 200,
        upstream: "called",
        applied_pipeline_ids: [pipeline.id],
        response_headers: %{"content-type" => "application/json", "x-part" => "1"},
        original_response: %{"headers" => %{"content-type" => "application/json"}},
        response_storage_type: :inline_text,
        response_text_body: ~s({"partNo":"100000001D"}),
        response_body_size: 23
      })

    {:ok, _test} = PipelineTests.save_from_exchange(exchange.id, pipeline.id, admin, tenant.id)

    {:ok, admin: admin, pipeline: pipeline}
  end

  defp open_tests(conn, pipeline) do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")
    view |> element("#pipeline-tests-toggle") |> render_click()
    view
  end

  defp toggle_step(view), do: view |> element("#pipeline-step-after-0-enabled") |> render_click()

  # The run's telemetry, then its result.
  defp await_run(view) do
    assert_receive {:draft_run, %{tests: 1}, %{trigger: :auto}}, 5_000
    render_async(view, 10_000)
  end

  defp badge(view) do
    [status] =
      view
      |> element("#pipeline-tests-auto-badge")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.attribute("data-status")

    status
  end

  test "a draft change runs the tests after the debounce; the badge follows", ctx do
    view = open_tests(log_in_user(ctx.conn, ctx.admin), ctx.pipeline)
    refute has_element?(view, "#pipeline-tests-auto-badge")

    # Turning it on runs at once.
    view |> element("#pipeline-tests-auto") |> render_click()
    assert has_element?(view, "#pipeline-tests-auto[aria-checked=true]")
    await_run(view)
    assert badge(view) == "passing"

    # The After step that sets X-Part is off: the test fails.
    toggle_step(view)
    await_run(view)
    assert badge(view) == "failing"
    assert has_element?(view, "#pipeline-tests-auto-badge", "1 failing")

    # The badge stays on the toggle with the panel closed; fixing the
    # draft turns it back to passing.
    view |> element("#pipeline-tests-toggle") |> render_click()
    refute has_element?(view, "#pipeline-tests")
    toggle_step(view)
    await_run(view)
    assert badge(view) == "passing"
    assert has_element?(view, "#pipeline-tests-auto-badge", "passing")
  end

  test "two quick changes make one run", ctx do
    view = open_tests(log_in_user(ctx.conn, ctx.admin), ctx.pipeline)
    view |> element("#pipeline-tests-auto") |> render_click()
    await_run(view)

    Application.put_env(:alternera_proxy, :pipeline_autotest_debounce_ms, 300)
    toggle_step(view)
    toggle_step(view)
    assert badge(view) == "running"

    await_run(view)
    refute_receive {:draft_run, _measurements, _metadata}, 600
    assert badge(view) == "passing"
  end

  test "with auto-test off, a draft change runs nothing", ctx do
    view = open_tests(log_in_user(ctx.conn, ctx.admin), ctx.pipeline)

    toggle_step(view)
    refute_receive {:draft_run, _measurements, _metadata}, 300
    refute has_element?(view, "#pipeline-tests-auto-badge")

    # Off again after on: a change runs nothing either.
    view |> element("#pipeline-tests-auto") |> render_click()
    await_run(view)
    view |> element("#pipeline-tests-auto") |> render_click()
    toggle_step(view)
    refute_receive {:draft_run, _measurements, _metadata}, 300
  end
end
