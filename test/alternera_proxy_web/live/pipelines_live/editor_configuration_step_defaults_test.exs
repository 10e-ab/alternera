defmodule AlterneraProxyWeb.PipelinesLive.EditorConfigurationStepDefaultsTest do
  @moduledoc """
  Step defaults per plugin on the Configuration step (`plugins.<id>.step_defaults`,
  `Plugins.Configuration.StepDefaults`): set under New steps in this
  pipeline, written into a step of the plugin added from the palette, and,
  changed against the saved pipeline, offered to the steps that hold the
  old value through Apply to steps….
  """

  use AlterneraProxyWeb.ConnCase, async: true
  alias AlterneraProxy.PipelineFactory
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Pipeline

  @prefix "pipeline-step-before-0"

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Step Defaults Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "step_defaults_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp create_pipeline(tenant, steps) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      PipelineFactory.to_flow(%{
        tenant_id: tenant.id,
        name: "Step Defaults Pipeline #{System.unique_integer([:positive])}",
        host_pattern: "step-defaults.example.com",
        priority: 50,
        on_receive: steps
      }),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp config(plugins), do: %{"plugin" => "configuration", "settings" => %{"plugins" => plugins}}

  defp stored_request(pipeline, tenant) do
    Pipeline
    |> Ash.get!(pipeline.id, authorize?: false, tenant: tenant.id)
    |> Flow.split()
    |> Map.fetch!(:request)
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

  defp set_default(view, id, key, value) do
    suffix = if key == "on_error", do: "on-error", else: "timeout"

    view
    |> element("##{@prefix}-plugin-#{id}-defaults-#{suffix}")
    |> render_change(%{"plugin_defaults" => %{id => %{key => value}}})
  end

  defp add_step(view, plugin) do
    view
    |> element("#pipeline-add-step-before")
    |> render_change(%{"_target" => ["add_step", "before"], "add_step" => %{"before" => plugin}})
  end

  test "the defaults are set under New steps in this pipeline and stored", %{
    conn: conn,
    tenant: tenant
  } do
    pipeline = create_pipeline(tenant, [config(%{})])
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    view |> element("##{@prefix}-plugin-add") |> render_change(%{"plugin" => "fail"})
    assert has_element?(view, "##{@prefix}-plugin-fail-defaults", "New steps in this pipeline")

    set_default(view, "fail", "on_error", "continue")
    set_default(view, "fail", "timeout_ms", "8000")
    save(view, pipeline)

    assert [%{"settings" => %{"plugins" => %{"fail" => fail}}}] = stored_request(pipeline, tenant)
    assert fail == %{"step_defaults" => %{"on_error" => "continue", "timeout_ms" => 8000}}

    # Cleared, the key goes.
    set_default(view, "fail", "on_error", "")
    set_default(view, "fail", "timeout_ms", "")
    save(view, pipeline)
    assert [%{"settings" => %{"plugins" => %{"fail" => %{}}}}] = stored_request(pipeline, tenant)
  end

  test "a step added from the palette starts with the defaults; one that exists keeps its own", %{
    conn: conn,
    tenant: tenant
  } do
    pipeline =
      create_pipeline(tenant, [
        config(%{
          "fail" => %{"step_defaults" => %{"on_error" => "continue", "timeout_ms" => 4000}}
        }),
        %{"id" => "kept", "plugin" => "fail", "settings" => %{"status" => 500}}
      ])

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    add_step(view, "fail")
    save(view, pipeline)

    assert [_config, kept, added] = stored_request(pipeline, tenant)
    refute Map.has_key?(kept, "on_error") or Map.has_key?(kept, "timeout_ms")
    assert added["plugin"] == "fail"
    assert added["on_error"] == "continue"
    assert added["timeout_ms"] == 4000
  end

  test "a changed default offers Apply to steps…, ticking the steps on the old value", %{
    conn: conn,
    tenant: tenant
  } do
    pipeline =
      create_pipeline(tenant, [
        config(%{"fail" => %{"step_defaults" => %{"timeout_ms" => 1000}}}),
        %{"id" => "on-old", "plugin" => "fail", "settings" => %{}, "timeout_ms" => 1000},
        %{"id" => "on-none", "plugin" => "fail", "settings" => %{}},
        %{"id" => "own", "plugin" => "fail", "settings" => %{}, "timeout_ms" => 50}
      ])

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    refute has_element?(view, "##{@prefix}-plugin-fail-review")

    set_default(view, "fail", "timeout_ms", "2000")

    assert view |> element("##{@prefix}-plugin-fail-review") |> render() =~
             "2 Fail steps in this pipeline hold the old timeout; 1 more holds a value of its own."

    view |> element("##{@prefix}-plugin-fail-review-open") |> render_click()
    modal = "##{@prefix}-step-defaults-review"
    assert has_element?(view, "#{modal}-tick-on-old[checked]")
    assert has_element?(view, "#{modal}-tick-on-none[checked]")
    refute has_element?(view, "#{modal}-tick-own[checked]")
    # Only a ticked step's value is struck through and given its new one.
    assert has_element?(view, "#{modal}-step-on-old .line-through")
    refute has_element?(view, "#{modal}-becomes-on-old", "stays")
    refute has_element?(view, "#{modal}-step-own .line-through")
    assert has_element?(view, "#{modal}-becomes-own", "stays")
    assert has_element?(view, "#{modal}-tests", "no tests")

    view |> element("#{modal}-apply") |> render_click()
    refute has_element?(view, modal)
    refute has_element?(view, "##{@prefix}-plugin-fail-review")

    save(view, pipeline)

    timeouts = for step <- stored_request(pipeline, tenant), do: {step["id"], step["timeout_ms"]}
    assert {"on-old", 2000} in timeouts
    assert {"on-none", 2000} in timeouts
    assert {"own", 50} in timeouts
  end

  describe "in the Text layout" do
    defp text_layout(conn, pipeline) do
      {:ok, view, _html} = live(conn, ~p"/pipelines/#{pipeline}/flow")
      view |> element("#pipeline-flow-layout-text") |> render_click()
      view
    end

    defp current_text(view) do
      view
      |> element("#pipeline-text-source")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.text()
    end

    defp change_text(view, text) do
      view |> element("#pipeline-text") |> render_hook("pipeline_text_change", %{"text" => text})
    end

    defp typed_step(text, source) do
      String.replace(
        text,
        "implementation:",
        "  - id: typed\n    plugin: fail\n    configuration:\n      message: #{source}\nimplementation:"
      )
    end

    setup %{tenant: tenant} do
      pipeline =
        create_pipeline(tenant, [
          config(%{
            "fail" => %{"step_defaults" => %{"on_error" => "continue", "timeout_ms" => 4000}}
          })
        ])

      {:ok, pipeline: pipeline}
    end

    test "a typed step's defaults come back into the text, and a change made before keeps them",
         %{conn: conn, tenant: tenant, pipeline: pipeline} do
      view = text_layout(conn, pipeline)
      typed = view |> current_text() |> typed_step("one")
      refute typed =~ "message: one\n    timeout_ms"

      change_text(view, typed)
      assert_push_event(view, "pipeline_text:set", %{text: shown})
      assert shown =~ "message: one\n    timeout_ms: 4000\n    on_error: continue"

      # The browser drops a replacement while a change of its own waits: that
      # change, still without the defaults, keeps them, and the text is
      # replaced again.
      change_text(view, String.replace(typed, "message: one", "message: two"))
      assert_push_event(view, "pipeline_text:set", %{text: again})
      assert again =~ "message: two\n    timeout_ms: 4000\n    on_error: continue"

      view |> form("#pipeline-editor-form") |> render_submit()
      assert [_config, added] = stored_request(pipeline, tenant)
      assert added["id"] == "typed"
      assert added["timeout_ms"] == 4000
      assert added["on_error"] == "continue"
    end

    test "a typed step of a plugin that continues on its own takes the On error default", %{
      conn: conn,
      tenant: tenant
    } do
      # Set continues on its own; a typed Set step stores no on_error, which
      # acts as fail, so a default of continue has to be written in.
      pipeline =
        create_pipeline(tenant, [
          config(%{"set" => %{"step_defaults" => %{"on_error" => "continue"}}})
        ])

      view = text_layout(conn, pipeline)

      typed =
        String.replace(
          current_text(view),
          "implementation:",
          "  - id: typed\n    plugin: set\n    configuration:\n      values:\n" <>
            "        - to:\n            in: request_headers\n            name: X-Env\n" <>
            "          value: staging\nimplementation:"
        )

      change_text(view, typed)
      assert_push_event(view, "pipeline_text:set", %{text: shown})
      assert shown =~ "value: staging\n    on_error: continue"

      view |> form("#pipeline-editor-form") |> render_submit()
      assert [_config, added] = stored_request(pipeline, tenant)
      assert added["id"] == "typed"
      assert added["on_error"] == "continue"
    end

    test "with no defaults, a typed Set step starts with Set's own On error", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline = create_pipeline(tenant, [])
      view = text_layout(conn, pipeline)
      assert current_text(view) =~ "before: []\n"

      typed =
        String.replace(
          current_text(view),
          "before: []\n",
          "before:\n  - id: typed\n    plugin: set\n    configuration:\n      values:\n" <>
            "        - to:\n            in: request_headers\n            name: X-Env\n" <>
            "          value: staging\n  - id: written\n    plugin: set\n    configuration:\n" <>
            "      values:\n        - to:\n            in: request_headers\n" <>
            "            name: X-Two\n          value: two\n    on_error: fail\n"
        )

      change_text(view, typed)
      assert_push_event(view, "pipeline_text:set", %{text: shown})
      assert shown =~ "value: staging\n    on_error: continue"
      # The fail written out stays, and the text still says so.
      assert shown =~ "value: two\n    on_error: fail"

      view |> form("#pipeline-editor-form") |> render_submit()
      assert [added, written] = stored_request(pipeline, tenant)
      assert added["on_error"] == "continue"
      refute Map.has_key?(written, "on_error")
    end

    test "once the text shows the defaults, taking them out of it takes them out", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      view = text_layout(conn, pipeline)
      change_text(view, view |> current_text() |> typed_step("one"))
      assert_push_event(view, "pipeline_text:set", %{text: shown})

      # The text as the browser now holds it, then without the timeout.
      change_text(view, shown)

      change_text(
        view,
        String.replace(shown, "message: one\n    timeout_ms: 4000\n", "message: one\n")
      )

      view |> form("#pipeline-editor-form") |> render_submit()
      assert [_config, added] = stored_request(pipeline, tenant)
      refute Map.has_key?(added, "timeout_ms")
      assert added["on_error"] == "continue"
    end
  end
end
