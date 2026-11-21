defmodule AlterneraProxyWeb.PipelinesLive.EditorConfigurationTest do
  @moduledoc """
  The Configuration step's recording and redaction fields
  (`PipelinesLive.Plugins.ConfigurationEditor`): three On/Off selects
  (record exchange, record execution, response decompression) and four
  one-per-line textareas (redacted header and query parameter names,
  request and response body patterns). A select's empty value and a
  cleared textarea leave the key out; textarea lines are stored as a list;
  a pattern that does not compile is refused on save at the step; a stored
  value the parser cannot read gets the step's "unreadable" note; a
  read-only editor refuses changes.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  alias AlterneraProxy.PipelineFactory
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import ExUnit.CaptureLog

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Repo

  import Ecto.Query

  @prefix "pipeline-step-before-0"

  setup %{conn: conn} do
    Licensing.put_test_override(:features, %{configuration_plugin: true})
    on_exit(fn -> Licensing.delete_test_override(:features) end)

    tenant = create_tenant(%{name: "Config Editor Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "config_editor_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    pipeline = create_pipeline(tenant, %{"timeout_ms" => 2000})

    {:ok, conn: conn, user_conn: log_in_user(conn, user), tenant: tenant, pipeline: pipeline}
  end

  defp create_pipeline(tenant, settings) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      PipelineFactory.to_flow(%{
        tenant_id: tenant.id,
        name: "Config Editor Pipeline #{System.unique_integer([:positive])}",
        host_pattern: "config-editor.example.com",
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

  defp change(view, suffix, value) do
    name = "#{@prefix}-#{suffix}"
    view |> element("##{name}") |> render_change(%{"_target" => [name], name => value})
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

  test "the step renders the recording, redaction and Server-Timing fields", %{
    user_conn: conn,
    pipeline: pipeline
  } do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    for suffix <- ~w(record-exchange record-execution response-decompression send-server-timing
                     pipeline-calls-send-traceparent) do
      assert has_element?(view, "select##{@prefix}-#{suffix}[name='#{@prefix}-#{suffix}']")
      assert has_element?(view, "##{@prefix}-#{suffix} option[value='']")
      assert has_element?(view, "##{@prefix}-#{suffix} option[value='true']")
      assert has_element?(view, "##{@prefix}-#{suffix} option[value='false']")
      refute has_element?(view, "##{@prefix}-#{suffix} option[selected]")
    end

    for suffix <-
          ~w(redact-headers redact-query-params redact-request-body redact-response-body) do
      assert has_element?(view, "textarea##{@prefix}-#{suffix}[name='#{@prefix}-#{suffix}']")
    end
  end

  test "Add Server-Timing falls back to the site, not the tenant, and stores its choice", %{
    user_conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    assert view
           |> element("##{@prefix}-send-server-timing option[value='']")
           |> render() =~ "Use Site Default"

    change(view, "send-server-timing", "true")
    save(view, pipeline)

    assert stored_settings(pipeline, tenant)["send_server_timing"] == "true"
  end

  test "the body index selects store always and off; Auto stores nothing", %{
    user_conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    for suffix <- ~w(request-body-index response-body-index) do
      assert view |> element("##{@prefix}-#{suffix} option[value='']") |> render() =~ "Auto"
      assert has_element?(view, "##{@prefix}-#{suffix} option[value='always']")
      assert has_element?(view, "##{@prefix}-#{suffix} option[value='off']")
    end

    change(view, "request-body-index", "always")
    change(view, "response-body-index", "off")
    assert has_element?(view, "##{@prefix}-request-body-index option[value='always'][selected]")
    save(view, pipeline)

    settings = stored_settings(pipeline, tenant)
    assert settings["request_body_index"] == "always"
    assert settings["response_body_index"] == "off"
  end

  test "Off on Record exchange stores \"false\"", %{
    user_conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    change(view, "record-exchange", "false")
    assert has_element?(view, "##{@prefix}-record-exchange option[value='false'][selected]")

    save(view, pipeline)

    settings = stored_settings(pipeline, tenant)
    assert settings["record_exchange"] == "false"
    assert settings["timeout_ms"] == 2000
  end

  test "two lines of request body patterns store a two-element list; clearing removes the key",
       %{user_conn: conn, tenant: tenant, pipeline: pipeline} do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    change(view, "redact-request-body", "  secret=\\w+ \n\n\"token\":\"[^\"]*\"\n")
    save(view, pipeline)

    assert stored_settings(pipeline, tenant)["redact_request_body"] ==
             ["secret=\\w+", "\"token\":\"[^\"]*\""]

    # The save navigates away; reopened, the list is shown one per line.
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    assert view |> element("##{@prefix}-redact-request-body") |> render() =~
             "secret=\\w+\n&quot;token&quot;"

    change(view, "redact-request-body", "  \n")
    save(view, pipeline)

    refute Map.has_key?(stored_settings(pipeline, tenant), "redact_request_body")
  end

  test "a pattern that does not compile is refused on save at the step", %{
    user_conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    change(view, "redact-response-body", "(unclosed")
    capture_log(fn -> save(view, pipeline) end)

    assert view |> element("##{@prefix}-errors") |> render() =~ "redact_response_body"
    refute Map.has_key?(stored_settings(pipeline, tenant), "redact_response_body")
  end

  test "a stored value the parser cannot read gets the unreadable note", %{
    user_conn: conn,
    pipeline: pipeline
  } do
    # Written past the resource, which would refuse it.
    {1, _} =
      from(p in "pipelines", where: p.id == type(^pipeline.id, :binary_id))
      |> Repo.update_all(
        set: [
          before: [
            %{
              "id" => "configuration-1",
              "plugin" => "configuration",
              "settings" => %{"timeout_ms" => 2000, "record_exchange" => "maybe"}
            }
          ],
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        ]
      )

    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    assert view |> element("##{@prefix}-invalid") |> render() =~ "record_exchange"
    refute has_element?(view, "##{@prefix}-record-exchange option[selected]")
  end

  test "a read-only editor refuses changes", %{conn: conn, tenant: tenant, pipeline: pipeline} do
    conn = log_in_user(conn, MaskingFixtures.member(tenant, "log_viewer"))
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    capture_log(fn -> change(view, "record-exchange", "false") end)

    refute has_element?(view, "##{@prefix}-record-exchange option[value='false'][selected]")
    refute Map.has_key?(stored_settings(pipeline, tenant), "record_exchange")
  end
end
