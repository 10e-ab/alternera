defmodule AlterneraWeb.PipelinesLive.FlowOuterHintsTest do
  @moduledoc """
  The flow's step editor, in edit mode, suggests for an Outer pipeline
  parameter target the inner parameters the wrappers around the pipeline
  declare (`FlowStepEditor`, from `flow.wrappers`: the drawn draft is not
  what `Nesting` matches).
  """

  # Each test's editing sessions are keyed by its own tenant and stopped
  # when it exits, so the application's registry and supervisor are
  # shared without one test seeing another's.
  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import Alternera.PipelineFactory, only: [insert_pipeline: 1]

  alias Alternera.Editing.Sessions

  @continue %{"id" => "next", "type" => "continue"}

  setup %{conn: conn} do
    tenant = create_tenant()
    host = "outer-flow-#{tenant.id}.example.com"

    user =
      create_user(%{
        email: "outer-flow-#{System.unique_integer([:positive])}@example.com",
        current_tenant_id: tenant.id,
        role: :tenant_admin
      })

    insert_pipeline(%{
      tenant_id: tenant.id,
      name: "platform · health",
      host_pattern: host,
      priority: 50,
      parameters: [%{"name" => "health", "kind" => "inner", "type" => "json"}],
      before: [],
      implementation: [@continue],
      after: []
    })

    endpoint =
      insert_pipeline(%{
        tenant_id: tenant.id,
        name: "api · health",
        host_pattern: host,
        priority: 100,
        before: [],
        implementation: [
          %{
            "id" => "fill",
            "plugin" => "script",
            "settings" => %{
              "language" => "lua",
              "source" => "outputs.health = 1\nreturn {ok = true}",
              "targets" => [%{"output" => "body", "to" => %{"in" => "outer", "name" => "health"}}]
            }
          },
          %{"id" => "answer", "plugin" => "respond", "settings" => %{"status" => 200}}
        ],
        after: []
      })

    key = Sessions.key(tenant.id, :pipeline, endpoint.id)

    on_exit(fn ->
      if pid = Sessions.lookup(key),
        do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
    end)

    {:ok, conn: log_in_user(conn, user), endpoint: endpoint}
  end

  test "the Outer pipeline parameter field suggests the wrapper's inner parameter",
       %{conn: conn, endpoint: endpoint} do
    {:ok, view, _html} = live(conn, ~p"/pipelines/#{endpoint}/flow")
    render_hook(view, "select_node", %{"path" => "implementation/0"})

    suggestions =
      view
      |> render()
      |> LazyHTML.from_document()
      |> LazyHTML.query("input[id$='-loc-target-address']")
      |> LazyHTML.attribute("data-suggestions")

    assert Enum.any?(suggestions, &(&1 =~ ~s("health")))
  end

  test "Wrapped by shows the wrappers one at a time; a drawn one hides from its frame",
       %{conn: conn, endpoint: endpoint} do
    outer =
      insert_pipeline(%{
        tenant_id: endpoint.tenant_id,
        name: "platform · context",
        host_pattern: endpoint.host_pattern,
        priority: 10,
        before: [],
        implementation: [@continue],
        after: []
      })

    {:ok, view, _html} = live(conn, ~p"/pipelines/#{endpoint}/flow")

    assert has_element?(view, "#pipeline-flow-wrapped-by", "platform · health")
    assert has_element?(view, "#pipeline-flow-wrapped-by", "takes health")
    assert has_element?(view, "#pipeline-flow-wrapped-by", "platform · context")
    refute has_element?(view, "#pipeline-flow-wrapped-by-show")

    view |> element("#pipeline-flow-wrapped-by-#{outer.id}-show") |> render_click()

    # Only that one is drawn; the other is still offered. A frame's head
    # names its pipeline (the Possible responses box names both).
    assert has_element?(view, ".alternera-flow-frame-head", "platform · context")
    refute has_element?(view, ".alternera-flow-frame-head", "platform · health")
    refute has_element?(view, "#pipeline-flow-wrapped-by-#{outer.id}-show")
    assert has_element?(view, "#pipeline-flow-wrapped-by", "on the canvas")

    hide =
      view
      |> render()
      |> LazyHTML.from_document()
      |> LazyHTML.query("button[id^='pipeline-flow-frame-w'][id$='-hide']")
      |> LazyHTML.attribute("id")

    assert [hide] = hide
    view |> element("##{hide}") |> render_click()

    refute has_element?(view, ".alternera-flow-frame", "platform · context")
    assert has_element?(view, "#pipeline-flow-wrapped-by-#{outer.id}-show")
  end

  test "hide_wrapper for a pipeline that is no wrapper here changes nothing",
       %{conn: conn, endpoint: endpoint} do
    {:ok, view, _html} = live(conn, ~p"/pipelines/#{endpoint}/flow")
    render_hook(view, "select_node", %{"path" => "implementation/0"})
    before = :sys.get_state(view.pid).socket.assigns.flow

    render_click(view, "hide_wrapper", %{"id" => Ecto.UUID.generate()})

    flow = :sys.get_state(view.pid).socket.assigns.flow
    assert flow.selected == before.selected
    assert flow.hidden_wrappers == before.hidden_wrappers
  end

  test "a Copy row switched to Outer pipeline parameter suggests the wrapper's inner parameter",
       %{conn: conn, endpoint: endpoint} do
    {:ok, view, _html} = live(conn, ~p"/pipelines/#{endpoint}/flow")
    render_hook(view, "select_node", %{"path" => "implementation/0"})

    add =
      view
      |> render()
      |> LazyHTML.from_document()
      |> LazyHTML.query("button[id$='-to-add-named']")
      |> LazyHTML.attribute("id")
      |> hd()

    view |> element("##{add}") |> render_click()
    prefix = String.replace_suffix(add, "-to-add-named", "")
    kind = "#{prefix}-to-1-loc-target-in"
    address = "#{prefix}-to-1-loc-target-address"

    view
    |> element("##{kind}")
    |> render_change(%{"_target" => [kind], kind => "outer", address => ""})

    # The input was drawn first as a Variable field: its hook must already
    # be there for the suggestions that come with the kind (LiveView starts
    # a hook only on an element it adds).
    assert has_element?(view, "##{address}[phx-hook]")
    assert has_element?(view, ~s(##{address}[data-suggestions*='"health"']))
  end

  test "a save the checks warn about shows the warnings on the edit bar's line, with a symbol",
       %{conn: conn, endpoint: endpoint} do
    {:ok, view, _html} = live(conn, ~p"/pipelines/#{endpoint}/flow")
    render_hook(view, "select_node", %{"path" => "implementation/0"})

    add =
      view
      |> render()
      |> LazyHTML.from_document()
      |> LazyHTML.query("button[id$='-to-add-named']")
      |> LazyHTML.attribute("id")
      |> hd()

    view |> element("##{add}") |> render_click()
    prefix = String.replace_suffix(add, "-to-add-named", "")
    key = "#{prefix}-to-1-key"
    address = "#{prefix}-to-1-loc-target-address"

    view |> element("##{key}") |> render_change(%{"_target" => [key], key => "nope"})

    view
    |> element("##{address}")
    |> render_change(%{"_target" => [address], address => "copied"})

    view |> element("#pipeline-flow-edit-save") |> render_click()

    notice =
      view |> element("#pipeline-flow-edit-bar #pipeline-flow-edit-inline-notice") |> render()

    assert notice =~ "hero-exclamation-triangle"
    assert notice =~ "Warning"
    assert notice =~ "copies output nope, which the script neither declares nor assigns"
    refute has_element?(view, "#pipeline-flow-edit-notice")
  end

  describe "the Response end after the way out" do
    test "shows the wrappers' answer when a required inner parameter is left unfilled",
         %{conn: _conn} do
      tenant = create_tenant()
      host = "way-out-#{tenant.id}.example.com"

      admin =
        create_user(%{
          email: "way-out-#{System.unique_integer([:positive])}@example.com",
          current_tenant_id: tenant.id,
          role: :tenant_admin
        })

      wrapper =
        insert_pipeline(%{
          tenant_id: tenant.id,
          name: "platform · health",
          host_pattern: host,
          priority: 50,
          parameters: [
            %{"name" => "health", "kind" => "inner", "type" => "json", "required" => true},
            %{"name" => "api_name", "kind" => "inner", "required" => true}
          ],
          before: [],
          implementation: [@continue],
          after: []
        })

      endpoint =
        insert_pipeline(%{
          tenant_id: tenant.id,
          name: "api · health",
          host_pattern: host,
          priority: 100,
          before: [],
          implementation: [
            %{
              "id" => "fill",
              "plugin" => "script",
              "settings" => %{
                "language" => "lua",
                "source" => "return 'api'",
                "targets" => [
                  %{"output" => "body", "to" => %{"in" => "outer", "name" => "api_name"}}
                ]
              }
            },
            %{"id" => "answer", "plugin" => "respond", "settings" => %{"status" => 200}}
          ],
          after: []
        })

      exchange =
        Alternera.ListFixtures.create_http_exchange(tenant, %{
          url: "https://#{host}/health",
          direction: :reverse,
          status_code: 200,
          applied_pipeline_ids: [wrapper.id, endpoint.id]
        })

      # What the exchange recorded of each pipeline: the preview runs the ones
      # placed before this one on its way out.
      for pipeline <- [wrapper, endpoint] do
        Alternera.PipelineFactory.insert_pipeline_execution(%{
          tenant_id: tenant.id,
          pipeline_id: pipeline.id,
          exchange_id: exchange.id,
          original_url: "https://#{host}/health"
        })
      end

      key = Sessions.key(tenant.id, :pipeline, endpoint.id)

      on_exit(fn ->
        if pid = Sessions.lookup(key),
          do: DynamicSupervisor.terminate_child(Alternera.Editing.SessionSupervisor, pid)
      end)

      {:ok, view, _html} =
        live(
          log_in_user(Phoenix.ConnTest.build_conn(), admin),
          ~p"/pipelines/#{endpoint}/flow?exchange=#{exchange.id}"
        )

      render_async(view, 10_000)

      # Not the 200 this pipeline's own Respond gives: the wrapper's
      # Continue fails, and with no handler of its own the answer is the
      # fail-closed 500.
      refute has_element?(view, "#pipeline-flow-response-status", "200")
      assert has_element?(view, "#pipeline-flow-response-status", "500")

      assert view |> element("#pipeline-flow-response-way-out-error") |> render() =~
               "health is an inner parameter of platform · health"
    end
  end
end
