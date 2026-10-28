defmodule AlterneraProxy.Proxy.ReverseSiteHostnameLimitsTest do
  @moduledoc """
  What one site may claim: a wildcard needs at least two labels after `*.`,
  an address and the application's own hostname are refused (REV-7 of
  `docs/PROXY_SECURITY_REVIEW.md`), and a site holds at most 50 hostnames. A site that already holds more stays
  editable while `hostnames` is left out of the update.
  """
  # async: false — `put_reverse_proxy_feature/1` rewrites the global
  # :alternera_proxy, :features app env, `serve_application_on/1` the
  # endpoint's, and one test sets `PHX_HOST` in the OS environment.
  use AlterneraProxy.DataCase, async: false

  alias AlterneraProxy.Proxy.ReverseSite
  alias AlterneraProxy.Repo
  alias AlterneraProxy.ReverseProxyTestHelpers

  setup do
    ReverseProxyTestHelpers.put_reverse_proxy_feature(true)
    {:ok, tenant: ReverseProxyTestHelpers.create_reverse_tenant!()}
  end

  defp create_site(tenant, hostnames) do
    ReverseSite
    |> Ash.Changeset.for_create(
      :create,
      %{
        name: "site-#{System.unique_integer([:positive])}",
        hostnames: hostnames,
        upstream_scheme: :http,
        upstream_host: "origin.example",
        upstream_port: 8080
      },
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

  defp base, do: "wc-#{System.unique_integer([:positive])}.reverse.test"

  # The test build's endpoint is served on `localhost`, like any installation
  # with no `PHX_HOST`. Gives it a hostname for one test.
  defp serve_application_on(host) do
    endpoint = AlterneraProxyWeb.Endpoint
    config = Application.get_env(:alternera_proxy, endpoint)
    on_exit(fn -> Application.put_env(:alternera_proxy, endpoint, config) end)

    url = config |> Keyword.get(:url, []) |> Keyword.put(:host, host)
    Application.put_env(:alternera_proxy, endpoint, Keyword.put(config, :url, url))
  end

  defp many(count) do
    tag = System.unique_integer([:positive])
    for i <- 1..count, do: "h#{i}-#{tag}.reverse.test"
  end

  describe "wildcard breadth" do
    test "refuses a wildcard with one label after the star", %{tenant: tenant} do
      assert {:error, error} = create_site(tenant, ["*.com"])
      message = AlterneraProxy.ErrorMessage.detailed(error)
      assert message =~ "invalid_hostname"
      assert message =~ "\"*.com\""
      assert message =~ "at least two labels"

      assert {:error, _} = create_site(tenant, ["*.localhost"])
    end

    test "accepts a wildcard with two labels after the star", %{tenant: tenant} do
      assert {:ok, site} = create_site(tenant, ["*.#{base()}"])
      assert site.id
    end

    test "accepts *.co.uk, there is no public suffix list on purpose", %{tenant: tenant} do
      # Only one tenant can hold it installation-wide; the test sandbox is
      # rolled back, so it is free here.
      assert {:ok, _} = create_site(tenant, ["*.co.uk"])
    end

    test "an update refuses a too-broad wildcard", %{tenant: tenant} do
      {:ok, site} = create_site(tenant, [base()])
      assert {:error, _} = update_site(site, %{hostnames: ["*.com"]})
    end

    test "a single label still passes", %{tenant: tenant} do
      assert {:ok, _} = create_site(tenant, ["intranet-#{System.unique_integer([:positive])}"])
    end
  end

  describe "names no site may claim" do
    alias AlterneraProxy.Proxy.ReverseSite.Validations.HostnameSyntax

    test "refuses an IPv4 literal, and any name whose last label is a number",
         %{tenant: tenant} do
      assert {:error, error} = create_site(tenant, ["10.#{:rand.uniform(200)}.1.7"])
      message = AlterneraProxy.ErrorMessage.detailed(error)
      assert message =~ "invalid_hostname"
      assert message =~ "an address is not a hostname"

      assert {:error, _} = create_site(tenant, ["127.1"])
      assert {:error, _} = create_site(tenant, ["8080"])
    end

    test "refuses the hostname the application itself is served on", %{tenant: tenant} do
      serve_application_on("proxy.acme.example")
      own = HostnameSyntax.control_plane_host()
      assert own == "proxy.acme.example"

      assert {:error, error} = create_site(tenant, [String.upcase(own) <> "."])
      message = AlterneraProxy.ErrorMessage.detailed(error)
      assert message =~ "invalid_hostname"
      assert message =~ "reserved"
    end

    test "an update refuses them too", %{tenant: tenant} do
      serve_application_on("proxy.acme.example")
      {:ok, site} = create_site(tenant, [base()])
      assert {:error, _} = update_site(site, %{hostnames: ["192.0.2.1"]})
      assert {:error, _} = update_site(site, %{hostnames: [HostnameSyntax.control_plane_host()]})
    end

    test "a wildcard that covers the application's hostname is reserved as well" do
      own = "proxy.acme.example"

      assert HostnameSyntax.verdict("proxy.acme.example", own) == {:error, :reserved}
      assert HostnameSyntax.verdict("*.acme.example", own) == {:error, :reserved}

      # A name beside it, under it, or a wildcard that does not reach it.
      assert HostnameSyntax.verdict("api.acme.example", own) == :ok
      assert HostnameSyntax.verdict("x.proxy.acme.example", own) == :ok
      assert HostnameSyntax.verdict("*.proxy.acme.example", own) == :ok
      assert HostnameSyntax.verdict("*.other.example", own) == :ok
    end

    # The shared grammar (`HostPattern`, exact and suffix tiers) runs first;
    # every reason the site rules gave before it existed is unchanged.
    test "verdicts keep their reasons with the shared grammar in front" do
      assert HostnameSyntax.verdict("*.com", nil) == {:error, :wildcard_too_broad}
      assert HostnameSyntax.verdict("192.0.2.1", nil) == {:error, :address}
      assert HostnameSyntax.verdict("*.0.2.1", nil) == {:error, :address}

      for hostname <-
            ["api.*.acme.example", "*.*.acme.example", "api-*.acme.example"] ++
              ["acme.example:443", "[::1]", "a..example", "^api\\.example$"] do
        assert HostnameSyntax.verdict(hostname, nil) == {:error, :syntax}, hostname
      end

      assert HostnameSyntax.verdict("api.acme.example", nil) == :ok
      assert HostnameSyntax.verdict("*.acme.example", nil) == :ok
    end

    test "with no application hostname configured nothing is reserved" do
      assert HostnameSyntax.verdict("proxy.acme.example", nil) == :ok
    end

    # An installation with no `PHX_HOST` is served on `localhost`: a name
    # that reaches only the machine itself, and the one the conformance
    # suites and local tools register for their own sites.
    test "an application served on localhost reserves nothing", %{tenant: tenant} do
      serve_application_on("localhost")

      assert HostnameSyntax.control_plane_host() == nil
      assert {:ok, _site} = create_site(tenant, ["localhost"])
    end

    # A release never falls back to `localhost` on its own, so an endpoint on
    # that name with `PHX_HOST` set is an operator's choice (a local tunnel, a
    # port-forward), and the dashboard's cookies live on it.
    test "localhost stays reserved for an operator who set PHX_HOST to it", %{tenant: tenant} do
      serve_application_on("localhost")
      previous = System.get_env("PHX_HOST")
      System.put_env("PHX_HOST", "localhost")

      on_exit(fn ->
        if previous, do: System.put_env("PHX_HOST", previous), else: System.delete_env("PHX_HOST")
      end)

      assert HostnameSyntax.control_plane_host() == "localhost"
      assert {:error, error} = create_site(tenant, ["localhost"])
      assert AlterneraProxy.ErrorMessage.detailed(error) =~ "reserved"
    end
  end

  describe "hostnames per site" do
    test "accepts 50", %{tenant: tenant} do
      assert {:ok, _} = create_site(tenant, many(50))
    end

    test "refuses 51 with a field error on hostnames", %{tenant: tenant} do
      assert {:error, %Ash.Error.Invalid{errors: errors} = error} =
               create_site(tenant, many(51))

      assert [%{field: :hostnames, message: "a site can have at most 50 hostnames"}] = errors

      assert AlterneraProxy.ErrorMessage.detailed(error) =~ "a site can have at most 50 hostnames"
      assert AlterneraProxy.ErrorMessage.human(error) =~ "hostnames: a site can have at most 50"
    end

    test "an update refuses 51", %{tenant: tenant} do
      {:ok, site} = create_site(tenant, [base()])
      assert {:error, %Ash.Error.Invalid{}} = update_site(site, %{hostnames: many(51)})
    end

    test "a site holding 51 stays editable when hostnames is not passed", %{tenant: tenant} do
      {:ok, site} = create_site(tenant, many(50))

      now = DateTime.utc_now()
      extra = "extra-#{System.unique_integer([:positive])}.reverse.test"

      Repo.query!(
        "INSERT INTO reverse_site_hostnames (id, hostname, wildcard, reverse_site_id, tenant_id, inserted_at, updated_at) " <>
          "VALUES ($1, $2, false, $3, $4, $5, $5)",
        [
          Ecto.UUID.dump!(Ash.UUID.generate()),
          extra,
          Ecto.UUID.dump!(site.id),
          Ecto.UUID.dump!(tenant.id),
          now
        ]
      )

      site = Ash.get!(ReverseSite, site.id, tenant: tenant.id, authorize?: false)
      assert {:ok, renamed} = update_site(site, %{name: "renamed"})
      assert renamed.name == "renamed"
    end
  end
end
