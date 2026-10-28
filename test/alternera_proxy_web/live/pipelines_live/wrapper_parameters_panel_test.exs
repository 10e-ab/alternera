defmodule AlterneraProxyWeb.PipelinesLive.WrapperParametersPanelTest do
  @moduledoc """
  Wrapper parameters in the pipeline editor's Parameters panel and the
  nesting lists under it (spec 059 part 2, FR-020, FR-027, Q10):

    * a row's Kind select offers Call and, on a wrapper (its
      Implementation a Continue), Wrapper; a wrapper row is stored with
      `"kind" => "inner"` and may keep a default;
    * on a pipeline with no Continue the select offers Call only, a
      wrapper row stays shown, and save refuses it under the panel;
    * on a wrapper, the endpoints inside it (`Pipelines.Nesting.inner/2`),
      each classed matches or may match, and whether it fills each
      inner parameter;
    * on any pipeline, the wrappers around it (`Nesting.wrappers/2`) with
      their inner parameters and whether this pipeline fills each.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import AlterneraProxy.PipelineFactory, only: [insert_pipeline: 1]

  alias AlterneraProxy.Pipelines.Pipeline

  @host "health.example.com"
  @continue %{"id" => "next", "plugin" => "continue"}
  @health [
    %{
      "name" => "health",
      "required" => true,
      "type" => "json",
      "kind" => "inner",
      "description" => ""
    }
  ]

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Wrapper Parameters #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "wrapper_parameters_#{System.unique_integer([:positive])}@example.com",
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

  # A Script whose result goes to the inner parameter `name`.
  defp fill(name),
    do: %{
      "id" => "fill-#{name}",
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "source" => "return {ok = true}",
        "targets" => [%{"output" => "body", "to" => %{"in" => "outer", "name" => name}}]
      }
    }

  defp wrapper(tenant, parameters) do
    insert_pipeline(%{
      tenant_id: tenant.id,
      name: "wrapper #{System.unique_integer([:positive])}",
      host_pattern: @host,
      priority: 50,
      conditions: [path_condition("regex", "/health$"), method_condition("GET")],
      parameters: parameters,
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
    |> element("#pipeline-parameter-#{index}-#{field}")
    |> render_change(%{
      "_target" => ["parameters", "#{index}", field],
      "parameters" => %{"#{index}" => %{field => value}}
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

  describe "the Kind select" do
    test "a wrapper offers Wrapper, and save stores the kind and the default", %{
      conn: conn,
      tenant: tenant
    } do
      pipeline = wrapper(tenant, [])
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      assert has_element?(
               view,
               "#pipeline-parameters-kinds",
               "A parameter from the inner pipelines is filled"
             )

      view |> element("#pipeline-parameters-add") |> render_click()
      view |> element("#pipeline-parameters-add") |> render_click()

      # A new row is an input parameter; the kinds are named for who fills
      # them (spec 063 D21).
      assert has_element?(
               view,
               "#pipeline-parameter-0-kind option[value='input'][selected]",
               "From the caller"
             )

      assert has_element?(
               view,
               "#pipeline-parameter-0-kind option[value='inner']",
               "From the inner pipelines"
             )

      set_field(view, 0, "name", "health")
      set_field(view, 0, "kind", "inner")
      set_field(view, 0, "type", "json")
      set_field(view, 0, "required", "true")
      set_field(view, 0, "description", "the upstream's health")
      set_field(view, 1, "name", "region")
      set_field(view, 1, "kind", "inner")
      set_field(view, 1, "default", "eu")

      assert has_element?(view, "#pipeline-parameter-0-kind option[value='inner'][selected]")
      # An inner parameter keeps a default field.
      assert has_element?(view, "#pipeline-parameter-1-default[value='eu']")

      save(view, pipeline)

      assert stored(pipeline, tenant).parameters == [
               %{
                 "name" => "health",
                 "required" => true,
                 "type" => "json",
                 "kind" => "inner",
                 "description" => "the upstream's health"
               },
               %{
                 "name" => "region",
                 "required" => false,
                 "type" => "text",
                 "kind" => "inner",
                 "default" => "eu",
                 "description" => ""
               }
             ]
    end

    test "a pipeline with no Continue offers Call only; a wrapper row stays and save refuses it",
         %{conn: conn, tenant: tenant} do
      pipeline = endpoint(tenant, "plain endpoint", %{})
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")

      view |> element("#pipeline-parameters-add") |> render_click()
      assert has_element?(view, "#pipeline-parameter-0-kind option[value='input'][selected]")
      refute has_element?(view, "#pipeline-parameter-0-kind option[value='inner']")

      # A wrapper row on a pipeline with no Continue (another client's
      # edit, or one left from before the Implementation changed).
      set_field(view, 0, "name", "health")
      set_field(view, 0, "kind", "inner")
      assert has_element?(view, "#pipeline-parameter-0-kind option[value='inner'][selected]")

      save(view, pipeline)

      assert has_element?(view, "#pipeline-parameters-errors")
      assert stored(pipeline, tenant).parameters == []
    end
  end

  describe "Declare from the steps" do
    test "on a wrapper, a name read only after the Continue is declared an inner parameter",
         %{conn: conn, tenant: tenant} do
      reads = fn id, name ->
        %{
          "id" => id,
          "plugin" => "rewrite",
          "settings" => %{
            "rewrites" => [%{"type" => "headers", "set" => %{"x-#{id}" => "${input.#{name}}"}}]
          }
        }
      end

      pipeline =
        insert_pipeline(%{
          tenant_id: tenant.id,
          name: "declaring wrapper #{System.unique_integer([:positive])}",
          host_pattern: @host,
          priority: 50,
          conditions: [path_condition("regex", "/health$")],
          parameters: [],
          before: [reads.("early", "region")],
          implementation: [@continue],
          after: [reads.("late", "health"), reads.("both", "region")]
        })

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/edit")
      view |> element("#pipeline-parameters-declare") |> render_click()

      kinds =
        for index <- 0..1, into: %{} do
          html = view |> element("#pipeline-parameter-#{index}-name") |> render()
          [_, name] = Regex.run(~r/value="([^"]+)"/, html)

          kind =
            view
            |> element("#pipeline-parameter-#{index}-kind option[selected]")
            |> render()
            |> then(&(Regex.run(~r/value="([^"]+)"/, &1) |> List.last()))

          {name, kind}
        end

      assert kinds == %{"health" => "inner", "region" => "input"}
    end
  end

  describe "the nesting lists" do
    setup %{tenant: tenant} do
      wrapper = wrapper(tenant, @health)

      filler =
        endpoint(tenant, "filler", %{
          conditions: [method_condition("GET"), path_condition("equals", "/a/health")],
          before: [fill("health")]
        })

      # No path condition inside a wrapper that has one: a catch-all, may match.
      catch_all = endpoint(tenant, "catch-all", %{})

      elsewhere =
        endpoint(tenant, "elsewhere", %{host_pattern: "other.example.com"})

      {:ok, wrapper: wrapper, filler: filler, catch_all: catch_all, elsewhere: elsewhere}
    end

    test "a wrapper lists the endpoints inside it, classed, with what each fills", %{
      conn: conn,
      wrapper: wrapper,
      filler: filler,
      catch_all: catch_all,
      elsewhere: elsewhere
    } do
      {:ok, view, _html} = live(conn, "/pipelines/#{wrapper.id}/edit")

      assert has_element?(view, "#pipeline-nesting-inner")

      assert has_element?(view, "#pipeline-nesting-inner-#{filler.id}-name", "filler")

      # Its Edit opens that pipeline's editor.
      assert has_element?(
               view,
               "#pipeline-nesting-inner-#{filler.id}-open[href='/pipelines/#{filler.id}/edit']",
               "Edit"
             )

      # The editor it opens goes on the modal stack, its Close back here.
      assert has_element?(
               view,
               "#pipeline-nesting-inner-#{filler.id}-open[data-return-to-current]"
             )

      assert has_element?(view, "#pipeline-nesting-inner-#{filler.id}-class", "matches")

      assert has_element?(
               view,
               "#pipeline-nesting-inner-#{filler.id}-value-health[data-fills='true']"
             )

      assert has_element?(view, "#pipeline-nesting-inner-#{catch_all.id}-class", "may match")

      assert has_element?(
               view,
               "#pipeline-nesting-inner-#{catch_all.id}-value-health[data-fills='false']"
             )

      refute has_element?(view, "#pipeline-nesting-inner-#{elsewhere.id}")
      refute has_element?(view, "#pipeline-nesting-wrappers")
    end

    test "an endpoint lists the wrappers around it and whether it fills each parameter", %{
      conn: conn,
      wrapper: wrapper,
      filler: filler,
      catch_all: catch_all,
      elsewhere: elsewhere
    } do
      {:ok, view, _html} = live(conn, "/pipelines/#{filler.id}/edit")

      assert has_element?(view, "#pipeline-nesting-wrappers")
      assert has_element?(view, "#pipeline-nesting-wrapper-#{wrapper.id}-class", "matches")

      assert has_element?(
               view,
               "#pipeline-nesting-wrapper-#{wrapper.id}-open[href='/pipelines/#{wrapper.id}/edit']" <>
                 "[data-return-to-current]",
               "Edit"
             )

      assert has_element?(
               view,
               "#pipeline-nesting-wrapper-#{wrapper.id}-value-health[data-fills='true']"
             )

      refute has_element?(view, "#pipeline-nesting-inner")

      {:ok, view, _html} = live(conn, "/pipelines/#{catch_all.id}/edit")
      assert has_element?(view, "#pipeline-nesting-wrapper-#{wrapper.id}-class", "may match")

      assert has_element?(
               view,
               "#pipeline-nesting-wrapper-#{wrapper.id}-value-health[data-fills='false']"
             )

      {:ok, view, _html} = live(conn, "/pipelines/#{elsewhere.id}/edit")
      refute has_element?(view, "#pipeline-nesting-wrappers")
    end
  end
end
