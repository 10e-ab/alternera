defmodule AlterneraProxy.Pipelines.DefaultFlowTest do
  @moduledoc """
  The Implementation a pipeline starts with when none is given
  (`Flow.default_implementation/1`, `SiteUpstream.site/3`): `[Upstream]` on the
  forward proxy, `[Continue]` on a reverse site with an upstream, `[]` on
  an answer-only one. The resource's create (`Changes.DefaultFlow`) and
  the seed from an exchange (`PipelineFromExchange.seed/2`, by the
  exchange's `direction`) both use it; an implementation given, `[]` included, is
  kept.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.ReverseProxyTestHelpers,
    only: [create_reverse_tenant!: 0, create_reverse_site!: 2]

  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.Pipelines.PipelineFromExchange
  alias AlterneraProxy.Pipelines.SiteUpstream
  alias AlterneraProxy.Repo

  @upstream [%{"id" => "upstream", "plugin" => "upstream", "settings" => %{}}]
  @continue [%{"id" => "continue", "plugin" => "continue", "settings" => %{}}]

  defp answer_only_site(tenant, hostname) do
    site_id = Ecto.UUID.generate()

    Repo.query!(
      """
      INSERT INTO reverse_sites (id, tenant_id, name, enabled, host_header_policy, forward_headers,
                                 inserted_at, updated_at)
      VALUES ($1, $2, $3, true, 'preserve', true, now(), now())
      """,
      [Ecto.UUID.dump!(site_id), Ecto.UUID.dump!(tenant.id), "site-#{hostname}"]
    )

    Repo.query!(
      """
      INSERT INTO reverse_site_hostnames (id, reverse_site_id, tenant_id, hostname, inserted_at, updated_at)
      VALUES ($1, $2, $3, $4, now(), now())
      """,
      [
        Ecto.UUID.dump!(Ecto.UUID.generate()),
        Ecto.UUID.dump!(site_id),
        Ecto.UUID.dump!(tenant.id),
        hostname
      ]
    )
  end

  defp create_pipeline(tenant, host, extra \\ %{}) do
    Pipeline
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          name: "Default #{System.unique_integer([:positive])}",
          host_pattern: host,
          priority: 50
        },
        extra
      ),
      authorize?: false,
      tenant: tenant.id
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  setup do
    tenant = create_reverse_tenant!()
    create_reverse_site!(tenant, hostname: "site.example.test", upstream_port: 9)
    answer_only_site(tenant, "answers.example.test")
    %{tenant: tenant}
  end

  test "default_implementation/1 by site" do
    assert Flow.default_implementation(:forward) == @upstream
    assert Flow.default_implementation(:reverse) == @continue
    assert Flow.default_implementation(:answer_only) == []
  end

  test "site/3 places a host pattern", %{tenant: tenant} do
    assert SiteUpstream.site(tenant.id, "api.example.com") == :forward
    assert SiteUpstream.site(tenant.id, "site.example.test") == :reverse
    assert SiteUpstream.site(tenant.id, "answers.example.test") == :answer_only
    assert SiteUpstream.site(tenant.id, nil) == :forward
    assert SiteUpstream.site(tenant.id, "") == :forward
    # A hand-written import's pattern may be anything; validation refuses
    # it later, and placing it must not crash on the tenant's sites.
    assert SiteUpstream.site(tenant.id, 42) == :forward
    assert SiteUpstream.decide_site([{"site.example.test", false, true}], 42) == :forward
  end

  describe "create without an implementation" do
    test "the forward proxy gets [Upstream]", %{tenant: tenant} do
      assert create_pipeline(tenant, "api.example.com").implementation == @upstream
    end

    test "a reverse site with an upstream gets [Continue]", %{tenant: tenant} do
      assert create_pipeline(tenant, "site.example.test").implementation == @continue
    end

    test "an answer-only site gets []", %{tenant: tenant} do
      assert create_pipeline(tenant, "answers.example.test").implementation == []
    end

    test "an implementation given is kept, [] included", %{tenant: tenant} do
      assert create_pipeline(tenant, "api.example.com", %{implementation: []}).implementation ==
               []

      assert create_pipeline(tenant, "site.example.test", %{implementation: @upstream}).implementation ==
               @upstream
    end
  end

  describe "seed from an exchange" do
    defp seed(tenant, url, direction) do
      {:ok, pipeline} =
        PipelineFromExchange.seed(%{url: url, method: "GET", direction: direction}, tenant.id)

      pipeline.implementation
    end

    test "a forward exchange gets [Upstream], even for a reverse site's host", %{tenant: tenant} do
      assert seed(tenant, "http://site.example.test/a", :forward) == @upstream
    end

    test "a reverse exchange gets [Continue], or [] from an answer-only site", %{tenant: tenant} do
      assert seed(tenant, "https://site.example.test/a", :reverse) == @continue
      assert seed(tenant, "https://answers.example.test/a", :reverse) == []
    end

    test "an exchange without a direction is placed by its host", %{tenant: tenant} do
      assert seed(tenant, "http://api.example.com/a", nil) == @upstream
      assert seed(tenant, "https://site.example.test/a", nil) == @continue
    end
  end
end
