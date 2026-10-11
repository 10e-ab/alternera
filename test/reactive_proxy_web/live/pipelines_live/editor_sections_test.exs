defmodule ReactiveProxyWeb.PipelinesLive.EditorSectionsTest do
  @moduledoc """
  The pipeline editor's three sections (On receive, On send, On
  error): each lists its nodes with a picker (steps and containers) in its header;
  a node moves up and down within its list and, through the
  `SortableNodes` hook's `drop_node`, into another list; DOM ids follow
  the node's path; Transform and Script editors have no "Runs on" field;
  a save refusal is shown at the node it names, by step id; and save
  writes the three sections and the deadline.
  """

  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers
  import ExUnit.CaptureLog

  alias ReactiveProxy.Pipelines.Pipeline
  alias ReactiveProxy.Settings.Defaults

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Sections Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "sections_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp create_pipeline(tenant, attrs \\ %{}) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "Sections #{System.unique_integer([:positive])}",
          host_pattern: "sections.example.com",
          priority: 50
        },
        attrs
      ),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp stored(pipeline, tenant),
    do: Ash.get!(Pipeline, pipeline.id, authorize?: false, tenant: tenant.id)

  defp add_step(view, plugin, list) do
    view
    |> element("#pipeline-add-step-#{list}")
    |> render_change(%{"_target" => ["add_step", list], "add_step" => %{list => plugin}})
  end

  defp node_key(view, card) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("##{card}")
    |> LazyHTML.attribute("data-node-key")
    |> List.first()
  end

  defp drop(view, card, list, index) do
    key = node_key(view, card)

    view
    |> element("#pipeline-list-on_receive")
    |> render_hook("drop_node", %{"key" => key, "list" => list, "index" => index})
  end

  defp ids(view, list) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#pipeline-list-#{list} > [data-node-item] [id$='-title']")
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
  end

  defp save(view, pipeline, extra \\ %{}) do
    view
    |> form("#pipeline-editor-form", %{
      "pipeline" =>
        Map.merge(
          %{
            "name" => pipeline.name,
            "host_pattern" => pipeline.host_pattern,
            "priority" => "50"
          },
          extra
        )
    })
    |> render_submit()
  end

  @header %{
    "plugin" => "rewrite",
    "settings" => %{"rewrites" => [%{"type" => "headers", "add" => %{"X-A" => "1"}}]}
  }

  test "renders the three sections with their stored nodes, ids from the path", %{
    conn: conn,
    tenant: tenant
  } do
    pipeline =
      create_pipeline(tenant, %{
        on_receive: [Map.put(@header, "id", "req-a"), Map.put(@header, "id", "req-b")],
        on_send: [Map.put(@header, "id", "res-a")],
        on_error: [%{"id" => "answer", "plugin" => "respond", "settings" => %{"status" => 503}}]
      })

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

    assert has_element?(view, "#pipeline-step-on_receive-0[data-path='on_receive/0']", "req-a")
    assert has_element?(view, "#pipeline-step-on_receive-1", "req-b")
    assert has_element?(view, "#pipeline-step-on_send-0", "res-a")
    assert has_element?(view, "#pipeline-step-on_error-0[data-plugin='respond']", "answer")

    assert has_element?(view, "#pipeline-section-on_receive #pipeline-step-on_receive-0")
    assert has_element?(view, "#pipeline-section-on_error #pipeline-step-on_error-0")
    refute has_element?(view, "#pipeline-list-on_receive-empty")
    refute has_element?(view, "#pipeline-list-on_error-empty")

    # Each list is a SortableNodes drop target named by its key.
    assert has_element?(
             view,
             "#pipeline-list-on_send[phx-hook='SortableNodes'][data-node-list='on_send']"
           )
  end

  test "a step added to a section lands at its end", %{conn: conn, tenant: tenant} do
    pipeline = create_pipeline(tenant, %{on_receive: [Map.put(@header, "id", "first")]})
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

    add_step(view, "rewrite", "on_receive")
    add_step(view, "fail", "on_error")

    assert ids(view, "on_receive") == ["1. first · Rewrite", "2. rewrite-1 · Rewrite"]
    assert ids(view, "on_error") == ["1. fail-1 · Fail"]
    assert ids(view, "on_send") == []
  end

  test "move up and move down stay within the list", %{conn: conn, tenant: tenant} do
    pipeline =
      create_pipeline(tenant, %{
        on_receive: [Map.put(@header, "id", "a"), Map.put(@header, "id", "b")],
        on_send: [Map.put(@header, "id", "c")]
      })

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

    assert has_element?(view, "#pipeline-step-on_receive-1-move-down[disabled]")
    assert has_element?(view, "#pipeline-step-on_send-0-move-up[disabled]")

    view |> element("#pipeline-step-on_receive-1-move-up") |> render_click()
    assert ids(view, "on_receive") == ["1. b · Rewrite", "2. a · Rewrite"]
    assert ids(view, "on_send") == ["1. c · Rewrite"]
  end

  test "a drop moves a node between lists and the save follows", %{conn: conn, tenant: tenant} do
    pipeline =
      create_pipeline(tenant, %{
        on_receive: [Map.put(@header, "id", "a"), Map.put(@header, "id", "b")]
      })

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

    drop(view, "pipeline-step-on_receive-0", "on_send", 0)

    assert ids(view, "on_receive") == ["1. b · Rewrite"]
    assert ids(view, "on_send") == ["1. a · Rewrite"]
    assert has_element?(view, "#pipeline-step-on_send-0[data-path='on_send/0']")

    # Within a list: the index is the place after the move.
    drop(view, "pipeline-step-on_send-0", "on_receive", 1)
    assert ids(view, "on_receive") == ["1. b · Rewrite", "2. a · Rewrite"]

    drop(view, "pipeline-step-on_receive-1", "on_send", 0)
    save(view, pipeline)

    stored = stored(pipeline, tenant)
    assert Enum.map(stored.on_receive, & &1["id"]) == ["b"]
    assert Enum.map(stored.on_send, & &1["id"]) == ["a"]
    assert stored.on_error == []
  end

  test "an empty section opens folded with its count; the chevron toggles it; adding a node unfolds it",
       %{
         conn: conn,
         tenant: tenant
       } do
    pipeline = create_pipeline(tenant)
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

    # A section with no steps opens folded, with its count.
    assert has_element?(view, "#pipeline-section-on_receive-body.hidden")
    assert has_element?(view, "#pipeline-section-on_receive-collapse[aria-expanded='false']")
    assert has_element?(view, "#pipeline-section-on_receive-count", "no steps")

    view |> element("#pipeline-section-on_receive-collapse") |> render_click()

    refute has_element?(view, "#pipeline-section-on_receive-body.hidden")
    refute has_element?(view, "#pipeline-section-on_receive-count")
    assert has_element?(view, "#pipeline-section-on_receive-collapse[aria-expanded='true']")
    # The other sections keep their own state.
    assert has_element?(view, "#pipeline-section-on_error-body.hidden")

    # The whole header line toggles too.
    view |> element("#pipeline-section-on_receive-header") |> render_click()
    assert has_element?(view, "#pipeline-section-on_receive-body.hidden")

    add_step(view, "rewrite", "on_receive")

    refute has_element?(view, "#pipeline-section-on_receive-body.hidden")
    assert has_element?(view, "#pipeline-step-on_receive-0")
    # The browser is told to bring the new card into view.
    key = node_key(view, "pipeline-step-on_receive-0")
    assert_push_event(view, "pipeline_scroll_to_node", %{key: ^key})

    view |> element("#pipeline-section-on_receive-collapse") |> render_click()
    assert has_element?(view, "#pipeline-section-on_receive-count", "1 step")
  end

  test "a drop to a list that does not exist changes nothing", %{conn: conn, tenant: tenant} do
    pipeline = create_pipeline(tenant, %{on_receive: [Map.put(@header, "id", "a")]})
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

    # The test build mutes Logger; the level is raised for the editor alone.
    Logger.put_module_level(ReactiveProxyWeb.PipelinesLive.Editor, :warning)
    on_exit(fn -> Logger.delete_module_level(ReactiveProxyWeb.PipelinesLive.Editor) end)

    log = capture_log(fn -> drop(view, "pipeline-step-on_receive-0", "nowhere", 0) end)

    assert log =~ "ignored drop_node"
    assert ids(view, "on_receive") == ["1. a · Rewrite"]
  end

  test "Transform and Script editors have no Runs on field", %{conn: conn, tenant: tenant} do
    pipeline = create_pipeline(tenant)
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

    add_step(view, "transform", "on_receive")
    add_step(view, "script", "on_send")

    refute has_element?(view, "#pipeline-step-on_receive-0-direction")
    refute has_element?(view, "#pipeline-step-on_send-0-direction")
    refute render(view) =~ "Runs on"
  end

  test "a save refusal is shown at the node its step id names", %{conn: conn, tenant: tenant} do
    pipeline = create_pipeline(tenant, %{on_receive: [Map.put(@header, "id", "fine")]})
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

    # A Call step without a pipeline is refused by its plugin.
    add_step(view, "call", "on_send")
    capture_log(fn -> save(view, pipeline) end)

    assert has_element?(view, "#pipeline-step-on_send-0[data-error='true']")
    assert has_element?(view, "#pipeline-step-on_send-0-errors", "names the pipeline")
    refute has_element?(view, "#pipeline-step-on_receive-0-errors")
    assert render(view) =~ "The pipeline was not saved: a step needs attention."
    assert stored(pipeline, tenant).on_send == []
  end

  test "the deadline is saved; one out of range is refused", %{conn: conn, tenant: tenant} do
    pipeline = create_pipeline(tenant)
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

    assert has_element?(view, "label[for='pipeline_deadline_ms']", "Deadline (ms)")
    assert has_element?(view, "#pipeline_deadline_ms[value='10000']")

    save(view, pipeline, %{"deadline_ms" => "2500"})
    assert stored(pipeline, tenant).deadline_ms == 2500

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")
    assert has_element?(view, "#pipeline_deadline_ms[value='2500']")

    capture_log(fn -> save(view, pipeline, %{"deadline_ms" => "700000"}) end)
    assert stored(pipeline, tenant).deadline_ms == 2500
  end

  test "a step's On failure is saved as its error policy", %{conn: conn, tenant: tenant} do
    pipeline = create_pipeline(tenant)
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

    add_step(view, "rewrite", "on_receive")
    assert has_element?(view, "label[for='pipeline-step-on_receive-0-on-error']", "On failure")

    assert has_element?(
             view,
             "#pipeline-step-on_receive-0-on-error option[value='fail'][selected]"
           )

    key = node_key(view, "pipeline-step-on_receive-0")

    view
    |> element("#pipeline-step-on_receive-0-on-error")
    |> render_change(%{
      "_target" => ["step_on_error", key],
      "step_on_error" => %{key => "continue"}
    })

    assert has_element?(view, "#pipeline-step-on_receive-0-continues")

    save(view, pipeline)
    assert [%{"on_error" => "continue"}] = stored(pipeline, tenant).on_receive
  end

  describe "body limit" do
    test "a body limit and its over-limit policy are saved", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant)
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      assert has_element?(view, "label[for='pipeline_body_max_bytes']", "Body limit (bytes)")

      assert has_element?(
               view,
               "#pipeline_body_max_bytes[placeholder=\"Tenant's body inspection cap\"]"
             )

      view
      |> form("#pipeline-editor-form", %{"pipeline" => %{"body_max_bytes" => "8388608"}})
      |> render_change()

      assert has_element?(view, "label[for='pipeline_over_limit']", "Over the limit")

      assert has_element?(
               view,
               "#pipeline_over_limit option[value='refuse']",
               "Refuse (413 / 502)"
             )

      assert has_element?(
               view,
               "#pipeline_over_limit option[value='bypass']",
               "Bypass (send on untouched)"
             )

      save(view, pipeline, %{"body_max_bytes" => "8388608", "over_limit" => "bypass"})

      stored = stored(pipeline, tenant)
      assert stored.body_max_bytes == 8_388_608
      assert stored.over_limit == "bypass"

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")
      assert has_element?(view, "#pipeline_body_max_bytes[value='8388608']")
      assert has_element?(view, "#pipeline_over_limit option[value='bypass'][selected]")
    end

    test "the over-limit select is absent while the limit is empty", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline = create_pipeline(tenant)
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      assert has_element?(view, "#pipeline_body_max_bytes")
      refute has_element?(view, "#pipeline_over_limit")

      view
      |> form("#pipeline-editor-form", %{"pipeline" => %{"body_max_bytes" => "1024"}})
      |> render_change()

      assert has_element?(view, "#pipeline_over_limit")

      view
      |> form("#pipeline-editor-form", %{"pipeline" => %{"body_max_bytes" => ""}})
      |> render_change()

      refute has_element?(view, "#pipeline_over_limit")
    end

    test "clearing the limit unsets it", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant, %{body_max_bytes: 4096, over_limit: "bypass"})
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      assert has_element?(view, "#pipeline_body_max_bytes[value='4096']")

      save(view, pipeline, %{"body_max_bytes" => ""})

      assert stored(pipeline, tenant).body_max_bytes == nil
    end

    test "a limit above the in-memory hold saves with refuse", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant, %{body_max_bytes: 4096})
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")
      over = Defaults.in_memory_hold_max_bytes() + 1

      assert has_element?(view, "#pipeline_body_max_bytes[min='0']")
      refute has_element?(view, "#pipeline_body_max_bytes[max]")

      view
      |> form("#pipeline-editor-form", %{
        "pipeline" => %{"body_max_bytes" => "#{over}", "over_limit" => "refuse"}
      })
      |> render_change()

      refute has_element?(view, "#pipeline_body_max_bytes-error")
      refute has_element?(view, "#pipeline_over_limit-error")

      save(view, pipeline, %{"body_max_bytes" => "#{over}", "over_limit" => "refuse"})

      stored = stored(pipeline, tenant)
      assert stored.body_max_bytes == over
      assert stored.over_limit == "refuse"
    end

    test "0 saves as no limit", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant, %{body_max_bytes: 4096})
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      view
      |> form("#pipeline-editor-form", %{"pipeline" => %{"body_max_bytes" => "0"}})
      |> render_change()

      refute has_element?(view, "#pipeline_body_max_bytes-error")

      save(view, pipeline, %{"body_max_bytes" => "0"})

      assert stored(pipeline, tenant).body_max_bytes == 0
    end

    test "a negative limit is shown as an error and not saved", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant, %{body_max_bytes: 4096})
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      view
      |> form("#pipeline-editor-form", %{"pipeline" => %{"body_max_bytes" => "-1"}})
      |> render_change()

      assert has_element?(view, "#pipeline_body_max_bytes-error", "Body limit")

      capture_log(fn -> save(view, pipeline, %{"body_max_bytes" => "-1"}) end)
      assert stored(pipeline, tenant).body_max_bytes == 4096
    end

    test "a limit above the in-memory hold with bypass is shown as an error and not saved", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline = create_pipeline(tenant, %{body_max_bytes: 4096})
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")
      over = Defaults.in_memory_hold_max_bytes() + 1
      params = %{"body_max_bytes" => "#{over}", "over_limit" => "bypass"}

      # The test env runs at `level: :none`.
      Logger.put_module_level(ReactiveProxyWeb.PipelinesLive.Editor, :error)
      on_exit(fn -> Logger.delete_module_level(ReactiveProxyWeb.PipelinesLive.Editor) end)

      view
      |> form("#pipeline-editor-form", %{"pipeline" => params})
      |> render_change()

      assert has_element?(view, "#pipeline_over_limit-error", "Over the limit")

      log = capture_log(fn -> save(view, pipeline, params) end)

      assert log =~ "Failed to update pipeline"
      assert has_element?(view, "#pipeline-editor-save-error", "Over limit")

      stored = stored(pipeline, tenant)
      assert stored.body_max_bytes == 4096
      assert stored.over_limit == "refuse"
    end
  end
end
