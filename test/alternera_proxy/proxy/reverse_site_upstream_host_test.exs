defmodule AlterneraProxy.Proxy.ReverseSiteUpstreamHostTest do
  @moduledoc """
  The upstream address a reverse site is saved with: an address that the
  dial would refuse is refused at save, so the admin learns it from the form
  and not from a failed request. A name passes (it is checked when dialed),
  and an update that leaves `upstream_host` alone is not held to the rule.
  """
  # async: false — `put_reverse_proxy_feature/1` rewrites the global
  # :alternera_proxy, :features app env.
  use AlterneraProxy.DataCase, async: false

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Proxy.ReverseSite
  alias AlterneraProxy.Repo
  alias AlterneraProxy.ReverseProxyTestHelpers

  @link_local "is a link-local or metadata address; a site cannot front it"
  @private "is a loopback, private or reserved address; the operator of this installation has to allow it (SSRF_CONNECT_ALLOWLIST)"

  setup do
    ReverseProxyTestHelpers.put_reverse_proxy_feature(true)
    {:ok, tenant: ReverseProxyTestHelpers.create_reverse_tenant!()}
  end

  defp create_site(tenant, upstream_host) do
    ReverseSite
    |> Ash.Changeset.for_create(
      :create,
      %{
        name: "site-#{System.unique_integer([:positive])}",
        hostnames: [ReverseProxyTestHelpers.unique_hostname("up")],
        upstream_scheme: :http,
        upstream_host: upstream_host,
        upstream_port: 8080
      },
      tenant: tenant.id,
      authorize?: false
    )
    |> Ash.create()
  end

  defp update_site(site, attrs, action \\ :update) do
    site
    |> Ash.Changeset.for_update(action, attrs, tenant: site.tenant_id, authorize?: false)
    |> Ash.update()
  end

  defp upstream_host_messages(%Ash.Error.Invalid{errors: errors}) do
    for %{field: :upstream_host, message: message} <- errors, do: message
  end

  describe "create" do
    test "refuses a name a plugin claims, whatever the allowlist says", %{tenant: tenant} do
      previous = Enum.map(AlterneraProxy.ReservedUpstreams.claims(), & &1.module)
      :ok = AlterneraProxy.ReservedUpstreams.install([AlterneraProxy.ReservedUpstreamTestPlugin])
      on_exit(fn -> AlterneraProxy.ReservedUpstreams.install(previous) end)

      assert {:error, error} = create_site(tenant, "m1.sdktest.internal")

      assert upstream_host_messages(error) == [
               "is a name a plugin of this installation claims; only that plugin's own calls reach it"
             ]
    end

    test "refuses the metadata address", %{tenant: tenant} do
      assert {:error, error} = create_site(tenant, "169.254.169.254")
      assert upstream_host_messages(error) == [@link_local]
    end

    test "refuses a private address", %{tenant: tenant} do
      Licensing.put_test_override(:features, %{reverse_proxy: true, multi_user: false})
      assert {:error, error} = create_site(tenant, "10.0.0.5")
      assert upstream_host_messages(error) == [@private]
    end

    test "names Admin → Allowed addresses while the multi_user gate is on", %{tenant: tenant} do
      Licensing.put_test_override(:features, %{reverse_proxy: true, multi_user: true})
      assert {:error, error} = create_site(tenant, "10.0.0.5")

      assert upstream_host_messages(error) == [
               "is a loopback, private or reserved address; the operator of this " <>
                 "installation has to allow it (Admin → Allowed addresses, or SSRF_CONNECT_ALLOWLIST)"
             ]
    end

    test "reads as a sentence through ErrorMessage", %{tenant: tenant} do
      assert {:error, error} = create_site(tenant, "10.0.0.5")

      assert AlterneraProxy.ErrorMessage.human(error) =~ "upstream_host"
      assert AlterneraProxy.ErrorMessage.human(error) =~ "SSRF_CONNECT_ALLOWLIST"
      assert AlterneraProxy.ErrorMessage.detailed(error) =~ "SSRF_CONNECT_ALLOWLIST"
      refute AlterneraProxy.ErrorMessage.detailed(error) =~ "%{"
    end

    test "accepts an address the operator allowlisted", %{tenant: tenant} do
      assert {:ok, site} = create_site(tenant, "127.0.0.1")
      assert site.upstream_host == "127.0.0.1"
    end

    test "accepts a DNS name", %{tenant: tenant} do
      assert {:ok, site} = create_site(tenant, "origin.example")
      assert site.upstream_host == "origin.example"
    end
  end

  describe "update" do
    test "refuses a change of upstream_host to a link-local address", %{tenant: tenant} do
      {:ok, site} = create_site(tenant, "origin.example")

      assert {:error, error} = update_site(site, %{upstream_host: "169.254.10.1"})
      assert upstream_host_messages(error) == [@link_local]
    end

    # An entry may allow one port of an address: moving the site to another
    # is checked at save, not found out at the dial.
    test "refuses a change of upstream_port the allowlist entry does not cover", %{
      tenant: tenant
    } do
      previous = Application.get_env(:alternera_proxy, :ssrf_connect_allowlist, [])
      Application.put_env(:alternera_proxy, :ssrf_connect_allowlist, ["10.0.0.7:8080"])
      on_exit(fn -> Application.put_env(:alternera_proxy, :ssrf_connect_allowlist, previous) end)

      assert {:ok, site} = create_site(tenant, "10.0.0.7")

      assert {:error, error} = update_site(site, %{upstream_port: 4000})
      assert [message] = upstream_host_messages(error)
      assert message =~ "is a loopback, private or reserved address"
      assert {:ok, _same_port} = update_site(site, %{name: "renamed"})
    end

    test "leaves a site with a refused stored upstream editable and switchable", %{
      tenant: tenant
    } do
      {:ok, site} = create_site(tenant, "origin.example")

      Repo.query!("UPDATE reverse_sites SET upstream_host = $1 WHERE id = $2", [
        "10.0.0.5",
        Ecto.UUID.dump!(site.id)
      ])

      site = Ash.get!(ReverseSite, site.id, tenant: tenant.id, authorize?: false)
      assert site.upstream_host == "10.0.0.5"

      assert {:ok, renamed} = update_site(site, %{name: "renamed"})
      assert renamed.name == "renamed"
      assert {:ok, %{enabled: false} = disabled} = update_site(renamed, %{}, :disable)
      assert {:ok, %{enabled: true}} = update_site(disabled, %{}, :enable)

      # Writing the same value back is not a change either.
      assert {:ok, _} = update_site(renamed, %{upstream_host: "10.0.0.5"})
    end
  end
end
