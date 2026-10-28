defmodule AlterneraProxyWeb.PipelinesLive.EditorBodyTransformationsTest do
  @moduledoc """
  Body transformations in a pipeline's Transform steps, one on the request
  and one on the response: both steps' pickers offer the type, a row's action select switches the inputs and the stored
  fields, an invalid one is refused without being saved, the note under the
  step follows the tenant's body transformations setting, and the pipeline
  detail panel names them.
  """

  # async: false — the editor reads the body transformations setting from
  # the application-wide settings cache. An async test gets a cache instance
  # of its own, which the LiveView process does not see.
  use AlterneraProxyWeb.ConnCase, async: false
  alias AlterneraProxy.PipelineFactory
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import ExUnit.CaptureLog

  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Pipeline

  @method %{"type" => "method", "value" => "POST"}
  @append %{"action" => "append", "value" => "!"}
  @regex %{"action" => "regex_replace", "pattern" => "a", "replacement" => "b"}

  setup %{conn: conn} do
    tenant =
      create_tenant(%{
        name: "Pipeline Body Tx Tenant #{System.unique_integer([:positive])}",
        body_transformations_enabled: false
      })

    user =
      create_user(%{
        email: "pipeline_body_tx_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  # A pipeline with a request Transform step in Before, Upstream in
  # Implementation and a response Transform step in After, holding the lists `by_side` names.
  # `extra` adds pipeline attributes (`body_max_bytes`, `over_limit`).
  defp create_pipeline(tenant, by_side, extra \\ %{}) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: "Body Tx Pipeline #{System.unique_integer([:positive])}",
        host_pattern: "api.example.com",
        priority: 50,
        conditions: [@method],
        on_receive: [
          %{
            "plugin" => "transform",
            "settings" => %{"actions" => Map.get(by_side, "request", [])}
          }
        ],
        on_send: [
          %{
            "plugin" => "transform",
            "settings" => %{"actions" => Map.get(by_side, "response", [])}
          }
        ]
      }
      |> Map.merge(extra)
      |> PipelineFactory.to_flow(),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  # A pipeline whose On receive holds one Script step with `settings`.
  defp create_script_pipeline(tenant, settings) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      PipelineFactory.to_flow(%{
        tenant_id: tenant.id,
        name: "Body Tx Script Pipeline #{System.unique_integer([:positive])}",
        host_pattern: "api.example.com",
        priority: 50,
        conditions: [@method],
        on_receive: [%{"plugin" => "script", "settings" => settings}]
      }),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  # A pipeline whose On receive holds one Transform step per actions list.
  defp create_request_pipeline(tenant, actions_per_step, on_send \\ []) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      PipelineFactory.to_flow(%{
        tenant_id: tenant.id,
        name: "Body Tx Streaming Pipeline #{System.unique_integer([:positive])}",
        host_pattern: "api.example.com",
        priority: 50,
        conditions: [@method],
        on_receive:
          Enum.map(actions_per_step, fn actions ->
            %{"plugin" => "transform", "settings" => %{"actions" => actions}}
          end),
        on_send:
          Enum.map(on_send, fn actions ->
            %{"plugin" => "transform", "settings" => %{"actions" => actions}}
          end)
      }),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  # The stored list of one side's step.
  defp stored(pipeline, tenant, side) do
    stored = Ash.get!(Pipeline, pipeline.id, authorize?: false, tenant: tenant.id)
    %{request: request_steps, response: response_steps} = Flow.split(stored)
    [%{"plugin" => "transform", "settings" => request}] = request_steps
    [%{"plugin" => "transform", "settings" => response}] = response_steps

    settings = if side == "request", do: request, else: response
    Map.get(settings, "actions", [])
  end

  # The card of each side's step in `create_pipeline/2`'s pipeline: the
  # request step first in Before, the response step first in After.
  defp card("request"), do: "pipeline-step-before-0"
  defp card("response"), do: "pipeline-step-after-0"

  # Adds a body action on `side` through its picker (which lists the
  # actions themselves) and returns the row of the new action.
  defp add_body_transformation(view, side, action \\ "append") do
    row = view |> render() |> rows(side) |> length()
    name = "#{card(side)}-add-#{side}"

    view
    |> element("##{name}")
    |> render_change(%{name => action})

    assert length(rows(render(view), side)) == row + 1
    row
  end

  defp rows(html, side) do
    ~r/id="#{card(side)}-#{side}-(\d+)"/
    |> Regex.scan(html, capture: :all_but_first)
    |> List.flatten()
    |> Enum.uniq()
  end

  # A field as the browser reports it while it is typed: its own change
  # event, `_target` naming it.
  defp type_into(view, side, row, field, value) do
    name = "#{card(side)}-#{side}-#{row}-#{field}"

    view
    |> element("##{name}")
    |> render_change(%{"_target" => [name], name => value})
  end

  defp save(view, pipeline) do
    view
    |> form("#pipeline-editor-form", %{
      "pipeline" => %{
        "name" => pipeline.name,
        "host_pattern" => pipeline.host_pattern,
        "priority" => "50"
      }
    })
    |> render_submit()
  end

  describe "adding and saving" do
    test "both pickers list the body actions by name, and nothing else", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline = create_pipeline(tenant, %{})
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      for side <- ~w(request response) do
        picker = "##{card(side)}-add-#{side}"
        assert view |> element("#{picker} option[value='']") |> render() =~ "Add action..."
        assert view |> element("#{picker} option[value='json_set']") |> render() =~ "JSON set"

        for action <- ~w(replace append prepend regex_replace json_set json_remove json_merge) do
          assert has_element?(view, "#{picker} option[value='#{action}']")
        end

        refute has_element?(view, "#{picker} option[value='body']")
        refute has_element?(view, "#{picker} option[value='headers']")
      end
    end

    test "a request body append saves its action and value", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant, %{})
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      key = add_body_transformation(view, "request", "append")
      type_into(view, "request", key, "value", "!")

      save(view, pipeline)

      assert stored(pipeline, tenant, "request") == [@append]
      assert stored(pipeline, tenant, "response") == []
    end

    test "a response regex replace saves its pattern and replacement", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline = create_pipeline(tenant, %{})
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      key = add_body_transformation(view, "response", "regex_replace")
      type_into(view, "response", key, "pattern", "a+")
      type_into(view, "response", key, "replacement", "b")

      save(view, pipeline)

      assert stored(pipeline, tenant, "response") == [
               %{
                 "action" => "regex_replace",
                 "pattern" => "a+",
                 "replacement" => "b"
               }
             ]

      assert stored(pipeline, tenant, "request") == []
    end

    test "JSON set, remove and merge save the fields their action reads", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline = create_pipeline(tenant, %{})
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      set = add_body_transformation(view, "request", "json_set")
      type_into(view, "request", set, "field", "user.name")
      type_into(view, "request", set, "value", ~s("Ada"))

      remove = add_body_transformation(view, "response", "json_remove")
      type_into(view, "response", remove, "field", "user.password")

      merge = add_body_transformation(view, "response", "json_merge")
      type_into(view, "response", merge, "value", ~s({"debug": true}))

      save(view, pipeline)

      assert stored(pipeline, tenant, "request") == [
               %{
                 "action" => "json_set",
                 "field" => "user.name",
                 "value" => ~s("Ada")
               }
             ]

      # Rows keep the order they were added in.
      assert stored(pipeline, tenant, "response") == [
               %{"action" => "json_remove", "field" => "user.password"},
               %{"action" => "json_merge", "value" => ~s({"debug": true})}
             ]
    end

    test "an added action is labelled with its name and shows the inputs it reads", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline = create_pipeline(tenant, %{})
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      append = add_body_transformation(view, "request", "append")
      regex = add_body_transformation(view, "request", "regex_replace")
      remove = add_body_transformation(view, "request", "json_remove")

      for {row, label, present, absent} <- [
            {append, "Append", ["value"], ["pattern", "field"]},
            {regex, "Regex replace", ["pattern", "replacement"], ["value", "field"]},
            {remove, "JSON remove", ["field"], ["value", "pattern"]}
          ] do
        prefix = "#pipeline-step-before-0-request-#{row}"
        assert view |> element(prefix) |> render() =~ label
        # No second action select inside the row.
        refute has_element?(view, "#{prefix}-action")
        for field <- present, do: assert(has_element?(view, "#{prefix}-#{field}"))
        for field <- absent, do: refute(has_element?(view, "#{prefix}-#{field}"))
      end

      type_into(view, "request", regex, "pattern", "x")
      type_into(view, "request", remove, "field", "a")
      save(view, pipeline)

      assert stored(pipeline, tenant, "request") == [
               %{"action" => "append", "value" => ""},
               %{"action" => "regex_replace", "pattern" => "x", "replacement" => ""},
               %{"action" => "json_remove", "field" => "a"}
             ]
    end

    test "an invalid body transformation shows the save error and is not stored", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline = create_pipeline(tenant, %{})
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      key = add_body_transformation(view, "request", "regex_replace")
      type_into(view, "request", key, "pattern", "(")

      # The refusal is logged as an error; keep it out of the test output.
      capture_log(fn -> save(view, pipeline) end)

      assert render(view) =~ "does not compile"
      assert stored(pipeline, tenant, "request") == []
    end
  end

  describe "the note under the step" do
    test "renders nothing without a body transformation", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant, %{})
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      for side <- ~w(request response) do
        refute has_element?(view, "##{card(side)}-body-transformation-off-note")
      end
    end

    test "with body transformations off and Refuse, says the body steps fail and links to the setting",
         %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant, %{"response" => [@append]})
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      # The response step has the body transformation; the request step not.
      refute has_element?(view, "#pipeline-step-before-0-body-transformation-off-note")

      note = view |> element("#pipeline-step-after-0-body-transformation-off-note") |> render()
      assert note =~ "Body transformations are off for this tenant"
      assert note =~ "body steps fail with body_unavailable (Over the limit: Refuse)"
      assert note =~ "Allow body transformations"

      assert has_element?(
               view,
               "#pipeline-step-after-0-body-transformation-off-note a#pipeline-step-after-0-body-transformation-settings-link[href='/tenants/#{tenant.id}?tenants_tab=settings']"
             )
    end

    test "is shown once, under the first Transform step with an action", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline = create_pipeline(tenant, %{"request" => [@append], "response" => [@append]})
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      assert has_element?(view, "#pipeline-step-before-0-body-transformation-off-note")
      refute has_element?(view, "#pipeline-step-after-0-body-transformation-off-note")

      # Without the first step's action, the second step carries it, first
      # in After.
      view |> element("#pipeline-step-before-0-remove") |> render_click()
      assert has_element?(view, "#pipeline-step-after-0-body-transformation-off-note")
    end

    test "with Bypass, says the body steps are skipped", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant, %{"request" => [@append]}, %{over_limit: "bypass"})
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      note = view |> element("#pipeline-step-before-0-body-transformation-off-note") |> render()

      assert note =~
               "body steps are skipped and the body goes on unchanged (Over the limit: Bypass)"

      refute note =~ "body_unavailable"
    end

    test "follows the Over the limit select before it is saved", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant, %{"request" => [@append]})
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      view
      |> form("#pipeline-editor-form", %{"pipeline" => %{"over_limit" => "bypass"}})
      |> render_change()

      assert view
             |> element("#pipeline-step-before-0-body-transformation-off-note")
             |> render() =~ "(Over the limit: Bypass)"
    end

    test "appears as soon as a body transformation is added", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant, %{})
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      add_body_transformation(view, "request")

      assert has_element?(view, "#pipeline-step-before-0-body-transformation-off-note")
    end

    test "a Script step that writes the body, its default target, carries it too",
         %{conn: conn, tenant: tenant} do
      pipeline = create_script_pipeline(tenant, %{"source" => ~s|error("boom")|})
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      note =
        view |> element("#pipeline-step-before-0-body-transformation-off-note") |> render()

      assert note =~ "Body transformations are off for this tenant"
      assert note =~ "body_unavailable"
    end

    test "a Script step that neither reads nor writes a body does not", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline =
        create_script_pipeline(tenant, %{
          "source" => ~s|return "1"|,
          "target" => %{"in" => "request_headers", "name" => "X-One"}
        })

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      refute has_element?(view, "#pipeline-step-before-0-body-transformation-off-note")
    end

    test "with body transformations on, shows no note", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant, %{"request" => [@append]})

      # The cache entry is what the editor reads; write it last, after every
      # other write of the setup.
      update_tenant_and_sync(tenant, %{body_transformations_enabled: true})

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      refute has_element?(view, "#pipeline-step-before-0-body-transformation-off-note")
      refute render(view) =~ "holds it in memory"
    end
  end

  describe "Over the limit" do
    test "is shown with an empty limit and with 0, with its hint", %{conn: conn, tenant: tenant} do
      for limit <- [nil, 0] do
        pipeline = create_pipeline(tenant, %{}, %{body_max_bytes: limit})
        {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

        assert has_element?(
                 view,
                 "#pipeline_over_limit[aria-describedby='pipeline_over_limit-hint']"
               )

        assert has_element?(view, "#pipeline_over_limit-hint", "a body the proxy cannot hold")
        assert has_element?(view, "#pipeline_over_limit-hint", "body transformations off")
      end
    end

    test "saving without touching it keeps the stored value", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant, %{}, %{over_limit: "bypass"})
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      assert has_element?(view, "#pipeline_over_limit option[value='bypass'][selected]")

      save(view, pipeline)

      assert Ash.get!(Pipeline, pipeline.id, authorize?: false, tenant: tenant.id).over_limit ==
               "bypass"
    end

    test "changing it to Bypass without a limit saves it", %{conn: conn, tenant: tenant} do
      pipeline = create_pipeline(tenant, %{})
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      view
      |> form("#pipeline-editor-form", %{
        "pipeline" => %{
          "name" => pipeline.name,
          "host_pattern" => pipeline.host_pattern,
          "priority" => "50",
          "over_limit" => "bypass"
        }
      })
      |> render_submit()

      stored = Ash.get!(Pipeline, pipeline.id, authorize?: false, tenant: tenant.id)
      assert stored.over_limit == "bypass"
      assert stored.body_max_bytes == nil
    end
  end

  test "the pipeline detail panel names the body transformations", %{conn: conn, tenant: tenant} do
    pipeline =
      create_pipeline(tenant, %{
        "request" => [
          @append,
          %{
            "action" => "json_set",
            "field" => "user.name",
            "value" => ~s("Ada")
          }
        ],
        "response" => [
          %{
            "action" => "regex_replace",
            "pattern" => "a+",
            "replacement" => "b"
          },
          %{"action" => "json_remove", "field" => "user.password"}
        ]
      })

    {:ok, view, _html} = live(conn, "/pipelines?pipelines_view=table")
    render_click(view, "toggle_expand", %{"id" => pipeline.id})
    html = render(view)

    assert html =~ "append &quot;!&quot;"
    assert html =~ "json_set user.name = &quot;Ada&quot;"
    assert html =~ "regex_replace /a+/ → b"
    assert html =~ "json_remove user.password"
  end

  describe "the streaming cue on a step card" do
    test "marks a streaming step, and a holding one with its reason", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline = create_request_pipeline(tenant, [[@append], [@regex]])
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      assert has_element?(view, "#pipeline-step-before-0-streams")
      refute has_element?(view, "#pipeline-step-before-0-holds")

      refute has_element?(view, "#pipeline-step-before-1-streams")

      assert has_element?(
               view,
               "#pipeline-step-before-1-holds[title*='regex_replace needs the whole body']"
             )
    end

    # Each side streams on its own: a streaming request step says nothing
    # about the response's steps.
    test "is judged per side", %{conn: conn, tenant: tenant} do
      pipeline = create_request_pipeline(tenant, [[@append]], [[@regex]])
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      assert has_element?(view, "#pipeline-step-before-0-streams")
      assert has_element?(view, "#pipeline-step-after-0")
      refute has_element?(view, "#pipeline-step-after-0-holds")
    end

    test "shows nothing when no step streams", %{conn: conn, tenant: tenant} do
      pipeline = create_request_pipeline(tenant, [[@regex]])
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      assert has_element?(view, "#pipeline-step-before-0")
      refute has_element?(view, "#pipeline-step-before-0-streams")
      refute has_element?(view, "#pipeline-step-before-0-holds")
    end
  end
end
