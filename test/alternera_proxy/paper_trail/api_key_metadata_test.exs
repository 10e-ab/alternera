defmodule AlterneraProxy.PaperTrail.ApiKeyMetadataTest do
  @moduledoc """
  A pipeline or test version records the name of the API key behind the save.
  """
  use AlterneraProxy.DataCase, async: true

  require Ash.Query

  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.TestHelpers
  alias AlterneraProxy.Testing.Test

  setup do
    tenant = TestHelpers.create_tenant()
    user = TestHelpers.create_user()

    pipeline =
      Pipeline
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "P #{System.unique_integer([:positive])}",
        host_pattern: "api.example.com"
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    test =
      Test
      |> Ash.Changeset.for_create(:create, %{
        tenant_id: tenant.id,
        name: "T",
        type: :mock,
        enabled: true,
        priority: 100,
        status_code: 200,
        response_text_body: "{}",
        conditions: %{"0" => %{"type" => "method", "operator" => "equals", "value" => "GET"}}
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    {:ok, tenant: tenant, user: user, pipeline: pipeline, rec: test}
  end

  defp with_key(user, name), do: Ash.Resource.put_metadata(user, :api_key, %{name: name})

  defp update!(record, params, actor, tenant) do
    record
    |> Ash.Changeset.for_update(:update, params,
      actor: actor,
      tenant: tenant.id,
      authorize?: false
    )
    |> Ash.update!()
  end

  defp latest_version(version_resource, source_id, tenant) do
    version_resource
    |> Ash.Query.filter(version_source_id == ^source_id)
    |> Ash.Query.sort(version_inserted_at: :desc)
    |> Ash.Query.limit(1)
    |> Ash.read_one!(authorize?: false, tenant: tenant.id)
  end

  test "a pipeline save by a key stores the key's name", ctx do
    update!(ctx.pipeline, %{description: "a"}, with_key(ctx.user, "agent-key"), ctx.tenant)

    version = latest_version(Pipeline.Version, ctx.pipeline.id, ctx.tenant)
    assert version.api_key_name == "agent-key"
    assert version.user_id == ctx.user.id
  end

  test "a pipeline save by a plain user stores nil", ctx do
    update!(ctx.pipeline, %{description: "a"}, ctx.user, ctx.tenant)

    assert latest_version(Pipeline.Version, ctx.pipeline.id, ctx.tenant).api_key_name == nil
  end

  test "a test save by a key stores the key's name", ctx do
    update!(ctx.rec, %{name: "T2"}, with_key(ctx.user, "agent-key"), ctx.tenant)

    assert latest_version(Test.Version, ctx.rec.id, ctx.tenant).api_key_name == "agent-key"
  end

  test "a test save by a plain user stores nil", ctx do
    update!(ctx.rec, %{name: "T2"}, ctx.user, ctx.tenant)

    assert latest_version(Test.Version, ctx.rec.id, ctx.tenant).api_key_name == nil
  end
end
