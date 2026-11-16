defmodule AlterneraProxyWeb.PipelinesLive.CallEditorParametersTest do
  @moduledoc """
  The Call step editor and a callee's declared parameters (spec 059
  FR-003, FR-010, scenario 1): a declaring callee's parameters are listed
  required first, each with its default as the placeholder and its
  description as the hint; a stored input row has "Don't pass when empty",
  stored as `"omit_empty": true`; an undeclared callee keeps the inferred
  list (056 S4); an inner parameter (spec 059 Q10) is no field.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Pipeline

  @card "pipeline-step-before-0"

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Call Parameters #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "call_parameters_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp create_pipeline(tenant, name, attrs) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "#{name} #{System.unique_integer([:positive])}",
          host_pattern: "#{String.downcase(name)}.example.com",
          priority: 50,
          before: [],
          implementation: [%{"id" => "next", "type" => "continue"}],
          after: []
        },
        attrs
      ),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp request_steps(pipeline, tenant) do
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

  defp stamp(template) do
    %{
      "id" => "stamp",
      "plugin" => "rewrite",
      "settings" => %{
        "rewrites" => [%{"type" => "headers", "set" => %{"X-Greet" => template}}]
      }
    }
  end

  # `example · greeting` of scenario 1, `lang` declared before `name` so
  # the required-first order shows.
  defp greeting(tenant) do
    create_pipeline(tenant, "Greeting", %{
      before: [stamp("${input.name} ${input.lang}")],
      parameters: [
        %{
          "name" => "lang",
          "required" => false,
          "type" => "text",
          "default" => "en",
          "description" => "sv, de or en"
        },
        %{
          "name" => "name",
          "required" => true,
          "type" => "text",
          "description" => "the name to greet"
        }
      ]
    })
  end

  defp call_step(callee, inputs) do
    %{
      "id" => "greet",
      "plugin" => "call",
      "settings" => %{"pipeline_id" => callee.id, "inputs" => inputs}
    }
  end

  test "a declaring callee's parameters: required first, default placeholder, description hint",
       %{conn: conn, tenant: tenant} do
    callee = greeting(tenant)
    main = create_pipeline(tenant, "Main", %{})

    {:ok, view, _html} = live(conn, "/pipelines/#{main.id}/flow?pipeline_layout=parallel")

    view
    |> element("#pipeline-add-step-before")
    |> render_change(%{"_target" => ["add_step", "before"], "add_step" => %{"before" => "call"}})

    view |> element("##{@card}-pipeline") |> render_change(%{"#{@card}-pipeline" => callee.id})

    html = view |> element("##{@card}-inputs") |> render()
    {name_at, _} = :binary.match(html, "#{@card}-input-name-row")
    {lang_at, _} = :binary.match(html, "#{@card}-input-lang-row")
    assert name_at < lang_at

    assert has_element?(view, "##{@card}-input-name-required", "required")
    refute has_element?(view, "##{@card}-input-lang-required")

    assert has_element?(view, "##{@card}-input-lang[placeholder='en']")
    assert has_element?(view, "##{@card}-input-name-hint", "the name to greet")
    assert has_element?(view, "##{@card}-input-lang-hint", "sv, de or en")

    refute has_element?(view, "##{@card}-input-name-unread")
    refute has_element?(view, "##{@card}-input-lang-unread")
  end

  test "a chosen pipeline has an Edit link to its editor; none before one is chosen",
       %{conn: conn, tenant: tenant} do
    callee = greeting(tenant)
    main = create_pipeline(tenant, "Main", %{})

    {:ok, view, _html} = live(conn, "/pipelines/#{main.id}/flow?pipeline_layout=parallel")

    view
    |> element("#pipeline-add-step-before")
    |> render_change(%{"_target" => ["add_step", "before"], "add_step" => %{"before" => "call"}})

    refute has_element?(view, "##{@card}-pipeline-edit")

    view |> element("##{@card}-pipeline") |> render_change(%{"#{@card}-pipeline" => callee.id})

    assert has_element?(view, "##{@card}-pipeline-edit[href='/pipelines/#{callee.id}/flow']")
  end

  test "private pipelines are listed first, under their own heading",
       %{conn: conn, tenant: tenant} do
    private = create_pipeline(tenant, "Shared", %{private: true})
    other = create_pipeline(tenant, "Other", %{})
    main = create_pipeline(tenant, "Main", %{})

    {:ok, view, _html} = live(conn, "/pipelines/#{main.id}/flow?pipeline_layout=parallel")

    view
    |> element("#pipeline-add-step-before")
    |> render_change(%{"_target" => ["add_step", "before"], "add_step" => %{"before" => "call"}})

    select = "##{@card}-pipeline"

    assert has_element?(
             view,
             "#{select} optgroup[label='Private (called only)'] option[value='#{private.id}']"
           )

    assert has_element?(
             view,
             "#{select} optgroup[label='Matching requests'] option[value='#{other.id}']"
           )
  end

  test "a callee's inner parameters are no fields: the pipelines inside it fill them",
       %{conn: conn, tenant: tenant} do
    callee =
      create_pipeline(tenant, "Wrapper", %{
        after: [stamp("${input.name} ${input.health}")],
        parameters: [
          %{"name" => "name", "required" => true},
          %{"name" => "health", "kind" => "inner", "type" => "json"}
        ]
      })

    main = create_pipeline(tenant, "Main", %{})

    {:ok, view, _html} = live(conn, "/pipelines/#{main.id}/flow?pipeline_layout=parallel")

    view
    |> element("#pipeline-add-step-before")
    |> render_change(%{"_target" => ["add_step", "before"], "add_step" => %{"before" => "call"}})

    view |> element("##{@card}-pipeline") |> render_change(%{"#{@card}-pipeline" => callee.id})

    assert has_element?(view, "##{@card}-input-name-row")
    refute has_element?(view, "##{@card}-input-health-row")
  end

  test "Don't pass when empty stores omit_empty on the row", %{conn: conn, tenant: tenant} do
    callee = greeting(tenant)

    main =
      create_pipeline(tenant, "Main", %{
        before: [call_step(callee, [%{"name" => "name", "value" => "${path}"}])]
      })

    {:ok, view, _html} = live(conn, "/pipelines/#{main.id}/flow?pipeline_layout=parallel")

    # Only a stored input has the box.
    refute has_element?(view, "##{@card}-input-lang-omit")
    refute has_element?(view, "##{@card}-input-name-omit[checked]")

    omit = "#{@card}-omit-name"

    view
    |> element("##{@card}-input-name-omit")
    |> render_change(%{"_target" => [omit], omit => "true"})

    assert has_element?(view, "##{@card}-input-name-omit[checked]")
    save(view, main)

    assert [%{"settings" => settings}] = request_steps(main, tenant)

    assert settings["inputs"] == [
             %{"name" => "name", "value" => "${path}", "omit_empty" => true}
           ]
  end

  test "Don't pass when empty says what follows: the default, or the call failing", %{
    conn: conn,
    tenant: tenant
  } do
    callee = greeting(tenant)

    main =
      create_pipeline(tenant, "Main", %{
        before: [
          call_step(callee, [
            %{"name" => "name", "value" => "${path}"},
            %{"name" => "lang", "value" => "${path}"}
          ])
        ]
      })

    {:ok, view, _html} = live(conn, "/pipelines/#{main.id}/flow?pipeline_layout=parallel")

    assert view
           |> element("label:has(##{@card}-input-lang-omit)")
           |> render() =~ "Don&#39;t pass when empty (use the default, en)"

    assert view
           |> element("label:has(##{@card}-input-name-omit)")
           |> render() =~ "the call then fails with input_error"
  end

  test "unchecking Don't pass when empty removes the key", %{conn: conn, tenant: tenant} do
    callee = greeting(tenant)

    main =
      create_pipeline(tenant, "Main", %{
        before: [
          call_step(callee, [%{"name" => "name", "value" => "${path}", "omit_empty" => true}])
        ]
      })

    {:ok, view, _html} = live(conn, "/pipelines/#{main.id}/flow?pipeline_layout=parallel")
    assert has_element?(view, "##{@card}-input-name-omit[checked]")

    omit = "#{@card}-omit-name"

    view
    |> element("##{@card}-input-name-omit")
    |> render_change(%{"_target" => [omit], omit => "false"})

    save(view, main)

    assert [%{"settings" => settings}] = request_steps(main, tenant)
    assert settings["inputs"] == [%{"name" => "name", "value" => "${path}"}]
  end

  test "a new value keeps the row's omit_empty", %{conn: conn, tenant: tenant} do
    callee = greeting(tenant)

    main =
      create_pipeline(tenant, "Main", %{
        before: [
          call_step(callee, [%{"name" => "name", "value" => "${path}", "omit_empty" => true}])
        ]
      })

    {:ok, view, _html} = live(conn, "/pipelines/#{main.id}/flow?pipeline_layout=parallel")
    assert has_element?(view, "##{@card}-input-name-omit[checked]")

    name = "#{@card}-input-name"
    view |> element("##{name}") |> render_change(%{"_target" => [name], name => "${method}"})
    save(view, main)

    assert [%{"settings" => settings}] = request_steps(main, tenant)

    assert settings["inputs"] == [
             %{"name" => "name", "value" => "${method}", "omit_empty" => true}
           ]
  end

  test "an undeclared callee keeps the inferred list", %{conn: conn, tenant: tenant} do
    callee = create_pipeline(tenant, "Part", %{before: [stamp("${input.item_number}")]})
    main = create_pipeline(tenant, "Main", %{})

    {:ok, view, _html} = live(conn, "/pipelines/#{main.id}/flow?pipeline_layout=parallel")

    view
    |> element("#pipeline-add-step-before")
    |> render_change(%{"_target" => ["add_step", "before"], "add_step" => %{"before" => "call"}})

    view |> element("##{@card}-pipeline") |> render_change(%{"#{@card}-pipeline" => callee.id})

    assert has_element?(view, "label[for='#{@card}-input-item_number']", "item_number")
    assert has_element?(view, "##{@card}-input-item_number[placeholder='(not passed)']")
    refute has_element?(view, "##{@card}-input-item_number-required")
    refute has_element?(view, "##{@card}-input-item_number-hint")
    refute has_element?(view, "##{@card}-input-item_number-unread")
  end
end
