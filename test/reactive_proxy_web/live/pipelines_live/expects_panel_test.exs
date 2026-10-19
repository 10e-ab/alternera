defmodule ReactiveProxyWeb.PipelinesLive.ExpectsPanelTest do
  @moduledoc """
  The pipeline editor's Expected values panel and the nesting lists
  (spec 059 part 2, FR-020, FR-027):

    * a wrapper (its Implementation a Continue) edits rows of name, type,
      required and description, stored in its `expects` on save; a save
      refused on `expects` shows under the panel;
    * a pipeline with no Continue gets a note instead of rows to add;
    * on a wrapper, the endpoints inside it (`Pipelines.Nesting.inner/2`),
      each classed matches or may match, and whether it provides each
      expected value;
    * on any pipeline, the wrappers around it (`Nesting.wrappers/2`) with
      what each expects and whether this pipeline provides it.
  """

  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers
  import ReactiveProxy.PipelineFactory, only: [insert_pipeline: 1]

  alias ReactiveProxy.Pipelines.Pipeline

  @host "health.example.com"
  @continue %{"id" => "next", "plugin" => "continue"}
  @health [%{"name" => "health", "required" => true, "type" => "json", "description" => ""}]

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Expects Panel #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "expects_panel_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp path_condition(operator, pattern),
    do: %{"type" => "path", "operator" => operator, "pattern" => pattern}

  defp method_condition(value),
    do: %{"type" => "method", "operator" => "equals", "value" => value}

  defp respond(id),
    do: %{"id" => id, "plugin" => "respond", "settings" => %{"status" => 200, "body" => "ok"}}

  # A Script whose result goes to `provided.<name>`.
  defp provide(name),
    do: %{
      "id" => "provide-#{name}",
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" => "return {ok = true}",
        "targets" => [%{"output" => "body", "to" => %{"in" => "provided", "name" => name}}]
      }
    }

  defp wrapper(tenant, expects) do
    insert_pipeline(%{
      tenant_id: tenant.id,
      name: "wrapper #{System.unique_integer([:positive])}",
      host_pattern: @host,
      priority: 50,
      conditions: [path_condition("regex", "/health$"), method_condition("GET")],
      expects: expects,
      before: [],
      implementation: [@continue],
      after: []
    })
  end

  defp endpoint(tenant, name, attrs) do
    insert_pipeline(
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: name,
          host_pattern: @host,
          priority: 100,
          conditions: [],
          before: [],
          implementation: [respond("answer")],
          after: []
        },
        attrs
      )
    )
  end

  defp stored(pipeline, tenant),
    do: Ash.get!(Pipeline, pipeline.id, authorize?: false, tenant: tenant.id)

  defp set_field(view, index, field, value) do
    view
    |> element("#pipeline-expect-#{index}-#{field}")
    |> render_change(%{
      "_target" => ["expects", "#{index}", field],
      "expects" => %{"#{index}" => %{field => value}}
    })
  end

  defp save(view, pipeline) do
    view
    |> form("#pipeline-editor-form", %{
      "pipeline" => %{
        "name" => pipeline.name,
        "host_pattern" => pipeline.host_pattern,
        "priority" => to_string(pipeline.priority)
      }
    })
    |> render_submit()
  end

  describe "the panel" do
    test "edits the rows of a wrapper and save stores them", %{conn: conn, tenant: tenant} do
      pipeline = wrapper(tenant, [])
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      assert has_element?(view, "#pipeline-expects-empty")
      refute has_element?(view, "#pipeline-expects-no-continue")

      view |> element("#pipeline-expects-add") |> render_click()
      view |> element("#pipeline-expects-add") |> render_click()
      view |> element("#pipeline-expects-add") |> render_click()
      assert has_element?(view, "#pipeline-expect-2-row")
      # An expected value has no default.
      refute has_element?(view, "#pipeline-expect-0-default")

      set_field(view, 0, "name", "health")
      set_field(view, 0, "type", "json")
      set_field(view, 0, "required", "true")
      set_field(view, 0, "description", "the upstream's health")
      set_field(view, 1, "name", "spare")
      set_field(view, 2, "name", "region")

      view |> element("#pipeline-expect-1-remove") |> render_click()
      refute has_element?(view, "#pipeline-expect-2-row")
      assert has_element?(view, "#pipeline-expect-1-name[value='region']")

      save(view, pipeline)

      assert stored(pipeline, tenant).expects == [
               %{
                 "name" => "health",
                 "required" => true,
                 "type" => "json",
                 "description" => "the upstream's health"
               },
               %{"name" => "region", "required" => false, "type" => "text", "description" => ""}
             ]
    end

    test "a pipeline with no Continue gets a note, nothing to add", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline = endpoint(tenant, "plain endpoint", %{})
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      assert has_element?(view, "#pipeline-expects")
      assert has_element?(view, "#pipeline-expects-no-continue")
      refute has_element?(view, "#pipeline-expects-add")
      refute has_element?(view, "#pipeline-expect-0-row")
    end

    test "a save refused on the expected values shows under the panel", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline = wrapper(tenant, [])
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      view |> element("#pipeline-expects-add") |> render_click()
      set_field(view, 0, "name", "1bad")

      save(view, pipeline)

      assert has_element?(view, "#pipeline-expects-errors")
      assert stored(pipeline, tenant).expects == []
    end
  end

  describe "the nesting lists" do
    setup %{tenant: tenant} do
      wrapper = wrapper(tenant, @health)

      provider =
        endpoint(tenant, "provider", %{
          conditions: [method_condition("GET"), path_condition("equals", "/a/health")],
          before: [provide("health")]
        })

      # No path condition inside a wrapper that has one: a catch-all, may match.
      catch_all = endpoint(tenant, "catch-all", %{})

      elsewhere =
        endpoint(tenant, "elsewhere", %{host_pattern: "other.example.com"})

      {:ok, wrapper: wrapper, provider: provider, catch_all: catch_all, elsewhere: elsewhere}
    end

    test "a wrapper lists the endpoints inside it, classed, with what each provides", %{
      conn: conn,
      wrapper: wrapper,
      provider: provider,
      catch_all: catch_all,
      elsewhere: elsewhere
    } do
      {:ok, view, _html} = live(conn, "/pipelines/#{wrapper.id}/edit")

      assert has_element?(view, "#pipeline-nesting-inner")

      assert has_element?(
               view,
               "#pipeline-nesting-inner-#{provider.id} a[href='/pipelines/#{provider.id}/edit']",
               "provider"
             )

      assert has_element?(view, "#pipeline-nesting-inner-#{provider.id}-class", "matches")

      assert has_element?(
               view,
               "#pipeline-nesting-inner-#{provider.id}-value-health[data-provides='true']"
             )

      assert has_element?(view, "#pipeline-nesting-inner-#{catch_all.id}-class", "may match")

      assert has_element?(
               view,
               "#pipeline-nesting-inner-#{catch_all.id}-value-health[data-provides='false']"
             )

      refute has_element?(view, "#pipeline-nesting-inner-#{elsewhere.id}")
      refute has_element?(view, "#pipeline-nesting-wrappers")
    end

    test "an endpoint lists the wrappers around it and whether it provides each value", %{
      conn: conn,
      wrapper: wrapper,
      provider: provider,
      catch_all: catch_all,
      elsewhere: elsewhere
    } do
      {:ok, view, _html} = live(conn, "/pipelines/#{provider.id}/edit")

      assert has_element?(view, "#pipeline-nesting-wrappers")
      assert has_element?(view, "#pipeline-nesting-wrapper-#{wrapper.id}-class", "matches")

      assert has_element?(
               view,
               "#pipeline-nesting-wrapper-#{wrapper.id}-value-health[data-provides='true']"
             )

      refute has_element?(view, "#pipeline-nesting-inner")

      {:ok, view, _html} = live(conn, "/pipelines/#{catch_all.id}/edit")
      assert has_element?(view, "#pipeline-nesting-wrapper-#{wrapper.id}-class", "may match")

      assert has_element?(
               view,
               "#pipeline-nesting-wrapper-#{wrapper.id}-value-health[data-provides='false']"
             )

      {:ok, view, _html} = live(conn, "/pipelines/#{elsewhere.id}/edit")
      refute has_element?(view, "#pipeline-nesting-wrappers")
    end
  end
end
