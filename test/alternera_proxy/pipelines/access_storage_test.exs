defmodule AlterneraProxy.Pipelines.AccessStorageTest do
  @moduledoc """
  A pipeline's access block as stored (`access_groups`, `access_proxy_users`):
  the `client_auth` licence over setting it, the MCP tools, and the export
  and Text layout that write and read it.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.ExportImport.Exporter
  alias AlterneraProxy.ExportImport.PipelineText
  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Mcp.PipelinesTools
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.TestHelpers

  @user_id "5b0c3a1e-4a3f-4c1d-9d59-2b7f6f0f1a11"

  setup do
    tenant = TestHelpers.create_tenant()
    set_licence(true)
    {:ok, tenant: tenant, actor: TestHelpers.member_with_key(tenant, :tenant_admin)}
  end

  defp set_licence(enabled?) do
    features = Map.new(Licensing.configured_features())
    Licensing.put_test_override(:features, Map.put(features, :client_auth, enabled?))
  end

  defp run(action, args, ctx) do
    PipelinesTools
    |> Ash.ActionInput.for_action(action, args, actor: ctx.actor, tenant: ctx.tenant.id)
    |> Ash.run_action()
  end

  defp create_pipeline(ctx, extra) do
    run(
      :create_pipeline,
      Map.merge(%{name: "orders", host_pattern: "api.example.com"}, extra),
      ctx
    )
  end

  test "create and update set the block and return it", ctx do
    assert {:ok, %{id: id, access_groups: ["partners"], access_proxy_users: []}} =
             create_pipeline(ctx, %{access_groups: ["partners"]})

    assert {:ok, %{access_groups: ["partners"], access_proxy_users: [@user_id]}} =
             run(:update_pipeline, %{pipeline_id: id, access_proxy_users: [@user_id]}, ctx)
  end

  test "a group name in another form, or a scope with a space, is refused", ctx do
    assert {:error, _} = create_pipeline(ctx, %{access_groups: ["Partners Inc"]})
    assert {:error, _} = create_pipeline(ctx, %{name: "s", access_scopes: ["orders read"]})

    assert {:ok, %{access_scopes: ["orders:read"]}} =
             create_pipeline(ctx, %{name: "t", access_scopes: ["orders:read"]})
  end

  describe "without the client_auth licence" do
    setup ctx do
      {:ok, pipeline} = create_pipeline(ctx, %{access_groups: ["partners"]})
      set_licence(false)
      {:ok, pipeline: pipeline}
    end

    test "setting a block is refused", ctx do
      assert {:error, _} = create_pipeline(ctx, %{name: "other", access_groups: ["ops"]})

      assert {:error, _} =
               run(:update_pipeline, %{pipeline_id: ctx.pipeline.id, access_groups: ["ops"]}, ctx)

      assert {:error, _} =
               run(:update_pipeline, %{pipeline_id: ctx.pipeline.id, access_scopes: ["a"]}, ctx)
    end

    test "emptying it and changing another field are not", ctx do
      assert {:ok, %{description: "kept"}} =
               run(:update_pipeline, %{pipeline_id: ctx.pipeline.id, description: "kept"}, ctx)

      assert {:ok, %{access_groups: []}} =
               run(:update_pipeline, %{pipeline_id: ctx.pipeline.id, access_groups: []}, ctx)
    end
  end

  test "the export and the Text layout write a block, and only one that is set", ctx do
    {:ok, %{id: id}} =
      create_pipeline(ctx, %{access_groups: ["partners"], access_proxy_users: [@user_id]})

    pipeline = Ash.get!(Pipeline, id, authorize?: false, tenant: ctx.tenant.id)

    exported = Exporter.export_pipeline(pipeline, %{}, %{})
    assert exported["access_groups"] == ["partners"]
    assert exported["access_proxy_users"] == [@user_id]

    text = PipelineText.render(Map.from_struct(pipeline))
    assert text =~ "access_groups:"
    assert {:ok, fields} = PipelineText.parse(text)
    assert fields["access_groups"] == ["partners"]
    assert fields["access_proxy_users"] == [@user_id]

    open = %{pipeline | access_groups: [], access_proxy_users: []}
    refute Map.has_key?(Exporter.export_pipeline(open, %{}, %{}), "access_groups")
    refute PipelineText.render(Map.from_struct(open)) =~ "access_"

    assert {:ok, %{"access_groups" => []}} =
             PipelineText.parse(PipelineText.render(Map.from_struct(open)))
  end
end
