defmodule AlterneraProxyWeb.PipelinesLive.PreviewContextTest do
  @moduledoc """
  The preview's Context group (spec 063, T048): it starts from the names
  the wrappers around the pipeline declare, a row each, and a value typed
  there reaches the run as `inputs.context` (`${context.<name>}`); an
  empty value passes nothing, a row can be added and removed, and a
  pipeline nothing gives context to has no group.
  """

  # async: false — the editor reads the body transformations setting from
  # the application-wide settings cache.
  use AlterneraProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Proxy.HttpExchange

  setup %{conn: conn} do
    tenant = create_tenant(%{name: "Preview Context #{System.unique_integer([:positive])}"})

    exchange =
      HttpExchange
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        method: "GET",
        url: "https://ctx.example.test/a",
        status_code: 200,
        request_headers: %{"accept" => "text/plain"},
        response_headers: %{"content-type" => "text/plain"},
        response_text_body: "upstream",
        response_content_type: "text/plain",
        client_ip: "127.0.0.1",
        requested_at: DateTime.utc_now()
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    conn = log_in_user(conn, MaskingFixtures.member(tenant, :tenant_admin))
    {:ok, conn: conn, tenant: tenant, exchange: exchange}
  end

  defp create_pipeline(ctx, attrs) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: ctx.tenant.id,
          name: "Ctx #{System.unique_integer([:positive])}",
          host_pattern: "ctx.example.test",
          priority: 50,
          enabled: true,
          conditions: [],
          before: [],
          implementation: [],
          after: [],
          on_error: [],
          source_exchange_id: ctx.exchange.id
        },
        attrs
      ),
      authorize?: false,
      tenant: ctx.tenant.id
    )
    |> Ash.create!(tenant: ctx.tenant.id)
  end

  defp owner(ctx),
    do:
      create_pipeline(ctx, %{
        priority: 10,
        source_exchange_id: nil,
        context: [%{"name" => "request_id", "type" => "text"}],
        implementation: [%{"id" => "next", "type" => "continue"}]
      })

  defp endpoint(ctx),
    do:
      create_pipeline(ctx, %{
        implementation: [
          %{
            "id" => "answer",
            "plugin" => "respond",
            "settings" => %{"status" => 200, "body" => "id=${context.request_id}!"}
          }
        ]
      })

  defp open(ctx, pipeline) do
    {:ok, view, _html} = live(ctx.conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
    view
  end

  defp change(view, inputs) do
    view
    |> form("#pipeline-preview-inputs-form", %{"inputs" => inputs})
    |> render_change()
  end

  test "the group starts from the wrappers' names, and a typed value reaches the run", ctx do
    owner(ctx)
    view = open(ctx, endpoint(ctx))

    assert has_element?(view, "#pipeline-preview-context")
    assert has_element?(view, "#pipeline-preview-context-0-name[value='request_id']")
    assert has_element?(view, "#pipeline-preview-context-0-value[value='']")
    # Empty: nothing passed.
    assert has_element?(view, "#pipeline-preview", "id=!")

    change(view, %{"context" => %{"0" => %{"name" => "request_id", "value" => "abc-1"}}})

    assert has_element?(view, "#pipeline-preview-context-0-value[value='abc-1']")
    assert has_element?(view, "#pipeline-preview", "id=abc-1!")

    view |> element("#pipeline-preview-inputs-reset") |> render_click()
    assert has_element?(view, "#pipeline-preview-context-0-value[value='']")
    assert has_element?(view, "#pipeline-preview", "id=!")
  end

  test "a row can be added and removed", ctx do
    owner(ctx)
    view = open(ctx, endpoint(ctx))

    view |> element("#pipeline-preview-context-add") |> render_click()
    assert has_element?(view, "#pipeline-preview-context-1-name[value='']")

    view |> element("#pipeline-preview-context-0-remove") |> render_click()
    refute has_element?(view, "#pipeline-preview-context-1-name")
    assert has_element?(view, "#pipeline-preview-context-0-name[value='']")

    change(view, %{"context" => %{"0" => %{"name" => "request_id", "value" => "typed"}}})
    assert has_element?(view, "#pipeline-preview", "id=typed!")
  end

  test "the owner's own names are not offered, and a pipeline given none has no group", ctx do
    view =
      open(
        ctx,
        create_pipeline(ctx, %{
          implementation: [
            %{
              "id" => "answer",
              "plugin" => "respond",
              "settings" => %{"status" => 200, "body" => "plain"}
            }
          ]
        })
      )

    assert has_element?(view, "#pipeline-preview", "plain")
    refute has_element?(view, "#pipeline-preview-context")

    owner =
      create_pipeline(ctx, %{
        context: [%{"name" => "own", "type" => "text"}],
        implementation: [%{"id" => "next", "type" => "continue"}]
      })

    refute has_element?(open(ctx, owner), "#pipeline-preview-context")
  end
end
