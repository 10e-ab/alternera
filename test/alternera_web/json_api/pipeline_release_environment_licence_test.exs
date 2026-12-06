defmodule AlterneraWeb.JsonApi.PipelineReleaseEnvironmentLicenceTest do
  @moduledoc """
  Making a release live in, or rolling it back in, a named environment
  needs the `environments` licence: without it the JSON:API answers 403
  `feature_not_licensed`, as every licence gate does
  (`Pipelines.EnvironmentReleases`, `Pipelines.ReleaseApi`).

  async: false — the licence is overridden for the whole node.
  """
  use AlterneraWeb.ConnCase, async: false

  import Alternera.TestHelpers

  alias Alternera.Licensing
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Releases
  alias Alternera.SettingsCache
  alias Alternera.Testing.Environment

  setup do
    tenant = create_tenant()
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    user = create_user()
    create_membership(user, tenant, "tenant_admin")

    Pipeline
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      name: "Released",
      host_pattern: "api.example",
      priority: 100,
      implementation: [%{"id" => "up", "type" => "upstream"}]
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)

    qa =
      Environment
      |> Ash.Changeset.for_create(:create, %{name: "QA", source: :releases}, tenant: tenant.id)
      |> Ash.create!(authorize?: false)

    {:ok, release} = Releases.create(tenant.id, user)

    Licensing.put_test_override(
      :features,
      Map.merge(Map.new(Licensing.configured_features()), %{environments: false})
    )

    on_exit(fn -> Licensing.delete_test_override(:features) end)

    key = create_api_key(user, tenant, %{role: :tenant_admin})
    %{tenant: tenant, qa: qa, release: release, key: key}
  end

  test "activate and rollback in a named environment answer 403", ctx do
    for action <- ["activate", "rollback"] do
      conn =
        build_conn()
        |> put_req_header("authorization", "Bearer #{ctx.key.__metadata__[:plaintext_api_key]}")
        |> put_req_header("content-type", "application/vnd.api+json")
        |> post(
          "/api/tenants/#{ctx.tenant.id}/pipeline-releases/#{ctx.release.id}/#{action}",
          Jason.encode!(%{data: %{environment_id: ctx.qa.id}})
        )

      assert %{"errors" => [%{"code" => "feature_not_licensed"}]} = json_response(conn, 403)
    end
  end
end
