defmodule AlterneraProxyWeb.PipelinesLive.EditorRewriteSetHeadersTest do
  @moduledoc """
  A Rewrite headers row's `set` list in the pipeline editor (add the
  header, or replace one of the same name; `Plugins.Rewrite`): a stored
  `set` entry, as the API writes one, is shown as an input row, can be
  changed and added to, and saves; the other lists keep their own rows.
  Query rows have no `set` list.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Pipelines.Pipeline

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Set Headers Tenant #{System.unique_integer([:positive])}"})

    user =
      create_user(%{
        email: "set_headers_#{System.unique_integer([:positive])}@example.com",
        password: "Password123!",
        password_confirmation: "Password123!",
        current_tenant_id: tenant.id
      })

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Set Headers #{System.unique_integer([:positive])}",
          host_pattern: "set.example.com",
          priority: 50,
          before: [
            %{
              "id" => "api-key",
              "plugin" => "rewrite",
              "settings" => %{
                "rewrites" => [
                  %{"type" => "query", "remove" => ["key"]},
                  %{"type" => "headers", "set" => %{"X-Api-Key" => "{{secret.API_KEY}}"}}
                ]
              }
            }
          ],
          implementation: [%{"id" => "upstream", "type" => "upstream"}]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    {:ok, conn: log_in_user(conn, user), tenant: tenant, pipeline: pipeline}
  end

  @row "pipeline-step-before-0-request-1"

  defp type_into(view, name, value) do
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

  defp stored_rewrites(pipeline, tenant) do
    [%{"settings" => %{"rewrites" => rewrites}}] =
      Ash.get!(Pipeline, pipeline.id, authorize?: false, tenant: tenant.id).before

    rewrites
  end

  test "a stored set header is shown, can be changed and added to, and saves", %{
    conn: conn,
    tenant: tenant,
    pipeline: pipeline
  } do
    {:ok, view, html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    assert html =~ "Set headers (adds the header, or replaces one of the same name)"
    assert has_element?(view, "##{@row}-set-0-name[value='X-Api-Key']")
    assert has_element?(view, "##{@row}-set-0-value[value='{{secret.API_KEY}}']")

    type_into(view, "#{@row}-set-0-value", "{{secret.OTHER_KEY}}")
    view |> element("##{@row}-set-new") |> render_click()
    type_into(view, "#{@row}-set-1-name", "X-Client")
    type_into(view, "#{@row}-set-1-value", "proxy")

    save(view, pipeline)

    assert [
             %{"type" => "query", "remove" => ["key"]},
             %{"type" => "headers", "set" => set}
           ] = stored_rewrites(pipeline, tenant)

    assert set == %{"X-Api-Key" => "{{secret.OTHER_KEY}}", "X-Client" => "proxy"}
  end

  test "a query row has no set list", %{conn: conn, pipeline: pipeline} do
    {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

    refute has_element?(view, "#pipeline-step-before-0-request-0-set-new")
    assert has_element?(view, "#pipeline-step-before-0-request-0-add-new")
  end
end
