defmodule AlterneraProxy.Pipelines.PipelineChangedBroadcastTest do
  @moduledoc """
  A pipeline write tells the tenant's `"pipelines:<tenant_id>"` topic which
  pipeline changed, who made it and from where (`Changes.Meta`, spec 061);
  the installation-wide `"pipelines:changes"` message for the engines keeps
  its shape. Step outputs are not changes of the pipeline.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Changes.Meta
  alias AlterneraProxy.Pipelines.Pipeline

  setup do
    tenant = create_tenant()
    user = create_user(%{name: "Bo"})
    create_membership(user, tenant, "tenant_admin")
    Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, "pipelines:#{tenant.id}")
    {:ok, tenant: tenant, user: user}
  end

  defp create_pipeline(ctx, opts \\ []) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: ctx.tenant.id,
        name: "Orders #{System.unique_integer([:positive])}",
        host_pattern: "api.example.com"
      },
      Keyword.merge([actor: ctx.user], opts)
    )
    |> Ash.create!()
  end

  test "create, update and destroy carry the id and what happened", ctx do
    tid = ctx.tenant.id
    pipeline = create_pipeline(ctx)
    id = pipeline.id
    name = pipeline.name
    assert_receive {:pipeline_changed, ^tid, ^id, %Meta{action: :created, name: ^name}}

    pipeline =
      pipeline
      |> Ash.Changeset.for_update(:update, %{description: "theirs"}, actor: ctx.user)
      |> Ash.update!()

    assert_receive {:pipeline_changed, ^tid, ^id, %Meta{action: :updated}}

    Ash.destroy!(pipeline, actor: ctx.user)
    assert_receive {:pipelines_deleted, ^tid, [^id], %Meta{action: :destroyed, name: ^name}}
  end

  test "the event names the actor and carries the page that wrote", ctx do
    create_pipeline(ctx, context: %{change_origin: self()})

    me = self()
    user_id = ctx.user.id

    assert_receive {:pipeline_changed, _, _,
                    %Meta{actor_id: ^user_id, actor_name: "Bo", via: :user, origin: ^me}}
  end

  test "the engines' installation-wide message keeps its shape", ctx do
    Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, "pipelines:changes")
    tid = ctx.tenant.id
    node = node()
    create_pipeline(ctx)
    assert_receive {:pipeline_changed, ^tid, ^node}
  end

  test "forgetting a step output broadcasts nothing", ctx do
    pipeline = create_pipeline(ctx)
    assert_receive {:pipeline_changed, _, _, _}

    pipeline
    |> Ash.Changeset.for_update(:drop_step_output, %{step_id: "none"}, actor: ctx.user)
    |> Ash.update!()

    refute_receive {:pipeline_changed, _, _, _}, 100
  end
end
