defmodule AlterneraProxyWeb.PipelinesLive.NewFromExchangeTest do
  @moduledoc """
  `/pipelines/new/flow?from_exchange=<id>`, in the Parallel layout, opens
  the pipeline editor on the pipeline `PipelineFromExchange.seed/2`
  suggests for that exchange: its name, host pattern, a method and a path
  condition, and no steps. Nothing exists until the operator saves; the
  save creates the pipeline and moves to its flow. An exchange that cannot
  be loaded leaves a notice and a blank form, and a member who may not
  write pipelines is refused as on plain `/pipelines/new/flow`.

  What the seed contains is pinned by `pipeline_from_exchange_test.exs`;
  this pins that the editor shows it and saves it.
  """

  # async: false — the module-level Logger overrides below are process-global.
  use AlterneraProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers
  import ExUnit.CaptureLog

  alias AlterneraProxy.ListFixtures
  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Pipelines.Pipeline

  setup do
    # The test env runs at `level: :none`.
    for module <- [
          AlterneraProxyWeb.PipelineWriteAccess,
          AlterneraProxyWeb.PipelinesLive.Flow,
          AlterneraProxyWeb.Live.Shared.PipelineEditorHost
        ] do
      Logger.put_module_level(module, :warning)
      on_exit(fn -> Logger.delete_module_level(module) end)
    end

    tenant = create_tenant(%{name: "T#{System.unique_integer([:positive])}"})

    exchange =
      ListFixtures.create_http_exchange(tenant, %{
        method: "POST",
        url: "https://Seed.Example.test/orders/7?debug=1"
      })

    {:ok, tenant: tenant, exchange: exchange}
  end

  defp sign_in(conn, tenant, role), do: log_in_user(conn, MaskingFixtures.member(tenant, role))

  defp pipelines(tenant), do: Ash.read!(Pipeline, tenant: tenant.id, authorize?: false)

  defp new_path(exchange_id),
    do:
      "/pipelines/new/flow?" <>
        URI.encode_query(from_exchange: exchange_id, pipeline_layout: "parallel")

  describe "a tenant admin" do
    setup %{conn: conn, tenant: tenant} do
      {:ok, conn: sign_in(conn, tenant, "tenant_admin")}
    end

    test "an exchange a pipeline rewrote seeds the request the client sent", ctx do
      rewritten =
        ListFixtures.create_http_exchange(ctx.tenant, %{
          method: "PUT",
          url: "https://backend.internal.test/v2/orders/7",
          original_request: %{
            "method" => "POST",
            "url" => "https://Seed.Example.test/orders/7?debug=1",
            "headers" => %{}
          }
        })

      {:ok, view, _html} = live(ctx.conn, new_path(rewritten.id))
      render_async(view, 5_000)

      assert has_element?(view, "#pipeline_name[value='POST seed.example.test/orders/7']")
      assert has_element?(view, "#pipeline_host_pattern[value='seed.example.test']")
      assert has_element?(view, "#pipeline-condition-item_1-pattern[value='/orders/7']")
    end

    test "gets the editor seeded from the exchange", ctx do
      {:ok, view, _html} = live(ctx.conn, new_path(ctx.exchange.id))
      render_async(view, 5_000)

      assert has_element?(view, "#pipeline-editor-form")
      assert has_element?(view, "#pipeline_name[value='POST seed.example.test/orders/7']")
      assert has_element?(view, "#pipeline_host_pattern[value='seed.example.test']")

      assert has_element?(view, "#pipeline-condition-item_0[data-condition-type='method']")

      assert has_element?(
               view,
               "#pipeline-condition-item_0 input[name='method_condition_item_0'][value='POST'][checked]"
             )

      assert has_element?(view, "#pipeline-condition-item_1[data-condition-type='path']")
      assert has_element?(view, "#pipeline-condition-item_1-pattern[value='/orders/7']")

      assert has_element?(
               view,
               "#pipeline-condition-item_1-operator option[value='equals'][selected]"
             )

      # No step is seeded: Implementation holds only the Upstream step a new
      # pipeline on the forward proxy starts with (no reverse site here), and
      # the operator adds the ones it should run.
      assert has_element?(view, "#pipeline-step-implementation-0[data-plugin='upstream']")
      refute has_element?(view, "#pipeline-step-implementation-1")
      refute has_element?(view, "#pipeline-step-before-0")
      refute has_element?(view, "#pipeline-step-after-0")

      assert pipelines(ctx.tenant) == []
    end

    test "creates the seeded pipeline on save and moves to its flow", ctx do
      {:ok, view, _html} = live(ctx.conn, new_path(ctx.exchange.id))
      render_async(view, 5_000)

      view |> form("#pipeline-editor-form") |> render_submit()

      assert [pipeline] = pipelines(ctx.tenant)
      assert_redirect(view, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      assert pipeline.name == "POST seed.example.test/orders/7"
      assert pipeline.host_pattern == "seed.example.test"
      assert pipeline.enabled

      assert pipeline.conditions == [
               %{"type" => "method", "value" => "POST"},
               %{"type" => "path", "pattern" => "/orders/7", "operator" => "equals"}
             ]

      # The forward proxy's default Implementation (no reverse site here).
      assert pipeline.before == []
      assert [%{"id" => "upstream", "type" => "upstream"}] = pipeline.implementation
      assert pipeline.after == []
      assert pipeline.on_error == []
    end

    test "gets a notice and a blank form for an exchange that does not exist", ctx do
      log =
        capture_log(fn ->
          {:ok, view, _html} = live(ctx.conn, new_path(Ecto.UUID.generate()))
          render_async(view, 5_000)

          assert has_element?(view, "#pipeline-flow-seed-notice", "Request not found.")
          assert has_element?(view, "#pipeline-editor-form")
          refute has_element?(view, "#pipeline_host_pattern[value='seed.example.test']")
          refute has_element?(view, "#pipeline-condition-item_0")
          # The blank pipeline: an empty Implementation.
          refute has_element?(view, "#pipeline-step-implementation-0")
        end)

      assert log =~ "[PipelineEditorHost] Failed to load exchange"
      assert pipelines(ctx.tenant) == []
    end
  end

  for role <- ["log_viewer", "test_admin"] do
    describe "a #{role}" do
      setup %{conn: conn, tenant: tenant} do
        {:ok, conn: sign_in(conn, tenant, unquote(role))}
      end

      test "is sent back to the list", ctx do
        {result, log} = with_log(fn -> live(ctx.conn, new_path(ctx.exchange.id)) end)

        assert {:error, {:live_redirect, %{to: "/pipelines", flash: flash}}} = result
        assert flash["error"] == "You may not create pipelines in this tenant."
        assert log =~ "may not create pipelines"
        assert pipelines(ctx.tenant) == []
      end
    end
  end
end
