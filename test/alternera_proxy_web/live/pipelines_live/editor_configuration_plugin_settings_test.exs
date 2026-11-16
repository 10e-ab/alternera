defmodule AlterneraProxyWeb.PipelinesLive.EditorConfigurationPluginSettingsTest do
  @moduledoc """
  The Plugin settings group of the Configuration step's editor
  (`ConfigurationEditor.PluginSettingsGroup`): Add plugin lists the step
  plugins (not Configuration, a pivot or a container), Add setting that
  plugin's configurable fields, each drawn from its schema, stored as
  `"plugins" => %{id => %{key => value}}`; a plugin and a field each
  remove. Without the Configuration licence feature the group stays
  editable and a save keeps the stored proxy keys.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  alias AlterneraProxy.PipelineFactory
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Pipeline

  @prefix "pipeline-step-before-0"

  setup %{conn: conn} do
    Licensing.put_test_override(:features, %{configuration_plugin: true})
    on_exit(fn -> Licensing.delete_test_override(:features) end)

    tenant =
      create_tenant(%{name: "Plugin Settings Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "plugin_settings_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  defp create_pipeline(tenant, settings) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      PipelineFactory.to_flow(%{
        tenant_id: tenant.id,
        name: "Plugin Settings Pipeline #{System.unique_integer([:positive])}",
        host_pattern: "plugin-settings.example.com",
        priority: 50,
        on_receive: [%{"plugin" => "configuration", "settings" => settings}]
      }),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp stored_settings(pipeline, tenant) do
    %{request: [%{"plugin" => "configuration", "settings" => settings}]} =
      Pipeline
      |> Ash.get!(pipeline.id, authorize?: false, tenant: tenant.id)
      |> Flow.split()

    settings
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

  defp add_plugin(view, id),
    do: view |> element("##{@prefix}-plugin-add") |> render_change(%{"plugin" => id})

  defp add_field(view, id, key),
    do:
      view
      |> element("##{@prefix}-plugin-#{id}-add")
      |> render_change(%{"add_field" => %{id => key}})

  defp set_value(view, id, key, value) do
    view
    |> element("##{@prefix}-plugin-#{id}-#{key}")
    |> render_change(%{"plugin_values" => %{id => %{key => value}}})
  end

  test "Add plugin lists step plugins, never Configuration, a pivot or a container", %{
    conn: conn,
    tenant: tenant
  } do
    pipeline = create_pipeline(tenant, %{"timeout_ms" => 2000})
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    assert has_element?(view, "##{@prefix}-plugin-add option[value='fail']")
    assert has_element?(view, "##{@prefix}-plugin-add option[value='request']")
    refute has_element?(view, "##{@prefix}-plugin-add option[value='configuration']")
    refute has_element?(view, "##{@prefix}-plugin-add option[value='continue']")
    refute has_element?(view, "##{@prefix}-plugin-add option[value='throttle']")
    # Rewrite has no configurable field, but may have step defaults.
    assert has_element?(view, "##{@prefix}-plugin-add option[value='rewrite']")
    add_plugin(view, "rewrite")
    assert has_element?(view, "##{@prefix}-plugin-rewrite-defaults")
    refute has_element?(view, "##{@prefix}-plugin-rewrite-add")
  end

  test "a plugin's fields are drawn from its schema and stored by id and key", %{
    conn: conn,
    tenant: tenant
  } do
    pipeline = create_pipeline(tenant, %{"timeout_ms" => 2000})
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    add_plugin(view, "request")
    assert has_element?(view, "##{@prefix}-plugin-request")
    refute has_element?(view, "##{@prefix}-plugin-add option[value='request']")
    # Its signature fields are never offered.
    assert has_element?(view, "##{@prefix}-plugin-request-add option[value='url']")
    refute has_element?(view, "##{@prefix}-plugin-request-add option[value='targets']")

    add_field(view, "request", "method")
    assert has_element?(view, "select##{@prefix}-plugin-request-method option[value='POST']")
    set_value(view, "request", "method", "POST")

    add_field(view, "request", "url")
    assert has_element?(view, "input[type='text']##{@prefix}-plugin-request-url")
    set_value(view, "request", "url", "{{BASE_URL}}/v1")

    add_field(view, "request", "success_statuses")
    assert has_element?(view, "textarea##{@prefix}-plugin-request-success_statuses")
    set_value(view, "request", "success_statuses", "200\n\n201\n")

    add_plugin(view, "fail")
    add_field(view, "fail", "status")
    assert has_element?(view, "input[type='number']##{@prefix}-plugin-fail-status[min='100']")
    set_value(view, "fail", "status", "418")

    add_plugin(view, "store")
    add_field(view, "store", "create_if_missing")
    assert has_element?(view, "##{@prefix}-plugin-store-create_if_missing option[value='false']")
    set_value(view, "store", "create_if_missing", "false")

    save(view, pipeline)

    assert stored_settings(pipeline, tenant) == %{
             "timeout_ms" => 2000,
             "plugins" => %{
               "request" => %{
                 "method" => "POST",
                 "url" => "{{BASE_URL}}/v1",
                 "success_statuses" => ["200", "201"]
               },
               "fail" => %{"status" => 418},
               "store" => %{"create_if_missing" => false}
             }
           }
  end

  test "a stored value is shown, and removing a field, then the plugin, drops them", %{
    conn: conn,
    tenant: tenant
  } do
    pipeline =
      create_pipeline(tenant, %{
        "plugins" => %{"fail" => %{"status" => 418, "message" => "teapot"}}
      })

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    assert has_element?(view, "##{@prefix}-plugin-fail-status[value='418']")
    assert has_element?(view, "##{@prefix}-plugin-fail-message[value='teapot']")
    refute has_element?(view, "##{@prefix}-plugin-fail-add option[value='status']")

    view |> element("##{@prefix}-plugin-fail-message-remove") |> render_click()
    refute has_element?(view, "##{@prefix}-plugin-fail-message")
    save(view, pipeline)
    assert stored_settings(pipeline, tenant) == %{"plugins" => %{"fail" => %{"status" => 418}}}

    view |> element("##{@prefix}-plugin-fail-remove") |> render_click()
    refute has_element?(view, "##{@prefix}-plugin-fail")
    save(view, pipeline)
    assert stored_settings(pipeline, tenant) == %{}
  end

  test "a value not of the field's type is kept as typed and refused at the step", %{
    conn: conn,
    tenant: tenant
  } do
    pipeline = create_pipeline(tenant, %{"timeout_ms" => 2000})
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    add_plugin(view, "fail")
    add_field(view, "fail", "status")
    set_value(view, "fail", "status", "lots")
    assert has_element?(view, "##{@prefix}-plugin-fail-status[value='lots']")

    save(view, pipeline)

    assert view |> element("##{@prefix}-errors") |> render() =~ "plugins.fail.status"
    refute Map.has_key?(stored_settings(pipeline, tenant), "plugins")
  end

  test "without the licence feature plugin settings are still set, the proxy keys kept", %{
    conn: conn,
    tenant: tenant
  } do
    pipeline = create_pipeline(tenant, %{"timeout_ms" => 2000})
    Licensing.put_test_override(:features, %{configuration_plugin: false})

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    assert has_element?(view, "##{@prefix}-unlicensed")
    assert has_element?(view, "fieldset##{@prefix}-proxy-settings[disabled]")

    add_plugin(view, "fail")
    add_field(view, "fail", "status")
    set_value(view, "fail", "status", "418")
    save(view, pipeline)

    assert stored_settings(pipeline, tenant) == %{
             "timeout_ms" => 2000,
             "plugins" => %{"fail" => %{"status" => 418}}
           }
  end
end
