defmodule AlterneraProxy.Proxy.Streaming.SiteDialTest do
  @moduledoc """
  Which dials use a reverse site's own upstream connections, and what each
  caller passes for them: `SiteDial`, the H2 codec's and the HTTP/1.1-to-HTTP/2
  bridge's holder options, `H2ConnectionHolder.max_holders/2` and the
  `SiteCache` rows they read.
  """

  # async: false — the SiteCache pool-size table is one named ETS table.
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Proxy.SiteCache
  alias AlterneraProxy.Proxy.Streaming.Bridge.H1ToH2Translator
  alias AlterneraProxy.Proxy.Streaming.{H2ConnectionHolder, H2HolderCodec, SiteDial}
  alias AlterneraProxy.Settings.Defaults

  @table :reverse_proxy_site_pool_sizes

  setup do
    SiteCache.init_tables()
    site_id = Ecto.UUID.generate()
    on_exit(fn -> :ets.delete(@table, site_id) end)
    %{site_id: site_id}
  end

  describe "SiteDial" do
    test "only a trusted dial with a site is the site's own" do
      assert SiteDial.site_id(reverse_trusted?: true, reverse_site_id: "s") == "s"
      assert SiteDial.site_id(reverse_trusted?: false, reverse_site_id: "s") == nil
      assert SiteDial.site_id(reverse_trusted?: :reserved, reverse_site_id: "s") == nil
      assert SiteDial.site_id(reverse_trusted?: true) == nil

      assert SiteDial.opts(true, "s") == [reverse_trusted?: true, reverse_site_id: "s"]
      assert SiteDial.opts(true, nil) == [reverse_trusted?: true]
      assert SiteDial.opts(false, "s") == [reverse_trusted?: false]
    end
  end

  describe "the callers' holder options" do
    test "the H2 codec names the site only for its fixed upstream" do
      state = %{
        reverse: %{
          site_id: "site-a",
          fixed_upstream: %{scheme: :https, host: "origin", port: 443}
        }
      }

      assert H2HolderCodec.reverse_holder_opts(state, "origin", 443) ==
               [reverse_trusted?: true, reverse_site_id: "site-a"]

      # A target a rule moved the request to is not the site's.
      assert H2HolderCodec.reverse_holder_opts(state, "elsewhere", 443) == []
      assert H2HolderCodec.reverse_holder_opts(%{reverse: nil}, "origin", 443) == []
    end

    test "the HTTP/1.1-to-HTTP/2 bridge names the site only for a trusted dial" do
      assert H1ToH2Translator.holder_trust(reverse_trusted?: true, reverse_site_id: "site-a") ==
               [reverse_trusted?: true, reverse_site_id: "site-a"]

      assert H1ToH2Translator.holder_trust(reverse_trusted?: false, reverse_site_id: "site-a") ==
               [reverse_trusted?: false]

      assert H1ToH2Translator.holder_trust([]) == [reverse_trusted?: false]
    end
  end

  describe "the site's limits" do
    test "a site's row gives its HTTP/1.1 size and HTTP/2 limit", %{site_id: site_id} do
      :ets.insert(@table, {site_id, 128, 4})

      assert SiteCache.upstream_pool_size(site_id) == 128
      assert SiteCache.upstream_http2_connections(site_id) == 4
      assert SiteCache.upstream_pool_opts(site_id) == [reverse_site_id: site_id, size: 128]
    end

    test "a site without a row has the defaults", %{site_id: site_id} do
      assert SiteCache.upstream_pool_size(site_id) == Defaults.reverse_site_upstream_pool_size()
      assert SiteCache.upstream_http2_connections(site_id) == nil
    end

    test "the holder caps a site's own upstream at the site's limit, else the tenant's",
         %{site_id: site_id} do
      tenant = create_tenant()

      tenant_limit =
        AlterneraProxy.Settings.get_pool_setting(tenant.id, :http2_max_connections_per_host)

      site = [reverse_trusted?: true, reverse_site_id: site_id]

      assert H2ConnectionHolder.max_holders(tenant.id, site) == tenant_limit

      :ets.insert(@table, {site_id, 64, 3})
      assert H2ConnectionHolder.max_holders(tenant.id, site) == 3

      # Not the site's own dial: the tenant's, whatever the site sets.
      assert H2ConnectionHolder.max_holders(tenant.id, reverse_site_id: site_id) == tenant_limit
    end
  end
end
