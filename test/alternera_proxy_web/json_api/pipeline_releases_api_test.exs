defmodule AlterneraProxyWeb.JsonApi.PipelineReleasesApiTest do
  @moduledoc """
  Pipeline releases on the JSON:API and as MCP tools (`Pipelines.ReleaseApi`):
  the same answers, the Releases tab's roles, and a preview token shown once.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Assistant.ToolScope
  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.Mcp.PipelinesTools
  alias AlterneraProxy.Pipelines.ApiDefinition
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.PipelineRelease
  alias AlterneraProxy.Pipelines.Releases
  alias AlterneraProxy.SettingsCache

  setup do
    {:ok, _pid} = SettingsCache.start_test_instance(self())
    tenant = create_tenant()
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    admin = MaskingFixtures.member(tenant, "tenant_admin")

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "Released",
        host_pattern: "api.example",
        priority: 100,
        implementation: [%{"id" => "up", "type" => "upstream"}]
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    {:ok, tenant} = Releases.turn_on(tenant, admin)
    %{tenant: tenant, admin: admin, pipeline: pipeline}
  end

  defp key_conn(conn, tenant, role) do
    user = create_user()
    create_membership(user, tenant, to_string(role))

    {:ok, api_key} =
      AlterneraProxy.Accounts.ApiKey
      |> Ash.Changeset.for_create(
        :create,
        %{
          user_id: user.id,
          name: "Key #{System.unique_integer([:positive])}",
          role: role,
          expires_at: DateTime.add(DateTime.utc_now(), 365, :day)
        },
        authorize?: false
      )
      |> Ash.create()

    conn
    |> put_req_header("authorization", "Bearer #{api_key.__metadata__[:plaintext_api_key]}")
    |> put_req_header("content-type", "application/vnd.api+json")
  end

  # A step naming an API definition without a version reads its draft,
  # which a release refuses while released definitions are required
  # (`ApiDefinitions.DraftLinks`).
  defp draft_linked_pipeline!(ctx) do
    {:ok, _definition} =
      ApiDefinition.create(
        %{
          tenant_id: ctx.tenant.id,
          name: "Shop",
          namespace: "shop",
          hosts: ["releases-api.example.com"],
          base_path: "/v1",
          document: %{
            "openapi" => "3.1.0",
            "info" => %{"title" => "Shop", "version" => "1"},
            "paths" => %{}
          }
        },
        actor: ctx.admin,
        tenant: ctx.tenant.id
      )

    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: ctx.tenant.id,
        name: "Draft linked",
        host_pattern: "releases-api.example.com",
        priority: 50,
        before: [
          %{
            "id" => "check",
            "plugin" => "validate_api",
            "settings" => %{"api_definition" => "Shop"}
          }
        ],
        implementation: [%{"id" => "upstream", "type" => "upstream"}]
      },
      tenant: ctx.tenant.id,
      actor: ctx.admin
    )
    |> Ash.create!(tenant: ctx.tenant.id)
  end

  defp base(ctx), do: "/api/tenants/#{ctx.tenant.id}/pipeline-releases"
  defp body(data), do: Jason.encode!(%{data: data})

  defp run(action, args, ctx, role \\ :tenant_admin) do
    actor = member_with_key(ctx.tenant, role)

    PipelinesTools
    |> Ash.ActionInput.for_action(action, args, actor: actor, tenant: ctx.tenant.id)
    |> Ash.run_action()
  end

  describe "the JSON:API" do
    test "lists, makes, exports, activates and deletes", ctx do
      admin = fn -> key_conn(build_conn(), ctx.tenant, :tenant_admin) end

      made =
        admin.()
        |> post(base(ctx), body(%{name: "Ready", pipeline_ids: [ctx.pipeline.id]}))
        |> json_response(201)

      assert %{"state" => "ready", "number" => 2, "name" => "Ready"} = made
      refute Map.has_key?(made, "pinned_tests")

      assert %{"releases" => [%{"id" => id}, %{"state" => "active"}], "count" => 2} =
               admin.() |> get(base(ctx)) |> json_response(200)

      assert %{"state" => "ready"} = admin.() |> get("#{base(ctx)}/#{id}") |> json_response(200)

      assert %{"yaml" => yaml} =
               admin.() |> get("#{base(ctx)}/#{id}/export") |> json_response(200)

      assert yaml =~ "resource_type: pipeline_release"

      assert %{"state" => "active"} =
               admin.() |> post("#{base(ctx)}/#{id}/activate", body(%{})) |> json_response(201)

      other =
        admin.() |> post(base(ctx), body(%{name: "Other"})) |> json_response(201)

      assert %{"deleted" => true} =
               admin.() |> delete("#{base(ctx)}/#{other["id"]}") |> json_response(200)
    end

    test "the active release is the one activated last, not the highest number", ctx do
      admin = fn -> key_conn(build_conn(), ctx.tenant, :tenant_admin) end

      older = admin.() |> post(base(ctx), body(%{name: "Older"})) |> json_response(201)
      newer = admin.() |> post(base(ctx), body(%{name: "Newer"})) |> json_response(201)

      admin.() |> post("#{base(ctx)}/#{newer["id"]}/activate", body(%{})) |> json_response(201)
      admin.() |> post("#{base(ctx)}/#{older["id"]}/activate", body(%{})) |> json_response(201)

      %{"releases" => releases} = admin.() |> get(base(ctx)) |> json_response(200)
      states = Map.new(releases, &{&1["name"], &1["state"]})
      assert %{"Older" => "active", "Newer" => "earlier"} = states

      assert %{"release" => %{"name" => "Older"}} =
               admin.()
               |> post("#{base(ctx)}/control", body(%{release_control: true}))
               |> json_response(201)
    end

    test "an activated release is not deleted", ctx do
      {:ok, ready} = Releases.create(ctx.tenant.id, ctx.admin)
      {:ok, _active} = Releases.activate(ctx.tenant, ready.id, ctx.admin)

      conn =
        ctx.conn |> key_conn(ctx.tenant, :tenant_admin) |> delete("#{base(ctx)}/#{ready.id}")

      assert conn.status in 400..499
      assert {:ok, _kept} = Releases.get(ctx.tenant.id, ready.id, ctx.admin)
    end

    test "a member reads; only a tenant admin writes", ctx do
      assert %{"count" => 1} =
               ctx.conn
               |> key_conn(ctx.tenant, :log_viewer)
               |> get(base(ctx))
               |> json_response(200)

      for role <- [:log_viewer, :test_admin] do
        conn =
          build_conn() |> key_conn(ctx.tenant, role) |> post(base(ctx), body(%{name: "No"}))

        assert conn.status == 403
      end

      conn =
        build_conn()
        |> key_conn(ctx.tenant, :test_admin)
        |> post("#{base(ctx)}/preview-token", body(%{}))

      assert conn.status == 403
    end

    test "release control and the released-definitions rule are switched", ctx do
      admin = fn -> key_conn(build_conn(), ctx.tenant, :tenant_admin) end
      control = fn args -> admin.() |> post("#{base(ctx)}/control", body(args)) end

      assert %{"release_control" => false, "release" => nil} =
               control.(%{release_control: false}) |> json_response(201)

      # Turned on again, it releases what is served: the release is active.
      assert %{
               "release_control" => true,
               "require_released_apis" => true,
               "release" => %{"state" => "active", "name" => "Release control turned on"}
             } =
               control.(%{release_control: true, require_released_apis: true})
               |> json_response(201)

      # Leaving one out keeps it; what is already so changes nothing.
      assert %{"release_control" => true, "require_released_apis" => false} =
               control.(%{require_released_apis: false}) |> json_response(201)

      assert %{"release_control" => true, "require_released_apis" => false} =
               control.(%{release_control: true}) |> json_response(201)

      assert {:ok, %{release_control: true, release_requires_released_apis: false}} =
               Ash.get(AlterneraProxy.Accounts.Tenant, ctx.tenant.id, authorize?: false)

      conn =
        build_conn()
        |> key_conn(ctx.tenant, :test_admin)
        |> post("#{base(ctx)}/control", body(%{release_control: false}))

      assert conn.status == 403
    end

    test "a requirement turned off goes before release control is turned on", ctx do
      control = fn args ->
        build_conn()
        |> key_conn(ctx.tenant, :tenant_admin)
        |> post("#{base(ctx)}/control", body(args))
      end

      assert %{"release_control" => false} =
               control.(%{release_control: false}) |> json_response(201)

      {:ok, tenant} = Releases.require_released_apis(ctx.tenant, true, ctx.admin)
      draft_linked_pipeline!(%{ctx | tenant: tenant})

      # Still required, the release that turning it on makes is refused.
      conn = control.(%{release_control: true})
      assert %{"errors" => [error]} = json_response(conn, 400)
      assert error["detail"] =~ "api_definition Shop has no version"

      assert {:ok, %{release_control: false}} =
               Ash.get(AlterneraProxy.Accounts.Tenant, ctx.tenant.id, authorize?: false)

      # Asked for in one call, the requirement goes first and it is let in.
      assert %{
               "release_control" => true,
               "require_released_apis" => false,
               "release" => %{"state" => "active"}
             } =
               control.(%{release_control: true, require_released_apis: false})
               |> json_response(201)
    end

    test "a member of another tenant sees nothing", ctx do
      stranger = create_tenant()
      conn = ctx.conn |> key_conn(stranger, :tenant_admin) |> get(base(ctx))
      assert conn.status in [403, 404]
    end

    test "a token is shown once, opens a preview, and is revoked", ctx do
      admin = fn -> key_conn(build_conn(), ctx.tenant, :tenant_admin) end

      assert %{"token" => token, "header" => header} =
               admin.()
               |> post("#{base(ctx)}/preview-token", body(%{hours: 1}))
               |> json_response(201)

      request = %{headers: %{header => token}, query_string: nil}
      assert {:candidate, _request} = Releases.preview(request, ctx.tenant.id)

      assert %{"revoked" => true} =
               admin.() |> delete("#{base(ctx)}/preview-token") |> json_response(200)

      assert {:live, _request} = Releases.preview(request, ctx.tenant.id)
    end

    test "activating and a token need release control", ctx do
      {:ok, ready} = Releases.create(ctx.tenant.id, ctx.admin)
      {:ok, _tenant} = Releases.turn_off(ctx.tenant, ctx.admin)

      for {path, _note} <- [{"#{ready.id}/activate", :a}, {"preview-token", :b}] do
        conn =
          build_conn()
          |> key_conn(ctx.tenant, :tenant_admin)
          |> post("#{base(ctx)}/#{path}", body(%{}))

        assert conn.status in 400..499
      end

      assert {:ok, %{activated_at: nil}} = Releases.get(ctx.tenant.id, ready.id, ctx.admin)
    end
  end

  describe "the MCP tools" do
    test "are registered, and answer as the routes do", ctx do
      tools = AlterneraProxy.Mcp |> AshAi.Info.tools() |> Enum.map(& &1.name)

      for tool <- ~w(list_pipeline_releases create_pipeline_release activate_pipeline_release
                     discard_pipeline_release export_pipeline_release
                     new_release_preview_token revoke_release_preview_token
                     set_pipeline_release_control)a do
        assert tool in tools
      end

      assert {:ok, %{count: 1}} = run(:list_pipeline_releases, %{}, ctx, :log_viewer)
      assert {:ok, ready} = run(:create_pipeline_release, %{name: "Tool"}, ctx)
      assert ready.state == "ready"

      assert {:ok, %{yaml: yaml}} =
               run(:export_pipeline_release, %{id: ready.id}, ctx, :log_viewer)

      assert yaml =~ "Released"

      assert {:ok, %{state: "active"}} = run(:activate_pipeline_release, %{id: ready.id}, ctx)
      assert {:ok, %{token: _shown}} = run(:new_release_preview_token, %{}, ctx)
      assert {:ok, %{revoked: true}} = run(:revoke_release_preview_token, %{}, ctx)

      assert {:ok, %{release_control: true, require_released_apis: true}} =
               run(:set_pipeline_release_control, %{require_released_apis: true}, ctx)
    end

    test "a write needs a tenant admin", ctx do
      assert {:error, _forbidden} = run(:create_pipeline_release, %{}, ctx, :test_admin)
      assert {:error, _forbidden} = run(:new_release_preview_token, %{}, ctx, :log_viewer)

      assert {:error, _forbidden} =
               run(:set_pipeline_release_control, %{release_control: false}, ctx, :test_admin)
    end

    test "the assistant never gets the token", _ctx do
      assert :new_release_preview_token in ToolScope.never_for_assistant()
    end

    test "a discard removes a ready release", ctx do
      {:ok, ready} = Releases.create(ctx.tenant.id, ctx.admin)
      assert {:ok, %{deleted: true}} = run(:discard_pipeline_release, %{id: ready.id}, ctx)

      refute ready.id in Enum.map(
               Ash.read!(PipelineRelease, tenant: ctx.tenant.id, authorize?: false),
               & &1.id
             )
    end
  end
end
