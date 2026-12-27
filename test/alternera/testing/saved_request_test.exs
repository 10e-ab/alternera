defmodule Alternera.Testing.SavedRequestTest do
  @moduledoc "A request saved in Replay (`Testing.SavedRequest`): what is kept, how, and for whom."
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.PipelineFactory
  alias Alternera.Testing.SavedRequest

  setup do
    tenant = create_tenant()
    developer = create_user()
    create_membership(developer, tenant, "developer")
    %{tenant: tenant, developer: developer}
  end

  @content %{
    url: "https://api.example.com/orders?token=abc",
    headers: [
      %{name: "Authorization", value: "Bearer s3cr3t-value", enabled: true},
      %{name: "Accept", value: "a", enabled: false},
      %{name: "Accept", value: "b", enabled: true}
    ],
    body: <<0, 255, 1>>
  }

  defp save(ctx, attrs \\ %{}, actor \\ nil) do
    SavedRequest.create(
      Map.merge(
        %{tenant_id: ctx.tenant.id, name: "New order", method: "POST", content: @content},
        attrs
      ),
      actor: actor || ctx.developer,
      tenant: ctx.tenant.id
    )
  end

  test "keeps the request as given, encrypted, and who saved it", ctx do
    assert {:ok, saved} = save(ctx)
    assert SavedRequest.content(saved) == {:ok, @content}
    assert saved.created_by_id == ctx.developer.id
    refute saved.encrypted_content =~ "s3cr3t-value"
    refute inspect(saved) =~ "s3cr3t-value"

    assert {:ok, [listed]} = SavedRequest.list(actor: ctx.developer, tenant: ctx.tenant.id)
    assert %Ash.NotLoaded{} = listed.encrypted_content
  end

  test "a name is used once in a tenant", ctx do
    assert {:ok, _saved} = save(ctx)
    assert {:error, error} = save(ctx)
    assert Exception.message(error) =~ "already used by another saved request"
  end

  test "a body over 1 MiB is refused", ctx do
    body = :binary.copy("a", SavedRequest.max_body_bytes() + 1)
    assert {:error, error} = save(ctx, %{content: %{@content | body: body}})
    assert Exception.message(error) =~ "larger than 1 MiB"
  end

  test "members read, developers write, another tenant sees none", ctx do
    assert {:ok, saved} = save(ctx)
    viewer = create_user()
    create_membership(viewer, ctx.tenant, "log_viewer")
    stranger = create_user()

    assert {:ok, [_one]} = SavedRequest.list(actor: viewer, tenant: ctx.tenant.id)
    assert {:error, %Ash.Error.Forbidden{}} = save(ctx, %{name: "Mine"}, viewer)
    assert {:error, _} = SavedRequest.destroy(saved, actor: viewer, tenant: ctx.tenant.id)
    assert {:ok, []} = SavedRequest.list(actor: stranger, tenant: ctx.tenant.id)
    assert {:ok, []} = SavedRequest.list(actor: ctx.developer, tenant: create_tenant().id)
    assert :ok = SavedRequest.destroy(saved, actor: ctx.developer, tenant: ctx.tenant.id)
  end

  test "deleting its pipeline leaves a request that is prepared by none", ctx do
    pipeline = PipelineFactory.insert_pipeline(%{tenant_id: ctx.tenant.id})
    assert {:ok, saved} = save(ctx, %{mode: :prepared, pipeline_id: pipeline.id})
    :ok = Ash.destroy!(pipeline, authorize?: false, tenant: ctx.tenant.id)

    assert %{mode: :prepared, pipeline_id: nil} =
             Ash.get!(SavedRequest, saved.id, actor: ctx.developer, tenant: ctx.tenant.id)
  end
end
