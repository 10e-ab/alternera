defmodule AlterneraWeb.PipelinesLive.FlowStepChangesSettingsTest do
  @moduledoc """
  What each step changed in the flow's Preview (`FlowStepChanges`) where
  the tenant's settings show: a value a step set on a masked header stays
  masked for a viewer, and body steps (body transformations on) give their
  bodies, JSON paths and Script starters. The rest of the step changes are
  in `FlowStepChangesTest`.

  async: false — the LiveView process reads the application-wide settings
  cache, which holds the tenant's masking and body transformations setting.
  """

  use AlterneraWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers
  import Alternera.ListFixtures, only: [create_http_exchange: 2]

  alias Alternera.Editing.Session
  alias Alternera.Editing.Sessions
  alias Alternera.MaskingFixtures
  alias Alternera.Pipelines.Pipeline
  alias Alternera.SettingsCache

  @secret "s3cr3t-value"

  defp rewrite(id, set),
    do: %{
      "id" => id,
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => set}]}
    }

  setup do
    tenant = create_tenant(%{mask_headers: ["x-secret"]})
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Changes #{System.unique_integer([:positive])}",
          host_pattern: "changes-#{tenant.id}.example.com",
          priority: 100,
          before: [
            rewrite("tag", %{"X-Flow" => "tagged"}),
            rewrite("secret", %{"X-Secret" => @secret})
          ],
          implementation: [%{"id" => "upstream", "type" => "upstream"}],
          after: [rewrite("out", %{"X-Out" => "done"})]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    exchange =
      create_http_exchange(tenant, %{
        url: "https://changes-#{tenant.id}.example.com/a",
        status_code: 200,
        response_headers: %{"content-type" => "text/plain"}
      })

    {:ok, tenant: tenant, pipeline: pipeline, exchange: exchange}
  end

  # Configuration previews on the exchange the flow is opened with.
  defp open_preview(conn, user, pipeline, exchange) do
    {:ok, view, _html} =
      live(log_in_user(conn, user), ~p"/pipelines/#{pipeline}/flow?exchange=#{exchange.id}")

    view
  end

  test "a masked value a step set stays masked for a viewer",
       %{conn: conn, tenant: tenant} = ctx do
    {:ok, view, _html} =
      live(
        log_in_user(conn, MaskingFixtures.member(tenant, "log_viewer")),
        ~p"/pipelines/#{ctx.pipeline}/flow?exchange=#{ctx.exchange.id}"
      )

    render_hook(view, "select_node", %{"path" => "before/1"})
    assert has_element?(view, "#pipeline-flow-preview-changes", "X-Secret")
    # What it set on the exchange, in its details and on the canvas. (The
    # step's own settings, which Configuration shows as the editor does,
    # are the pipeline's, not recorded traffic.)
    refute has_element?(view, "#pipeline-flow-preview-changes", @secret)
    refute has_element?(view, "[data-flow-result]", @secret)
    refute has_element?(view, "#pipeline-flow-canvas", @secret)
  end

  test "a body step's details show its body before and after",
       %{conn: conn, tenant: tenant} = ctx do
    script = %{
      "id" => "rename",
      "plugin" => "script",
      "settings" => %{
        "language" => "lua",
        "mode" => "full_body",
        "source" =>
          ~s|local input = json.decode(res.body)\nreturn json.encode(obj("renamed", input.part))|
      }
    }

    ctx.pipeline
    |> Ash.Changeset.for_update(:update, %{after: [script]}, authorize?: false, tenant: tenant.id)
    |> Ash.update!()

    exchange =
      create_http_exchange(tenant, %{
        url: "https://changes-#{tenant.id}.example.com/b",
        status_code: 200,
        response_headers: %{"content-type" => "application/json"},
        response_storage_type: :inline_text,
        response_text_body: ~s({"part":"P-1"}),
        response_body_size: 12
      })

    view =
      open_preview(conn, MaskingFixtures.member(tenant, "tenant_admin"), ctx.pipeline, exchange)

    render_hook(view, "select_node", %{"path" => "after/0"})

    assert has_element?(view, "#pipeline-flow-preview-changes", "Response body")
    assert has_element?(view, "#pipeline-flow-preview-changes", "renamed")
  end

  test "a step's JSON fields offer the exchange body's paths as completions",
       %{conn: conn, tenant: tenant} do
    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Paths #{System.unique_integer([:positive])}",
          host_pattern: "paths-#{tenant.id}.example.com",
          priority: 100,
          implementation: [%{"id" => "upstream", "type" => "upstream"}],
          after: [
            %{
              "id" => "strip",
              "plugin" => "transform",
              "settings" => %{"actions" => [%{"action" => "json_remove", "field" => "items"}]}
            }
          ]
        },
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.create!(tenant: tenant.id)

    exchange =
      create_http_exchange(tenant, %{
        url: "https://paths-#{tenant.id}.example.com/a",
        status_code: 200,
        response_headers: %{"content-type" => "application/json"},
        response_text_body: ~s({"items":[{"id":1}],"total":1}),
        response_content_type: "application/json"
      })

    {:ok, view, _html} =
      live(
        log_in_user(conn, MaskingFixtures.member(tenant, "tenant_admin")),
        ~p"/pipelines/#{pipeline}/flow?exchange=#{exchange.id}"
      )

    render_hook(view, "select_node", %{"path" => "after/0"})
    assert has_element?(view, ~s|input[aria-label="JSON field"][data-suggestions*="$.items"]|)
    assert has_element?(view, ~s|input[aria-label="JSON field"][data-suggestions*="$.total"]|)
  end

  describe "a Script step's starter" do
    setup %{tenant: tenant} = ctx do
      ctx.pipeline
      |> Ash.Changeset.for_update(:update, %{after: []}, authorize?: false, tenant: tenant.id)
      |> Ash.update!()

      exchange =
        create_http_exchange(tenant, %{
          url: "https://changes-#{tenant.id}.example.com/s",
          status_code: 200,
          response_headers: %{"content-type" => "application/json"},
          response_storage_type: :inline_text,
          response_text_body: ~s({"part":"P-1","count":2}),
          response_body_size: 24
        })

      {:ok, script_exchange: exchange, key: Sessions.key(tenant.id, :pipeline, ctx.pipeline.id)}
    end

    defp script_source(key) do
      key
      |> Sessions.lookup()
      |> Session.snapshot()
      |> Map.fetch!(:document)
      |> Map.fetch!("after")
      |> Enum.find(&(&1["plugin"] == "script"))
      |> get_in(["settings", "source"])
    end

    test "one added is given the starter of the body it gets, once the dry run reaches it",
         %{conn: conn, tenant: tenant, key: key} = ctx do
      {:ok, view, _html} =
        live(
          log_in_user(conn, MaskingFixtures.member(tenant, "tenant_admin")),
          ~p"/pipelines/#{ctx.pipeline}/flow?exchange=#{ctx.script_exchange.id}"
        )

      render_hook(view, "flow_add_at", %{"list" => "after", "index" => "0"})
      view |> element("#pipeline-flow-add-script") |> render_click()
      # Twice: a dry run's result starts the work that follows from it, and
      # `render_async/2` waits only for the tasks running when it is called.
      render_async(view)
      render_async(view)

      source = script_source(key)
      assert source =~ "json.decode"
      assert source =~ "part"
    end

    test "Generate from step input builds it again from the dry run's body",
         %{conn: conn, tenant: tenant, key: key} = ctx do
      script = %{
        "id" => "mine",
        "plugin" => "script",
        "settings" => %{"language" => "lua", "mode" => "full_body", "source" => "return res.body"}
      }

      ctx.pipeline
      |> Ash.Changeset.for_update(:update, %{after: [script]},
        authorize?: false,
        tenant: tenant.id
      )
      |> Ash.update!()

      {:ok, view, _html} =
        live(
          log_in_user(conn, MaskingFixtures.member(tenant, "tenant_admin")),
          ~p"/pipelines/#{ctx.pipeline}/flow?exchange=#{ctx.script_exchange.id}"
        )

      render_hook(view, "select_node", %{"path" => "after/0"})
      view |> element("[id$='-generate']") |> render_click()

      assert script_source(key) =~ "count"
    end
  end
end
