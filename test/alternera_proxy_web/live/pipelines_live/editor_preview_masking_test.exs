defmodule AlterneraProxyWeb.PipelinesLive.EditorPreviewMaskingTest do
  @moduledoc """
  The editor's preview and its value hints go through the shared masking
  code (`DataMasker.shown_*`): a masked header, query param and JSON body
  field are masked before and after, a value a step writes under a masked
  name too, and a masked value a step replaced still reads as changed. A
  viewer `MaskingAccess` lets see unmasked values sees them in clear, as on
  the tests pages (`MaskingAccess.scope/2`).
  """

  # async: false — the LiveView process reads the application-wide settings
  # cache, so the tenant's mask lists have to be in the global one.
  use AlterneraProxyWeb.ConnCase, async: false
  alias AlterneraProxy.PipelineFactory

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.DataMasker
  alias AlterneraProxy.MaskingAccess
  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Proxy.HttpExchange

  @mask DataMasker.mask_value()
  @recorded ~w(recorded-secret client-tok pw-recorded)
  @written ~w(step-secret step-written-key step-tok pw-step)

  setup do
    tenant =
      create_tenant(%{
        name: "T#{System.unique_integer([:positive])}",
        mask_headers: ["client-secret", "x-api-key"],
        mask_query_params: ["token"],
        mask_body_patterns: [~S("password"\s*:\s*"[^"]*")],
        allow_filter_on_masked_data: false
      })

    exchange =
      HttpExchange
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        method: "POST",
        url: "https://preview-mask.example.test/orders?page=2&token=client-tok",
        query_params: %{"page" => "2", "token" => "client-tok"},
        status_code: 200,
        request_headers: %{
          "content-type" => "application/json",
          "client-secret" => "recorded-secret"
        },
        response_headers: %{"content-type" => "application/json"},
        request_text_body: ~s({"password":"pw-recorded","qty":1}),
        request_content_type: "application/json",
        response_text_body: ~s({"ok":true}),
        response_content_type: "application/json",
        client_ip: "127.0.0.1",
        requested_at: DateTime.utc_now()
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        PipelineFactory.to_flow(%{
          tenant_id: tenant.id,
          name: "Preview masking #{System.unique_integer([:positive])}",
          host_pattern: "preview-mask.example.test",
          priority: 100,
          enabled: true,
          source_exchange_id: exchange.id,
          conditions: [],
          on_receive: [
            %{
              "plugin" => "rewrite",
              "settings" => %{
                "rewrites" => [
                  # An empty value: the editor offers the recorded one as
                  # its placeholder (`NameHints`).
                  %{"type" => "headers", "modify" => %{"client-secret" => ""}},
                  %{
                    "type" => "headers",
                    "set" => %{
                      "client-secret" => "step-secret",
                      "X-Api-Key" => "step-written-key"
                    }
                  },
                  %{"type" => "query", "add" => %{"token" => "step-tok"}}
                ]
              }
            },
            %{
              "plugin" => "transform",
              "settings" => %{
                "actions" => [
                  %{"action" => "json_set", "field" => "password", "value" => "pw-step"}
                ]
              }
            }
          ]
        }),
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    # The settings cache entry is what the preview reads; write it last.
    update_tenant_and_sync(tenant, %{body_transformations_enabled: true})

    {:ok, tenant: tenant, pipeline: pipeline}
  end

  defp open(conn, tenant, role, pipeline) do
    user = MaskingFixtures.member(tenant, role)
    {:ok, view, _html} = live(log_in_user(conn, user), "/pipelines/#{pipeline.id}/edit")
    {user, view}
  end

  describe "a viewer who may not see unmasked values" do
    test "sees the preview masked, before and after, with the changes kept", ctx do
      {user, view} = open(ctx.conn, ctx.tenant, "log_viewer", ctx.pipeline)
      refute MaskingAccess.unmasked?(user, ctx.tenant.id)

      preview = render(element(view, "#pipeline-preview"))

      for secret <- @recorded ++ @written do
        refute preview =~ secret, "#{secret} is shown in the preview"
      end

      # The header a step replaced reads as the mask token on both sides,
      # and as changed; the one it wrote under a masked name is masked.
      assert has_element?(
               view,
               "#pipeline-preview-request-headers [data-header='client-secret'][data-status='changed']",
               @mask
             )

      assert has_element?(
               view,
               "#pipeline-preview-request-headers [data-header='X-Api-Key'][data-status='added']",
               @mask
             )

      # The copy button copies the rows that carry data-kv-key/data-kv-value,
      # as shown: masked, the value after the change only.
      assert has_element?(view, "#pipeline-preview-request-headers[data-kv-list]")
      assert has_element?(view, "#copy-all-pipeline-preview-request-headers[data-copy-kv]")

      copied =
        view
        |> render()
        |> LazyHTML.from_document()
        |> LazyHTML.query("#pipeline-preview-request-headers [data-kv-value]")
        |> Enum.map(&LazyHTML.text/1)

      assert @mask in copied
      for secret <- @recorded ++ @written, value <- copied, do: refute(value =~ secret)

      # The struck-through value before the change is not a copied row.
      refute has_element?(
               view,
               "#pipeline-preview-request-headers [data-header='client-secret'] .line-through[data-kv-value]"
             )

      # The URL changed only in a masked query value: shown masked, as changed.
      assert has_element?(view, "#pipeline-preview-request-url[data-changed='true']")
      assert has_element?(view, "#pipeline-preview-request-url", "token=#{@mask}")

      # The body changed only in masked text.
      assert has_element?(view, "#pipeline-preview-body-request[data-changed='true']")
      refute has_element?(view, "#pipeline-preview-body-request-unchanged")
    end

    test "is offered the recorded values masked as hints", ctx do
      {_user, view} = open(ctx.conn, ctx.tenant, "log_viewer", ctx.pipeline)

      assert has_element?(
               view,
               "#pipeline-step-before-0-request-0-modify-0-value[placeholder='#{@mask}']"
             )

      page = render(view)

      for secret <- @recorded do
        refute page =~ secret, "#{secret} is on the page"
      end
    end
  end

  describe "a viewer who may see unmasked values" do
    test "sees the values the pipeline ran on", ctx do
      {user, view} = open(ctx.conn, ctx.tenant, "tenant_admin", ctx.pipeline)
      assert MaskingAccess.unmasked?(user, ctx.tenant.id)

      assert has_element?(
               view,
               "#pipeline-preview-request-headers [data-header='client-secret'][data-status='changed']",
               "step-secret"
             )

      # The value before is struck through; the value after is the copied one.
      assert has_element?(
               view,
               "#pipeline-preview-request-headers [data-header='client-secret'] .line-through",
               "recorded-secret"
             )

      assert has_element?(
               view,
               "#pipeline-preview-request-headers [data-header='client-secret'] [data-kv-value]",
               "step-secret"
             )

      assert has_element?(view, "#pipeline-preview-request-url", "token=client-tok")
      assert has_element?(view, "#pipeline-preview-request-url", "token=step-tok")

      assert has_element?(
               view,
               "#pipeline-step-before-0-request-0-modify-0-value[placeholder='recorded-secret']"
             )
    end
  end
end
