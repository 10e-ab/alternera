defmodule AlterneraProxyWeb.PipelinesLive.EditorTest do
  use AlterneraProxyWeb.ConnCase, async: true
  alias AlterneraProxy.PipelineFactory
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Pipeline

  defp request_steps(pipeline), do: Flow.split(pipeline).request

  describe "pipeline editor conditions" do
    setup %{conn: conn} do
      # Create test tenant and user
      tenant = create_tenant()

      user =
        create_user(%{
          email: "test_#{System.unique_integer([:positive])}@example.com",
          password: "Password123!",
          password_confirmation: "Password123!",
          current_tenant_id: tenant.id
        })

      # Create a test pipeline
      pipeline =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            name: "Test Pipeline",
            host_pattern: "*.test.com",
            priority: 50,
            conditions: [
              %{"type" => "path", "pattern" => "/api/*", "operator" => "matches"},
              %{"type" => "method", "value" => "GET"}
            ],
            implementation: [%{"id" => "upstream", "type" => "upstream"}]
          },
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.create!(tenant: tenant.id)

      conn = log_in_user(conn, user)

      {:ok, conn: conn, tenant: tenant, user: user, pipeline: pipeline}
    end

    test "displays existing conditions correctly", %{conn: conn, pipeline: pipeline} do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      html = render(view)

      # Check that conditions are displayed
      assert html =~ "Conditions"
      assert html =~ "/api/*"
      assert html =~ "GET"
    end

    test "conditions persist after save and reload", %{
      conn: conn,
      pipeline: pipeline,
      tenant: tenant
    } do
      # First update the pipeline with new conditions
      pipeline =
        pipeline
        |> Ash.Changeset.for_update(
          :update,
          %{
            conditions: [
              %{"type" => "scheme", "value" => "https"},
              %{"type" => "port", "value" => "443"},
              %{"type" => "headers", "name" => "X-API-Key", "pattern" => "*"}
            ]
          },
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.update!(tenant: tenant.id)

      # Load the editor
      {:ok, view, html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      # Verify all conditions are displayed (port 443 is shown in input value)
      assert html =~ "443"
      # Check that conditions are being rendered
      assert html =~ "Conditions"

      # Save without changes - use form selector with phx-submit="save"
      view
      |> form("form[phx-submit='save']", %{
        "pipeline" => %{
          "name" => pipeline.name,
          "host_pattern" => pipeline.host_pattern,
          "priority" => "50"
        }
      })
      |> render_submit()

      # Verify in database that conditions persisted
      saved_pipeline = Pipeline |> Ash.get!(pipeline.id, authorize?: false, tenant: tenant.id)
      assert length(saved_pipeline.conditions) == 3

      # Check specific conditions were saved
      scheme_condition = Enum.find(saved_pipeline.conditions, fn c -> c["type"] == "scheme" end)
      assert scheme_condition["value"] == "https"

      port_condition = Enum.find(saved_pipeline.conditions, fn c -> c["type"] == "port" end)
      assert port_condition["value"] == "443"

      headers_condition = Enum.find(saved_pipeline.conditions, fn c -> c["type"] == "headers" end)
      assert headers_condition["name"] == "X-API-Key"
    end
  end

  describe "proxy user condition" do
    setup %{conn: conn} do
      tenant = create_tenant()
      user = create_user(%{current_tenant_id: tenant.id})
      alice = create_proxy_user(tenant, %{display_name: "Alice client"})
      bob = create_proxy_user(tenant, %{display_name: "Bob client", active: false})

      pipeline =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            name: "User Pipeline",
            host_pattern: "*.test.com",
            priority: 50,
            implementation: [%{"id" => "upstream", "type" => "upstream"}]
          },
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.create!(tenant: tenant.id)

      {:ok,
       conn: log_in_user(conn, user), tenant: tenant, pipeline: pipeline, alice: alice, bob: bob}
    end

    test "is picked from the tenant's proxy users and saved as the user's id", ctx do
      {:ok, view, _html} =
        live(ctx.conn, "/pipelines/#{ctx.pipeline.id}/flow?pipeline_layout=parallel")

      view
      |> element("select[name='condition_type']")
      |> render_change(%{"condition_type" => "proxy_user"})

      html = render(view)
      assert html =~ "Alice client"
      assert html =~ "Bob client (inactive)"

      [key] =
        Regex.run(~r/name="proxy_user_condition\[([^\]]+)\]"/, html, capture: :all_but_first)

      view
      |> element("select[name='proxy_user_condition[#{key}]']")
      |> render_change(%{"proxy_user_condition" => %{key => ctx.alice.id}})

      view
      |> form("form[phx-submit='save']", %{
        "pipeline" => %{"name" => "User Pipeline", "host_pattern" => "*.test.com"}
      })
      |> render_submit()

      saved = Ash.get!(Pipeline, ctx.pipeline.id, authorize?: false, tenant: ctx.tenant.id)
      assert [%{"type" => "proxy_user", "value" => value}] = saved.conditions
      assert value == ctx.alice.id
    end

    test "cannot be saved without a proxy user", ctx do
      {:ok, view, _html} =
        live(ctx.conn, "/pipelines/#{ctx.pipeline.id}/flow?pipeline_layout=parallel")

      view
      |> element("select[name='condition_type']")
      |> render_change(%{"condition_type" => "proxy_user"})

      html =
        view
        |> form("form[phx-submit='save']", %{
          "pipeline" => %{"name" => "User Pipeline", "host_pattern" => "*.test.com"}
        })
        |> render_submit()

      assert html =~ "id of a proxy user"
      saved = Ash.get!(Pipeline, ctx.pipeline.id, authorize?: false, tenant: ctx.tenant.id)
      assert saved.conditions == []
    end

    test "a stored id no visible proxy user has is shown as unknown", ctx do
      gone = Ecto.UUID.generate()

      ctx.pipeline
      |> Ash.Changeset.for_update(
        :update,
        %{conditions: [%{"type" => "proxy_user", "value" => gone}]},
        authorize?: false,
        tenant: ctx.tenant.id
      )
      |> Ash.update!(tenant: ctx.tenant.id)

      {:ok, _view, html} =
        live(ctx.conn, "/pipelines/#{ctx.pipeline.id}/flow?pipeline_layout=parallel")

      assert html =~ "Unknown proxy user (#{gone})"
    end
  end

  describe "a Configuration step" do
    setup %{conn: conn} do
      tenant = create_tenant()

      user =
        create_user(%{
          email: "overrides_#{System.unique_integer([:positive])}@example.com",
          password: "Password123!",
          password_confirmation: "Password123!",
          current_tenant_id: tenant.id
        })

      # Two 2025-10 spellings, to see them come back in today's vocabulary.
      step = %{
        "plugin" => "configuration",
        "settings" => %{
          "retry_policy" => "safe_methods",
          "timeout_ms" => 2000,
          "protocol_preference" => "http2_only"
        }
      }

      pipeline =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          PipelineFactory.to_flow(%{
            tenant_id: tenant.id,
            name: "Overrides Pipeline",
            host_pattern: "*.test.com",
            priority: 50,
            on_receive: [step]
          }),
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.create!(tenant: tenant.id)

      {:ok, conn: log_in_user(conn, user), tenant: tenant, pipeline: pipeline, step: step}
    end

    test "licensed: the stored overrides are selected and editable", %{
      conn: conn,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      assert has_element?(
               view,
               "#pipeline-step-before-0-retry-policy option[value='safe'][selected]"
             )

      assert has_element?(view, "#pipeline-step-before-0-timeout-ms[value='2000']")

      assert has_element?(
               view,
               "#pipeline-step-before-0-protocol-preference option[value='http2'][selected]"
             )

      refute has_element?(view, "#pipeline-step-before-0-unlicensed")
    end

    test "Use Tenant Default removes the key from the step", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      view
      |> element("#pipeline-step-before-0-retry-policy")
      |> render_change(%{"pipeline-step-before-0-retry-policy" => ""})

      view
      |> form("form[phx-submit='save']", %{
        "pipeline" => %{
          "name" => pipeline.name,
          "host_pattern" => pipeline.host_pattern,
          "priority" => "50"
        }
      })
      |> render_submit()

      saved = Ash.get!(Pipeline, pipeline.id, authorize?: false, tenant: tenant.id)

      assert [%{"plugin" => "configuration", "settings" => settings}] = request_steps(saved)
      refute Map.has_key?(settings, "retry_policy")
      assert settings["timeout_ms"] == 2000
    end

    test "a spool threshold is saved as a number, and clearing it removes the key", %{
      conn: conn,
      tenant: tenant,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      name = "pipeline-step-before-0-spool-threshold-bytes"
      assert has_element?(view, "##{name}[min='65536'][value='']")

      save = fn view ->
        view
        |> form("form[phx-submit='save']", %{
          "pipeline" => %{
            "name" => pipeline.name,
            "host_pattern" => pipeline.host_pattern,
            "priority" => "50"
          }
        })
        |> render_submit()

        assert [%{"plugin" => "configuration", "settings" => settings}] =
                 request_steps(
                   Ash.get!(Pipeline, pipeline.id, authorize?: false, tenant: tenant.id)
                 )

        settings
      end

      view
      |> element("##{name}")
      |> render_change(%{"_target" => [name], name => "262144"})

      settings = save.(view)
      assert settings["spool_threshold_bytes"] == 262_144
      assert settings["timeout_ms"] == 2000

      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")
      assert has_element?(view, "##{name}[value='262144']")

      view
      |> element("##{name}")
      |> render_change(%{"_target" => [name], name => ""})

      settings = save.(view)
      refute Map.has_key?(settings, "spool_threshold_bytes")
      assert settings["timeout_ms"] == 2000
    end

    test "unlicensed: the proxy keys are read-only under a licence note and a save keeps the step",
         %{conn: conn, tenant: tenant, pipeline: pipeline, step: step} do
      Licensing.put_test_override(:features, %{configuration_plugin: false})

      try do
        {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

        assert has_element?(view, "#pipeline-step-before-0-unlicensed")
        assert has_element?(view, "fieldset#pipeline-step-before-0-proxy-settings[disabled]")

        assert has_element?(
                 view,
                 "#pipeline-step-before-0-retry-policy option[value='safe'][selected]"
               )

        assert has_element?(view, "#pipeline-step-before-0-plugin-add")

        view
        |> form("form[phx-submit='save']", %{
          "pipeline" => %{
            "name" => pipeline.name,
            "host_pattern" => pipeline.host_pattern,
            "priority" => "50"
          }
        })
        |> render_submit()

        saved = Ash.get!(Pipeline, pipeline.id, authorize?: false, tenant: tenant.id)
        assert request_steps(saved) == [Map.put(step, "id", "configuration-1")]
      after
        Licensing.delete_test_override(:features)
      end
    end
  end

  describe "a Transform step" do
    setup %{conn: conn} do
      tenant = create_tenant()

      user =
        create_user(%{
          email: "body_#{System.unique_integer([:positive])}@example.com",
          password: "Password123!",
          password_confirmation: "Password123!",
          current_tenant_id: tenant.id
        })

      pipeline =
        Pipeline
        |> Ash.Changeset.for_create(
          :create,
          PipelineFactory.to_flow(%{
            tenant_id: tenant.id,
            name: "Legacy Pipeline",
            host_pattern: "*.test.com",
            priority: 50,
            on_receive: [%{"plugin" => "rewrite", "settings" => %{}}],
            on_send: [%{"plugin" => "transform", "settings" => %{}}]
          }),
          authorize?: false,
          tenant: tenant.id
        )
        |> Ash.create!(tenant: tenant.id)

      {:ok, conn: log_in_user(conn, user), tenant: tenant, pipeline: pipeline}
    end

    # `EditorBodyTransformationsTest` covers the body rows themselves.
    test "the Transform picker offers body actions, the Rewrite picker head rewrites", %{
      conn: conn,
      pipeline: pipeline
    } do
      {:ok, view, _html} = live(conn, "/pipelines/#{pipeline.id}/flow?pipeline_layout=parallel")

      refute has_element?(view, "#pipeline-step-before-0-add-request option[value='body']")
      assert has_element?(view, "#pipeline-step-before-0-add-request option[value='headers']")
      # The Rewrite in Before, the Transform in After.
      assert has_element?(view, "#pipeline-step-after-0-add-response option[value='append']")
      refute has_element?(view, "#pipeline-step-after-0-add-response option[value='headers']")
    end
  end
end
