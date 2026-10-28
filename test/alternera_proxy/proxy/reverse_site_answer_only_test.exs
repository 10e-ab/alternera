defmodule AlterneraProxy.Proxy.ReverseSiteAnswerOnlyTest do
  @moduledoc """
  A reverse site with no upstream (answer-only): its upstream scheme, host
  and port are all left out, and its pipelines answer every request. The
  three go together or not at all, in the resource
  (`Validations.UpstreamAllOrNone`) and in the database
  (`reverse_sites_upstream_all_or_none`).
  """
  # async: false — `put_reverse_proxy_feature/1` rewrites the global
  # :alternera_proxy, :features app env.
  use AlterneraProxy.DataCase, async: false

  alias AlterneraProxy.Proxy.ReverseSite
  alias AlterneraProxy.Repo
  alias AlterneraProxy.ReverseProxyTestHelpers

  @partial "give the upstream's scheme, host and port together, or none of them for a site whose pipelines answer every request"

  setup do
    ReverseProxyTestHelpers.put_reverse_proxy_feature(true)
    {:ok, tenant: ReverseProxyTestHelpers.create_reverse_tenant!()}
  end

  defp create_site(tenant, upstream) do
    ReverseSite
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          name: "site-#{System.unique_integer([:positive])}",
          hostnames: [ReverseProxyTestHelpers.unique_hostname("answer")]
        },
        upstream
      ),
      tenant: tenant.id,
      authorize?: false
    )
    |> Ash.create()
  end

  defp update_site(site, attrs) do
    site
    |> Ash.Changeset.for_update(:update, attrs, tenant: site.tenant_id, authorize?: false)
    |> Ash.update()
  end

  defp messages(%Ash.Error.Invalid{errors: errors}, field) do
    for %{field: ^field, message: message} <- errors, do: message
  end

  @upstream %{upstream_scheme: :http, upstream_host: "origin.example", upstream_port: 8080}

  describe "create" do
    test "without an upstream", %{tenant: tenant} do
      assert {:ok, site} = create_site(tenant, %{})
      assert {site.upstream_scheme, site.upstream_host, site.upstream_port} == {nil, nil, nil}
    end

    test "refuses a partial upstream, on each field that is missing", %{tenant: tenant} do
      for partial <- [
            %{upstream_host: "origin.example"},
            %{upstream_scheme: :https, upstream_port: 443},
            Map.delete(@upstream, :upstream_port)
          ] do
        assert {:error, error} = create_site(tenant, partial)

        for field <- Map.keys(@upstream) do
          expected = if Map.has_key?(partial, field), do: [], else: [@partial]
          assert messages(error, field) == expected, inspect({partial, field})
        end
      end
    end
  end

  describe "update" do
    test "removes the upstream when all three are cleared", %{tenant: tenant} do
      {:ok, site} = create_site(tenant, @upstream)

      assert {:ok, updated} =
               update_site(site, %{upstream_scheme: nil, upstream_host: nil, upstream_port: nil})

      assert updated.upstream_host == nil
    end

    test "refuses clearing the host alone", %{tenant: tenant} do
      {:ok, site} = create_site(tenant, @upstream)

      assert {:error, error} = update_site(site, %{upstream_host: nil})
      assert messages(error, :upstream_host) == [@partial]
      assert messages(error, :upstream_port) == []
    end

    test "gives an answer-only site an upstream", %{tenant: tenant} do
      {:ok, site} = create_site(tenant, %{})

      assert {:ok, updated} = update_site(site, @upstream)
      assert updated.upstream_host == "origin.example"
    end

    test "leaves an answer-only site answer-only on an unrelated edit", %{tenant: tenant} do
      {:ok, site} = create_site(tenant, %{})

      assert {:ok, updated} = update_site(site, %{name: "renamed"})
      assert updated.upstream_host == nil
    end
  end

  test "the database refuses a partial upstream", %{tenant: tenant} do
    {:ok, site} = create_site(tenant, %{})

    assert_raise Postgrex.Error, ~r/reverse_sites_upstream_all_or_none/, fn ->
      Repo.query!("UPDATE reverse_sites SET upstream_host = 'origin.example' WHERE id = $1", [
        Ecto.UUID.dump!(site.id)
      ])
    end
  end
end
