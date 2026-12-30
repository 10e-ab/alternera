defmodule AlterneraWeb.JsonApi.PipelineReleasesApiTest do
  @moduledoc """
  Pipeline releases on the JSON:API and as MCP tools (`Pipelines.ReleaseApi`):
  the same answers and the Releases tab's roles.
  """
  use AlterneraWeb.ConnCase, async: true

  import Alternera.TestHelpers

  alias Alternera.MaskingFixtures
  alias Alternera.Mcp.PipelinesTools
  alias Alternera.Pipelines.ApiDefinition
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.PipelineRelease
  alias Alternera.Pipelines.Releases
  alias Alternera.SettingsCache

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
      Alternera.Accounts.ApiKey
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

  # A step naming an API definition that has no Active version, which a
  # release refuses (`ApiDefinitions.DraftLinks`).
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

      assert %{"files" => files} =
               admin.()
               |> get("#{base(ctx)}/#{id}/export?layout=directory")
               |> json_response(200)

      assert %{"path" => "release.yaml", "encoding" => "utf8", "content" => header} =
               List.last(files)

      assert header =~ "resource_type: pipeline_release"
      assert Enum.any?(files, &String.starts_with?(&1["path"], "pipelines/"))

      assert %{"state" => "active"} =
               admin.() |> post("#{base(ctx)}/#{id}/activate", body(%{})) |> json_response(201)

      other =
        admin.() |> post(base(ctx), body(%{name: "Other"})) |> json_response(201)

      assert %{"deleted" => true} =
               admin.() |> delete("#{base(ctx)}/#{other["id"]}") |> json_response(200)
    end

    test "promotes, lists what each environment runs and rolls back", ctx do
      admin = fn -> key_conn(build_conn(), ctx.tenant, :tenant_admin) end

      made =
        admin.()
        |> post(base(ctx), body(%{name: "Next", pipeline_ids: [ctx.pipeline.id]}))
        |> json_response(201)

      # Without the environments licence the default one is the only one.
      assert %{"state" => "active", "environment" => %{"id" => nil, "name" => "Live"}} =
               admin.()
               |> post("#{base(ctx)}/#{made["id"]}/promote", body(%{}))
               |> json_response(201)

      assert %{
               "environments" => [
                 %{"name" => "Saved", "source" => "saves"},
                 %{"id" => nil, "name" => "Live", "release" => release}
               ]
             } =
               admin.() |> get("#{base(ctx)}/environments") |> json_response(200)

      assert release["id"] == made["id"]

      assert %{"errors" => [_ | _]} =
               admin.()
               |> post("#{base(ctx)}/#{made["id"]}/promote", body(%{}))
               |> json_response(400)

      [%{"id" => first} | _] =
        admin.()
        |> get(base(ctx))
        |> json_response(200)
        |> Map.fetch!("releases")
        |> Enum.reverse()

      assert %{"state" => "active"} =
               admin.()
               |> post("#{base(ctx)}/#{first}/rollback", body(%{}))
               |> json_response(201)

      assert %{"errors" => [_ | _]} =
               key_conn(build_conn(), ctx.tenant, :log_viewer)
               |> post("#{base(ctx)}/#{made["id"]}/promote", body(%{}))
               |> json_response(403)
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

    test "a member reads; a tenant admin or a developer writes", ctx do
      assert %{"count" => 1} =
               ctx.conn
               |> key_conn(ctx.tenant, :log_viewer)
               |> get(base(ctx))
               |> json_response(200)

      create = fn role, name ->
        build_conn() |> key_conn(ctx.tenant, role) |> post(base(ctx), body(%{name: name}))
      end

      assert create.(:log_viewer, "No").status == 403
      assert %{"id" => id} = create.(:developer, "Yes") |> json_response(201)

      assert %{"state" => "active"} =
               build_conn()
               |> key_conn(ctx.tenant, :developer)
               |> post("#{base(ctx)}/#{id}/activate", body(%{}))
               |> json_response(201)

      # Release control is a tenant setting, a tenant admin's.
      conn =
        build_conn()
        |> key_conn(ctx.tenant, :developer)
        |> post("#{base(ctx)}/control", body(%{release_control: false}))

      assert conn.status == 403
    end

    test "release control is switched", ctx do
      admin = fn -> key_conn(build_conn(), ctx.tenant, :tenant_admin) end
      control = fn args -> admin.() |> post("#{base(ctx)}/control", body(args)) end

      assert %{"release_control" => false, "release" => nil} =
               control.(%{release_control: false}) |> json_response(201)

      # Turned on again, it releases what is served: the release is active.
      assert %{
               "release_control" => true,
               "release" => %{"state" => "active", "name" => "Release control turned on"}
             } =
               control.(%{release_control: true}) |> json_response(201)

      # What is already so changes nothing; leaving it out keeps it.
      assert %{"release_control" => true} =
               control.(%{release_control: true}) |> json_response(201)

      assert %{"release_control" => true} = control.(%{}) |> json_response(201)

      assert {:ok, %{release_control: true}} =
               Ash.get(Alternera.Accounts.Tenant, ctx.tenant.id, authorize?: false)

      conn =
        build_conn()
        |> key_conn(ctx.tenant, :developer)
        |> post("#{base(ctx)}/control", body(%{release_control: false}))

      assert conn.status == 403
    end

    test "turning release control on takes a step whose API has no Active version", ctx do
      control = fn args ->
        build_conn()
        |> key_conn(ctx.tenant, :tenant_admin)
        |> post("#{base(ctx)}/control", body(args))
      end

      assert %{"release_control" => false} =
               control.(%{release_control: false}) |> json_response(201)

      draft_linked_pipeline!(ctx)

      # It releases what is served; a ready release of it is refused.
      assert %{"release_control" => true, "release" => %{"state" => "active"}} =
               control.(%{release_control: true}) |> json_response(201)

      assert {:error, error} = Releases.create(ctx.tenant.id, ctx.admin)
      assert Exception.message(error) =~ "Shop has no Active version"
    end

    test "a member of another tenant sees nothing", ctx do
      stranger = create_tenant()
      conn = ctx.conn |> key_conn(stranger, :tenant_admin) |> get(base(ctx))
      assert conn.status in [403, 404]
    end

    test "activating needs release control", ctx do
      {:ok, ready} = Releases.create(ctx.tenant.id, ctx.admin)
      {:ok, _tenant} = Releases.turn_off(ctx.tenant, ctx.admin)

      conn =
        build_conn()
        |> key_conn(ctx.tenant, :tenant_admin)
        |> post("#{base(ctx)}/#{ready.id}/activate", body(%{}))

      assert conn.status in 400..499

      assert {:ok, %{activated_at: nil}} = Releases.get(ctx.tenant.id, ready.id, ctx.admin)
    end
  end

  describe "the MCP tools" do
    test "are registered, and answer as the routes do", ctx do
      tools = Alternera.Mcp |> AshAi.Info.tools() |> Enum.map(& &1.name)
      refute :new_release_preview_token in tools

      for tool <- ~w(list_pipeline_releases create_pipeline_release activate_pipeline_release
                     discard_pipeline_release export_pipeline_release
                     set_pipeline_release_control promote_pipeline_release
                     roll_back_pipeline_release list_environments)a do
        assert tool in tools
      end

      assert {:ok, %{count: 1}} = run(:list_pipeline_releases, %{}, ctx, :log_viewer)
      assert {:ok, ready} = run(:create_pipeline_release, %{name: "Tool"}, ctx)
      assert ready.state == "ready"

      assert {:ok, %{yaml: yaml}} =
               run(:export_pipeline_release, %{id: ready.id}, ctx, :developer)

      assert yaml =~ "Released"

      assert {:error, %Ash.Error.Forbidden{}} =
               run(:export_pipeline_release, %{id: ready.id}, ctx, :log_viewer)

      export =
        &(build_conn() |> key_conn(ctx.tenant, &1) |> get("#{base(ctx)}/#{ready.id}/export"))

      assert export.(:developer).status == 200
      assert export.(:log_viewer).status == 403

      assert {:ok, %{state: "active"}} = run(:activate_pipeline_release, %{id: ready.id}, ctx)

      assert {:ok, %{release_control: true}} =
               run(:set_pipeline_release_control, %{release_control: true}, ctx)

      assert {:ok, %{environments: [%{name: "Saved"}, %{name: "Live", release: %{id: active}}]}} =
               run(:list_environments, %{}, ctx, :log_viewer)

      assert active == ready.id
      {:ok, next} = Releases.create(ctx.tenant.id, ctx.admin)

      assert {:ok, %{environment: %{name: "Live"}}} =
               run(:promote_pipeline_release, %{id: next.id}, ctx)

      assert {:ok, %{state: "active"}} = run(:roll_back_pipeline_release, %{id: ready.id}, ctx)
    end

    test "a write needs a tenant admin or a developer; release control a tenant admin", ctx do
      assert {:error, %Ash.Error.Forbidden{}} =
               run(:create_pipeline_release, %{}, ctx, :log_viewer)

      assert {:error, %Ash.Error.Forbidden{}} =
               run(:promote_pipeline_release, %{id: Ash.UUID.generate()}, ctx, :log_viewer)

      assert {:ok, %{id: id}} = run(:create_pipeline_release, %{}, ctx, :developer)

      assert {:ok, %{state: "active"}} =
               run(:activate_pipeline_release, %{id: id}, ctx, :developer)

      assert {:error, %Ash.Error.Forbidden{}} =
               run(:set_pipeline_release_control, %{release_control: false}, ctx, :developer)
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
