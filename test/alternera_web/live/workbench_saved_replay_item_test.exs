defmodule AlterneraWeb.WorkbenchSavedReplayItemTest do
  @moduledoc """
  A saved request as a Workbench tab (`replay:saved:<id>`): what opens, what
  does not, its title, and a pipeline saved in another tab.
  """

  use AlterneraWeb.ConnCase, async: true

  import AlterneraWeb.ReplaySimulatorHost,
    only: [
      exchange: 1,
      private_pipeline: 2,
      private_pipeline: 3,
      saved_request: 2,
      set_header: 2,
      simulating_tenant: 0,
      switch: 3
    ]

  import Alternera.LogLevelHelpers, only: [raise_module_level: 2]
  import Alternera.TestHelpers, only: [log_in_user: 2, set_feature_flag: 2]
  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest

  alias Alternera.Assistant.PageContext
  alias Alternera.MaskingFixtures
  alias AlterneraWeb.Workbench
  alias AlterneraWeb.Workbench.ReplayItem
  alias AlterneraWeb.WorkbenchLive

  setup %{conn: conn} do
    set_feature_flag(:workbench_enabled, true)
    raise_module_level(WorkbenchLive, :info)
    tenant = simulating_tenant()
    user = MaskingFixtures.member(tenant, "tenant_admin")
    {:ok, conn: log_in_user(conn, user), tenant: tenant, user: user}
  end

  defp workbench(conn) do
    {:ok, view, _html} = live_isolated(conn, WorkbenchLive, session: %{})
    render_hook(view, "init", %{"url" => "http://localhost/tests", "stored" => nil})
    view
  end

  defp open(view, key), do: render_hook(view, "open", %{"item" => key})

  defp tab(view), do: List.first(:sys.get_state(view.pid).socket.assigns.tabs.tabs)
  defp dom(key), do: "##{Workbench.item_dom_id(key)}-replay"

  defp await(fun, tries \\ 250) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("never happened")
      true -> Process.sleep(20) && await(fun, tries - 1)
    end
  end

  defp update(pipeline, attrs) do
    pipeline
    |> Ash.Changeset.for_update(:update, attrs, authorize?: false, tenant: pipeline.tenant_id)
    |> Ash.update!()
  end

  test "the key names it, and takes no pipeline" do
    id = Ecto.UUID.generate()
    assert ReplayItem.key_for(%{saved: id}) == "replay:saved:#{id}"
    assert ReplayItem.valid_id?("saved:#{id}")
    refute ReplayItem.valid_id?("saved:nothing")
    refute ReplayItem.valid_id?("saved:#{id}?pipeline=#{id}")
  end

  test "opens by its name, prepared, and follows its pipeline and a rename", ctx do
    pipeline = private_pipeline(ctx.tenant, [set_header("X-Order", "first")])

    saved =
      saved_request(ctx.tenant, %{name: "Order 7", mode: :prepared, pipeline_id: pipeline.id})

    key = ReplayItem.key_for(%{saved: saved.id})
    view = workbench(ctx.conn)
    open(view, key)

    assert tab(view).title == "Replay · Order 7"
    assert has_element?(view, "#{dom(key)}-saved-name", "Order 7")
    await(fn -> has_element?(view, "#{dom(key)}-preview-headers", "first") end)

    pipeline
    |> Ash.Changeset.for_update(:update, %{before: [set_header("X-Order", "second")]},
      authorize?: false,
      tenant: ctx.tenant.id
    )
    |> Ash.update!()

    send(view.pid, {:pipeline_changed, ctx.tenant.id, pipeline.id, %{}})
    await(fn -> has_element?(view, "#{dom(key)}-preview-headers", "second") end)

    view |> element("#{dom(key)}-rename") |> render_click()

    view
    |> form("#{dom(key)}-save-form", saved_request: %{name: "Order 8"})
    |> render_submit()

    await(fn -> ReplayItem.title(tab(view).state) == "Replay · Order 8" end)
  end

  test "the tab's own pipeline prepares its request, and is followed when saved", ctx do
    pipeline = private_pipeline(ctx.tenant, [set_header("X-Order", "first")], %{private: false})
    key = "replay:#{exchange(ctx.tenant).id}?pipeline=#{pipeline.id}"
    view = workbench(ctx.conn)
    open(view, key)

    # Made private after the tab opened, so the tab can no longer read it.
    pipeline = update(pipeline, %{private: true})
    view |> element("#{dom(key)}-mode-prepared") |> render_click()

    view
    |> form("#{dom(key)}-form", %{"prepare_pipeline" => pipeline.id})
    |> render_change(%{"_target" => ["prepare_pipeline"]})

    await(fn -> has_element?(view, "#{dom(key)}-preview-headers", "first") end)

    update(pipeline, %{before: [set_header("X-Order", "second")]})
    send(view.pid, {:pipeline_changed, ctx.tenant.id, pipeline.id, %{}})
    await(fn -> has_element?(view, "#{dom(key)}-preview-headers", "second") end)
    assert has_element?(view, "#{dom(key)}-prepare-steps", "second")
  end

  test "a save of a pipeline it can read is counted too, when prepared", ctx do
    pipeline = private_pipeline(ctx.tenant, [], %{private: false})
    context = %{current_user: ctx.user, tenant_id: ctx.tenant.id}
    id = "#{exchange(ctx.tenant).id}?pipeline=#{pipeline.id}"
    {:ok, state} = ReplayItem.load(id, context)
    update(pipeline, %{name: "Renamed"})
    message = {:pipeline_changed, ctx.tenant.id, pipeline.id, %{}}

    for {mode, rev} <- [prepared: 1, as_recorded: 0] do
      tab = %{state: %{state | session: %{request_mode: mode}}, tenant_id: ctx.tenant.id}

      assert {:ok, %{pipelines_rev: ^rev, pipeline: %{name: "Renamed"}}, []} =
               ReplayItem.handle_info(message, tab, context)
    end
  end

  test "one that is gone opens nothing", ctx do
    view = workbench(ctx.conn)
    log = capture_log(fn -> open(view, "replay:saved:#{Ecto.UUID.generate()}") end)

    assert log =~ "not readable"
    assert tab(view) == nil
  end

  test "with the simulator off it opens nothing and says so", ctx do
    saved = saved_request(ctx.tenant, %{})
    switch(ctx.tenant, :simulator, false)
    view = workbench(ctx.conn)
    log = capture_log(fn -> open(view, "replay:saved:#{saved.id}") end)

    assert log =~ "Simulator is turned off"
    assert tab(view) == nil
  end

  test "the assistant is told which it is, not what it holds", ctx do
    saved = saved_request(ctx.tenant, %{name: "Order 9"})
    key = "replay:saved:#{saved.id}"

    prompt =
      [tenant_id: ctx.tenant.id, page: :tests, path: "/tests", workbench_tab: key]
      |> PageContext.new()
      |> PageContext.system_prompt(data_access: :masked)

    assert prompt =~ "Replay of saved request #{saved.id} (key #{key})"
    refute prompt =~ "192.0.2.10"
  end
end
