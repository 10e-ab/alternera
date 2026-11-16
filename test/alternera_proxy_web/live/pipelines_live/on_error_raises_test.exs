defmodule AlterneraProxyWeb.PipelinesLive.OnErrorRaisesTest do
  @moduledoc """
  On error's list of the errors that can arrive there (`OnErrorRaises`),
  in the Parallel editor and on the canvas: a row per type with its
  status and the steps that raise it, the handled badge, the others row,
  the any-step line, and the button that adds a Choice per error, then
  only the branches for new ones, or one row's branch alone.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Editing.Session
  alias AlterneraProxy.Editing.Sessions
  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Pipelines.Pipeline

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "on-error-raises-#{System.unique_integer([:positive])}@example.com",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "On error raises #{System.unique_integer([:positive])}",
          host_pattern: "on-error-raises-#{tenant.id}.example.com",
          priority: 50,
          before: [
            %{
              "id" => "no-route",
              "plugin" => "fail",
              "settings" => %{"type" => "no_route", "status" => 404}
            }
          ],
          implementation: [%{"id" => "upstream", "type" => "upstream"}],
          # A script whose fail type is computed: a type it names only when it runs.
          after: [
            %{
              "id" => "mark",
              "plugin" => "script",
              "settings" => %{"source" => "local kind = \"late\"\nfail(kind, \"m\")"}
            }
          ]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    key = Sessions.key(tenant.id, :pipeline, pipeline.id)

    on_exit(fn ->
      if pid = Sessions.lookup(key),
        do: DynamicSupervisor.terminate_child(AlterneraProxy.Editing.SessionSupervisor, pid)
    end)

    {:ok, conn: log_in_user(conn, user), tenant: tenant, pipeline: pipeline, key: key}
  end

  defp on_error(key),
    do:
      key
      |> Sessions.lookup()
      |> Session.snapshot()
      |> Map.fetch!(:document)
      |> Map.fetch!("on_error")

  defp branch_types(choice),
    do: Enum.map(choice["branches"], fn %{"when" => [%{"value" => type}]} -> type end)

  describe "Parallel" do
    test "lists the errors, adds a Choice per error, then only the new branches",
         %{conn: conn, pipeline: pipeline, key: key} do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      list = "#pipeline-on_error-raises"

      assert has_element?(view, "#{list}-type-no_route", "404")
      assert has_element?(view, "#{list}-type-no_route-from-before-0")
      assert has_element?(view, "#{list}-type-connection-from-implementation-0")
      refute has_element?(view, "#{list}-type-no_route-handled")
      assert has_element?(view, "#{list}-others-after-0")
      assert has_element?(view, "#{list}-any", "crashed, timeout, deadline")
      assert has_element?(view, "#{list}-switch", "Add a Choice per error")

      types =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(list)
        |> LazyHTML.attribute("data-types")
        |> hd()
        |> String.split()

      view |> element("#{list}-switch") |> render_click()

      assert [%{"type" => "choice", "otherwise" => []} = choice] = on_error(key)
      assert branch_types(choice) == types

      assert [%{"type" => "error", "name" => "type", "operator" => "equals"}] =
               hd(choice["branches"])["when"]

      assert has_element?(view, "#{list}-type-no_route-handled", "handled")
      refute has_element?(view, "#{list}-switch")

      # A step that raises a type of its own: only its branch is added.
      view
      |> element("#pipeline-add-step-before")
      |> render_change(%{
        "_target" => ["add_step", "before"],
        "add_step" => %{"before" => "validate"}
      })

      refute has_element?(view, "#{list}-type-validation-handled")
      assert has_element?(view, "#{list}-switch", "Add a branch for 1 new error")
      view |> element("#{list}-switch") |> render_click()

      assert [choice] = on_error(key)
      assert branch_types(choice) == types ++ ["validation"]
      assert has_element?(view, "#{list}-type-validation-handled")
    end

    test "with the choice there, a row's + branch adds that error's branch alone",
         %{conn: conn, pipeline: pipeline, key: key} do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      list = "#pipeline-on_error-raises"

      assert has_element?(view, "#{list}-type-no_route-add", "+ branch")
      view |> element("#{list}-switch") |> render_click()
      [choice] = on_error(key)
      refute has_element?(view, "#{list}-type-no_route-add")

      for plugin <- ["validate", "request"] do
        view
        |> element("#pipeline-add-step-before")
        |> render_change(%{
          "_target" => ["add_step", "before"],
          "add_step" => %{"before" => plugin}
        })
      end

      assert has_element?(view, "#{list}-type-validation-add", "+ branch")
      assert has_element?(view, "#{list}-type-http_status-add")
      view |> element("#{list}-type-validation-add") |> render_click()

      assert [choice2] = on_error(key)
      assert branch_types(choice2) == branch_types(choice) ++ ["validation"]
      assert has_element?(view, "#{list}-type-validation-handled")
      refute has_element?(view, "#{list}-type-validation-add")
      assert has_element?(view, "#{list}-type-http_status-add")
      assert has_element?(view, "#{list}-switch")
    end

    test "without a choice, a row's + branch adds a choice with that error's branch alone",
         %{conn: conn, pipeline: pipeline, key: key} do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      list = "#pipeline-on_error-raises"

      assert has_element?(view, "#{list}-type-connection-add")
      view |> element("#{list}-type-no_route-add") |> render_click()

      assert [%{"type" => "choice", "otherwise" => []} = choice] = on_error(key)
      assert branch_types(choice) == ["no_route"]
      assert has_element?(view, "#{list}-type-no_route-handled")
      refute has_element?(view, "#{list}-type-no_route-add")

      # The next row's button adds to that choice, not a second one.
      view |> element("#{list}-type-connection-add") |> render_click()
      assert [choice2] = on_error(key)
      assert branch_types(choice2) == ["no_route", "connection"]
      assert has_element?(view, "#{list}-switch")
    end

    test "a step the list names brings its card into view", %{conn: conn, pipeline: pipeline} do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      view |> element("#pipeline-on_error-raises-type-no_route-from-before-0") |> render_click()
      assert_push_event(view, "pipeline_scroll_to_node", %{flash: true})
    end
  end

  describe "canvas" do
    defp open(conn, pipeline) do
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
      view
    end

    # The flow draws a draft's changes a moment after they stop coming.
    defp settle(view) do
      _ = :sys.get_state(view.pid)
      Process.sleep(Application.get_env(:alternera_proxy, :flow_follow_draft_ms) + 30)
      _ = :sys.get_state(view.pid)
    end

    test "a member who may not edit sees the list without the button, in both layouts",
         %{conn: conn, tenant: tenant, pipeline: pipeline} do
      conn = conn |> recycle() |> log_in_user(MaskingFixtures.member(tenant, "log_viewer"))
      view = open(conn, pipeline)
      list = "#pipeline-flow-on_error-raises"

      assert has_element?(view, "#{list}-type-no_route", "404")
      assert has_element?(view, "#{list}-others-after-0")
      refute has_element?(view, "#{list}-switch")

      # In On error, under the steps' row, folded until opened.
      assert has_element?(view, "[data-flow-world] > #pipeline-flow-section-on_error #{list}")
      refute has_element?(view, "#{list}-fold[open]")

      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow?pipeline_layout=parallel")
      assert has_element?(view, "#pipeline-on_error-raises-type-no_route", "404")
      refute has_element?(view, "#pipeline-on_error-raises-switch")
    end

    test "adds a Choice per error, then only the new branches",
         %{conn: conn, pipeline: pipeline, key: key} do
      view = open(conn, pipeline)
      render_hook(view, "select_node", %{"path" => "pipeline"})
      list = "#pipeline-flow-on_error-raises"

      view |> element("#{list}-switch", "Add a Choice per error") |> render_click()
      assert [%{"type" => "choice", "otherwise" => []} = choice] = on_error(key)
      assert "no_route" in branch_types(choice)
      settle(view)
      assert has_element?(view, "#{list}-type-no_route-handled")
      refute has_element?(view, "#{list}-switch")

      render_hook(view, "flow_add_at", %{"list" => "before", "index" => "1"})
      render_hook(view, "flow_add", %{"picked" => "validate"})
      settle(view)

      view |> element("#{list}-switch", "Add a branch for 1 new error") |> render_click()

      assert [choice2] = on_error(key)
      assert branch_types(choice2) == branch_types(choice) ++ ["validation"]
      assert Enum.all?(choice2["branches"], &match?(%{"_eid" => _}, &1))
    end

    test "without a choice, a row's + branch adds a choice with that error's branch alone",
         %{conn: conn, pipeline: pipeline, key: key} do
      view = open(conn, pipeline)
      render_hook(view, "select_node", %{"path" => "pipeline"})
      list = "#pipeline-flow-on_error-raises"

      view |> element("#{list}-type-no_route-add") |> render_click()
      assert [%{"type" => "choice"} = choice] = on_error(key)
      assert branch_types(choice) == ["no_route"]
      settle(view)
      refute has_element?(view, "#{list}-type-no_route-add")
      assert has_element?(view, "#{list}-type-connection-add")
      assert has_element?(view, "#{list}-switch")
    end

    test "a row's + branch adds that error's branch alone",
         %{conn: conn, pipeline: pipeline, key: key} do
      view = open(conn, pipeline)
      render_hook(view, "select_node", %{"path" => "pipeline"})
      list = "#pipeline-flow-on_error-raises"

      view |> element("#{list}-switch") |> render_click()
      [choice] = on_error(key)
      settle(view)

      for plugin <- ["validate", "request"] do
        render_hook(view, "flow_add_at", %{"list" => "before", "index" => "1"})
        render_hook(view, "flow_add", %{"picked" => plugin})
      end

      settle(view)
      view |> element("#{list}-type-validation-add") |> render_click()

      assert [choice2] = on_error(key)
      assert branch_types(choice2) == branch_types(choice) ++ ["validation"]
      settle(view)
      refute has_element?(view, "#{list}-type-validation-add")
      assert has_element?(view, "#{list}-type-http_status-add")
    end
  end
end
