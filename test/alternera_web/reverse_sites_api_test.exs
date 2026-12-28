defmodule AlterneraWeb.ReverseSitesApiTest do
  @moduledoc """
  Contract tests for the ReverseSite JSON:API.

  Verifies the API contract from
  specs/026-reverse-proxy-support/contracts/reverse_sites_api.md (T004):

    * CRUD via /api/json/tenants/:tenant_id/reverse-sites
    * enable/disable sub-routes
    * 409 `hostname_taken` on cross-tenant duplicate hostname (never naming
      the owning tenant)
    * 422s: invalid hostname/wildcard syntax, `invalid_certificate_reference`,
      `site_limit_reached`
    * tenant-scoped visibility (another tenant's site is a 404)

  These tests are written TDD-first: they fail (404 on unregistered routes)
  until the ReverseSite resource and its JSON:API routes are implemented.
  """
  use AlterneraWeb.ConnCase, async: true

  setup %{conn: conn} do
    tenant = Alternera.TestHelpers.create_tenant()
    other_tenant = Alternera.TestHelpers.create_tenant()

    admin_user =
      Alternera.TestHelpers.create_user(%{
        is_super_admin: true,
        current_tenant_id: tenant.id
      })

    {:ok, api_key} =
      Alternera.Accounts.ApiKey
      |> Ash.Changeset.for_create(
        :create,
        %{
          user_id: admin_user.id,
          name: "Test API Key",
          role: :super_admin,
          expires_at: DateTime.utc_now() |> DateTime.add(365, :day)
        },
        authorize?: false
      )
      |> Ash.create()

    plaintext_key = api_key.__metadata__[:plaintext_api_key]

    conn =
      conn
      |> put_req_header("authorization", "Bearer #{plaintext_key}")
      |> put_req_header("content-type", "application/vnd.api+json")

    {:ok, conn: conn, tenant: tenant, tenant_id: tenant.id, other_tenant: other_tenant}
  end

  describe "a tenant-bound key whose owner's current tenant is another" do
    # `current_tenant_id` is the tenant the owner last made their default in
    # the browser. The policies compare the site's tenant with it, so a key
    # was refused in its own tenant (the Load Test runner's key was, once its
    # owner's default was System Test).
    setup %{tenant: tenant, other_tenant: other_tenant} do
      user =
        Alternera.TestHelpers.create_user(%{
          is_super_admin: false,
          current_tenant_id: other_tenant.id
        })

      Alternera.TestHelpers.create_membership(user, tenant)
      key = Alternera.TestHelpers.create_api_key(user, tenant, %{role: :tenant_admin})

      key_conn =
        Phoenix.ConnTest.build_conn()
        |> put_req_header("authorization", "Bearer #{key.__metadata__[:plaintext_api_key]}")
        |> put_req_header("content-type", "application/vnd.api+json")

      {:ok, key_conn: key_conn}
    end

    test "works in the key's tenant", %{key_conn: key_conn, tenant_id: tenant_id} do
      site = create_site!(key_conn, tenant_id, %{"hostnames" => [unique_hostname()]})

      # The second request is answered from the key cache.
      assert json = json_response(get(key_conn, sites_path(tenant_id)), 200)
      assert Enum.any?(json["data"], &(&1["id"] == site["data"]["id"]))
    end

    test "is not let into the owner's current tenant", %{
      key_conn: key_conn,
      other_tenant: other_tenant
    } do
      path = sites_path(other_tenant.id)

      assert json_response(get(key_conn, path), 403)

      assert json_response(
               post(key_conn, path, site_params(%{"hostnames" => [unique_hostname()]})),
               403
             )
    end
  end

  describe "hostnames render for a tenant_admin, not just a super admin" do
    # Every other test in this file authenticates with a `:super_admin` key,
    # which takes ReverseSiteHostname's SuperAdminCheck bypass — so the
    # policy real callers hit was never exercised, and the API shipped
    # reporting `hostnames: []` to every tenant-scoped key and tenant admin
    # (found live 2026-08-23 via the conformance suites' own API key).
    setup %{conn: conn, tenant: tenant} do
      user =
        Alternera.TestHelpers.create_user(%{
          is_super_admin: false,
          current_tenant_id: tenant.id
        })

      {:ok, api_key} =
        Alternera.Accounts.ApiKey
        |> Ash.Changeset.for_create(
          :create,
          %{
            user_id: user.id,
            name: "Tenant Admin Key",
            role: :tenant_admin,
            tenant_id: tenant.id,
            expires_at: DateTime.utc_now() |> DateTime.add(365, :day)
          },
          authorize?: false
        )
        |> Ash.create()

      tenant_conn =
        Phoenix.ConnTest.build_conn()
        |> put_req_header("authorization", "Bearer #{api_key.__metadata__[:plaintext_api_key]}")
        |> put_req_header("content-type", "application/vnd.api+json")

      {:ok, tenant_conn: tenant_conn, admin_conn: conn}
    end

    test "index includes them", %{
      admin_conn: admin_conn,
      tenant_conn: tenant_conn,
      tenant_id: tenant_id
    } do
      hostname = unique_hostname()
      site = create_site!(admin_conn, tenant_id, %{"hostnames" => [hostname]})

      conn = get(tenant_conn, sites_path(tenant_id))
      assert json = json_response(conn, 200)

      listed = Enum.find(json["data"], &(&1["id"] == site["data"]["id"]))
      assert listed, "the tenant_admin could not see the site at all"

      assert hostname in extract_hostnames(listed),
             "hostnames came back as #{inspect(extract_hostnames(listed))} — the aggregate is " <>
               "not authorized for this actor, so the site reads as claiming no hostname"
    end

    test "show includes them", %{
      admin_conn: admin_conn,
      tenant_conn: tenant_conn,
      tenant_id: tenant_id
    } do
      hostname = unique_hostname()
      site = create_site!(admin_conn, tenant_id, %{"hostnames" => [hostname]})

      conn = get(tenant_conn, site_path(tenant_id, site["data"]["id"]))
      assert json = json_response(conn, 200)

      assert hostname in extract_hostnames(json["data"])
    end

    test "another tenant's hostnames are still not visible", %{
      admin_conn: admin_conn,
      tenant_conn: tenant_conn,
      tenant_id: tenant_id,
      other_tenant: other_tenant
    } do
      # The parent site's own policies are what scope visibility; loading the
      # aggregate must not widen it.
      mine = create_site!(admin_conn, tenant_id, %{"hostnames" => [unique_hostname()]})
      theirs = create_site!(admin_conn, other_tenant.id, %{"hostnames" => [unique_hostname()]})

      conn = get(tenant_conn, sites_path(tenant_id))
      assert json = json_response(conn, 200)

      ids = Enum.map(json["data"], & &1["id"])
      assert mine["data"]["id"] in ids
      refute theirs["data"]["id"] in ids
    end
  end

  describe "GET /api/json/tenants/:tenant_id/reverse-sites (index)" do
    test "lists the tenant's sites including hostnames", %{conn: conn, tenant_id: tenant_id} do
      hostname_a = unique_hostname()
      hostname_b = unique_hostname()
      site_a = create_site!(conn, tenant_id, %{"hostnames" => [hostname_a]})
      site_b = create_site!(conn, tenant_id, %{"hostnames" => [hostname_b]})

      conn = get(conn, sites_path(tenant_id))

      assert json = json_response(conn, 200)
      ids = Enum.map(json["data"], & &1["id"])
      assert site_a["data"]["id"] in ids
      assert site_b["data"]["id"] in ids

      listed_a = Enum.find(json["data"], &(&1["id"] == site_a["data"]["id"]))
      assert hostname_a in extract_hostnames(listed_a)
    end

    test "does not include another tenant's sites", %{
      conn: conn,
      tenant_id: tenant_id,
      other_tenant: other_tenant
    } do
      other_site = create_site!(conn, other_tenant.id, %{"hostnames" => [unique_hostname()]})

      conn = get(conn, sites_path(tenant_id))

      assert json = json_response(conn, 200)
      refute other_site["data"]["id"] in Enum.map(json["data"], & &1["id"])
    end
  end

  describe "GET /api/json/tenants/:tenant_id/reverse-sites/:id" do
    test "returns the site", %{conn: conn, tenant_id: tenant_id} do
      hostname = unique_hostname()
      site = create_site!(conn, tenant_id, %{"hostnames" => [hostname]})
      site_id = site["data"]["id"]

      conn = get(conn, site_path(tenant_id, site_id))

      assert json = json_response(conn, 200)
      assert json["data"]["id"] == site_id
      assert json["data"]["attributes"]["upstream_host"] == "origin.example"
      assert json["data"]["attributes"]["upstream_port"] == 8080
    end

    test "returns 404 for another tenant's site (tenant-scoped visibility)", %{
      conn: conn,
      tenant_id: tenant_id,
      other_tenant: other_tenant
    } do
      other_site = create_site!(conn, other_tenant.id, %{"hostnames" => [unique_hostname()]})

      conn = get(conn, site_path(tenant_id, other_site["data"]["id"]))

      assert json_response(conn, 404)
    end

    test "returns 404 for an unknown id", %{conn: conn, tenant_id: tenant_id} do
      conn = get(conn, site_path(tenant_id, Ecto.UUID.generate()))

      assert json_response(conn, 404)
    end
  end

  describe "POST /api/json/tenants/:tenant_id/reverse-sites" do
    test "creates a site with the contract payload", %{conn: conn, tenant_id: tenant_id} do
      exact = unique_hostname()
      wildcard = "*.#{exact}"

      conn =
        post(
          conn,
          sites_path(tenant_id),
          site_params(%{"name" => "acme-prod-api", "hostnames" => [exact, wildcard]})
        )

      assert json = json_response(conn, 201)
      attrs = json["data"]["attributes"]
      assert json["data"]["id"]
      assert attrs["name"] == "acme-prod-api"
      assert attrs["upstream_scheme"] == "http"
      assert attrs["upstream_host"] == "origin.example"
      assert attrs["upstream_port"] == 8080
      assert attrs["host_header_policy"] == "preserve"
      assert attrs["forward_headers"] == true
      assert attrs["enabled"] == true

      hostnames = extract_hostnames(json["data"])
      assert exact in hostnames
      assert wildcard in hostnames
    end

    test "returns 409 hostname_taken on cross-tenant duplicate without naming the owning tenant",
         %{conn: conn, tenant_id: tenant_id, other_tenant: other_tenant} do
      hostname = unique_hostname()
      _other_site = create_site!(conn, other_tenant.id, %{"hostnames" => [hostname]})

      conn = post(conn, sites_path(tenant_id), site_params(%{"hostnames" => [hostname]}))

      assert json = json_response(conn, 409)
      assert_error_code(json, "hostname_taken")

      body = Jason.encode!(json)
      # The error names the hostname, but must never disclose the owning tenant.
      assert body =~ hostname
      refute body =~ other_tenant.id
      refute body =~ other_tenant.name
    end

    test "returns 409 hostname_taken when a literal collides with another tenant's wildcard",
         %{conn: conn, tenant_id: tenant_id, other_tenant: other_tenant} do
      base = unique_hostname()
      _wildcard_site = create_site!(conn, other_tenant.id, %{"hostnames" => ["*.#{base}"]})

      # A literal covered by the existing wildcard must not be claimable — else
      # SiteCache's exact-before-wildcard resolution would let it hijack the
      # wildcard owner's traffic.
      conn = post(conn, sites_path(tenant_id), site_params(%{"hostnames" => ["sub.#{base}"]}))

      assert json = json_response(conn, 409)
      assert_error_code(json, "hostname_taken")
      refute Jason.encode!(json) =~ other_tenant.id
    end

    test "returns 409 hostname_taken when a wildcard collides with another tenant's literal",
         %{conn: conn, tenant_id: tenant_id, other_tenant: other_tenant} do
      base = unique_hostname()
      _literal_site = create_site!(conn, other_tenant.id, %{"hostnames" => ["sub.#{base}"]})

      conn = post(conn, sites_path(tenant_id), site_params(%{"hostnames" => ["*.#{base}"]}))

      assert json = json_response(conn, 409)
      assert_error_code(json, "hostname_taken")
      refute Jason.encode!(json) =~ other_tenant.id
    end

    test "returns 409 hostname_taken when nested wildcards overlap across tenants",
         %{conn: conn, tenant_id: tenant_id, other_tenant: other_tenant} do
      base = unique_hostname()
      _wide_site = create_site!(conn, other_tenant.id, %{"hostnames" => ["*.#{base}"]})

      # `*.deep.base` claims a subset of the traffic `*.base` already owns —
      # SiteCache resolution would let whichever matches first shadow the other.
      conn = post(conn, sites_path(tenant_id), site_params(%{"hostnames" => ["*.deep.#{base}"]}))

      assert json = json_response(conn, 409)
      assert_error_code(json, "hostname_taken")
      refute Jason.encode!(json) =~ other_tenant.id
    end

    test "returns 422 for a hostname over the RFC 1035 253-octet bound",
         %{conn: conn, tenant_id: tenant_id} do
      # Every label is individually valid; only the total length is not.
      too_long = List.duplicate("a234567890", 26) |> Enum.join(".")
      assert byte_size(too_long) > 253

      conn = post(conn, sites_path(tenant_id), site_params(%{"hostnames" => [too_long]}))

      assert json = json_response(conn, 422)
      assert json["errors"] != []
    end

    test "returns 422 for invalid hostname syntax", %{conn: conn, tenant_id: tenant_id} do
      conn =
        post(conn, sites_path(tenant_id), site_params(%{"hostnames" => ["bad host!.example"]}))

      assert json = json_response(conn, 422)
      assert json["errors"] != []
    end

    test "returns 422 for invalid wildcard syntax", %{conn: conn, tenant_id: tenant_id} do
      # Wildcard is only valid as the leftmost label.
      conn =
        post(conn, sites_path(tenant_id), site_params(%{"hostnames" => ["api.*.acme.example"]}))

      assert json = json_response(conn, 422)
      assert json["errors"] != []
    end

    test "returns 422 invalid_hostname for a wildcard with one label after the star", %{
      conn: conn,
      tenant_id: tenant_id
    } do
      conn = post(conn, sites_path(tenant_id), site_params(%{"hostnames" => ["*.com"]}))

      assert %{"errors" => [error]} = json_response(conn, 422)
      assert error["code"] == "invalid_hostname"
      assert error["detail"] =~ "a wildcard needs at least two labels after `*.`"
    end

    test "returns 400 invalid_argument on hostnames over 50 hostnames", %{
      conn: conn,
      tenant_id: tenant_id
    } do
      tag = System.unique_integer([:positive])
      hostnames = for i <- 1..51, do: "h#{i}-#{tag}.reverse.test"
      conn = post(conn, sites_path(tenant_id), site_params(%{"hostnames" => hostnames}))

      # An argument error, which AshJsonApi renders as 400 invalid_argument.
      assert %{"errors" => [error]} = json_response(conn, 400)
      assert error["code"] == "invalid_argument"
      assert error["source"]["pointer"] == "/data/attributes/hostnames"
      assert error["detail"] == "a site can have at most 50 hostnames"
    end

    test "returns 422 invalid_certificate_reference for a missing certificate", %{
      conn: conn,
      tenant_id: tenant_id
    } do
      conn =
        post(
          conn,
          sites_path(tenant_id),
          site_params(%{
            "hostnames" => [unique_hostname()],
            "server_certificate_id" => Ecto.UUID.generate()
          })
        )

      assert json = json_response(conn, 422)
      assert_error_code(json, "invalid_certificate_reference")
    end

    test "returns 422 invalid_certificate_reference for another tenant's certificate", %{
      conn: conn,
      tenant_id: tenant_id,
      other_tenant: other_tenant
    } do
      other_cert_id = create_server_certificate!(conn, other_tenant.id)

      conn =
        post(
          conn,
          sites_path(tenant_id),
          site_params(%{
            "hostnames" => [unique_hostname()],
            "server_certificate_id" => other_cert_id
          })
        )

      assert json = json_response(conn, 422)
      assert_error_code(json, "invalid_certificate_reference")
    end

    test "returns 422 site_limit_reached when exceeding max_reverse_sites", %{
      conn: conn,
      tenant_id: tenant_id
    } do
      set_max_reverse_sites!(tenant_id, 1)

      _first = create_site!(conn, tenant_id, %{"hostnames" => [unique_hostname()]})

      conn = post(conn, sites_path(tenant_id), site_params(%{"hostnames" => [unique_hostname()]}))

      assert json = json_response(conn, 422)
      assert_error_code(json, "site_limit_reached")
      # The limit is included in the error.
      assert Jason.encode!(json["errors"]) =~ "1"
    end
  end

  describe "PATCH /api/json/tenants/:tenant_id/reverse-sites/:id" do
    test "updates a site with the same accepted fields as create", %{
      conn: conn,
      tenant_id: tenant_id
    } do
      site = create_site!(conn, tenant_id, %{"hostnames" => [unique_hostname()]})
      site_id = site["data"]["id"]

      params = %{
        "data" => %{
          "type" => "reverse_site",
          "id" => site_id,
          "attributes" => %{
            "name" => "renamed-site",
            "upstream_port" => 9090,
            "host_header_policy" => "rewrite"
          }
        }
      }

      conn = patch(conn, site_path(tenant_id, site_id), params)

      assert json = json_response(conn, 200)
      assert json["data"]["attributes"]["name"] == "renamed-site"
      assert json["data"]["attributes"]["upstream_port"] == 9090
      assert json["data"]["attributes"]["host_header_policy"] == "rewrite"
    end
  end

  describe "accept_draft_calls" do
    test "is shown, and an API key turns it off but not on", %{
      conn: conn,
      tenant: tenant,
      tenant_id: tenant_id
    } do
      site = create_site!(conn, tenant_id, %{})
      id = site["data"]["id"]
      assert site["data"]["attributes"]["accept_draft_calls"] == false

      put = fn value ->
        patch(conn, site_path(tenant_id, id), %{
          "data" => %{
            "type" => "reverse_site",
            "id" => id,
            "attributes" => %{"accept_draft_calls" => value}
          }
        })
      end

      assert json_response(put.(true), 403)
      params = site_params(%{"accept_draft_calls" => true})
      assert json_response(post(conn, sites_path(tenant_id), params), 403)

      admin = Alternera.SpecsFixtures.member(tenant, "tenant_admin")

      Alternera.Proxy.ReverseSite
      |> Ash.get!(id, tenant: tenant_id, authorize?: false)
      |> Ash.Changeset.for_update(:update, %{accept_draft_calls: true}, actor: admin)
      |> Ash.update!(tenant: tenant_id)

      shown = json_response(get(conn, site_path(tenant_id, id)), 200)
      assert shown["data"]["attributes"]["accept_draft_calls"] == true
      off = json_response(put.(false), 200)
      assert off["data"]["attributes"]["accept_draft_calls"] == false
    end
  end

  describe "PATCH /:id/enable and /:id/disable" do
    test "disable then enable toggles the site switch", %{conn: conn, tenant_id: tenant_id} do
      site = create_site!(conn, tenant_id, %{"hostnames" => [unique_hostname()]})
      site_id = site["data"]["id"]
      assert site["data"]["attributes"]["enabled"] == true

      toggle_params = %{
        "data" => %{"type" => "reverse_site", "id" => site_id, "attributes" => %{}}
      }

      disable_conn = patch(conn, site_path(tenant_id, site_id) <> "/disable", toggle_params)
      assert disabled = json_response(disable_conn, 200)
      assert disabled["data"]["attributes"]["enabled"] == false

      enable_conn = patch(conn, site_path(tenant_id, site_id) <> "/enable", toggle_params)
      assert enabled = json_response(enable_conn, 200)
      assert enabled["data"]["attributes"]["enabled"] == true
    end
  end

  describe "DELETE /api/json/tenants/:tenant_id/reverse-sites/:id" do
    test "deletes a site", %{conn: conn, tenant_id: tenant_id} do
      site = create_site!(conn, tenant_id, %{"hostnames" => [unique_hostname()]})
      site_id = site["data"]["id"]

      delete_conn = delete(conn, site_path(tenant_id, site_id))
      assert json = json_response(delete_conn, 200)
      assert json["data"]["id"] == site_id

      get_conn = get(conn, site_path(tenant_id, site_id))
      assert json_response(get_conn, 404)
    end

    test "returns 404 when deleting another tenant's site", %{
      conn: conn,
      tenant_id: tenant_id,
      other_tenant: other_tenant
    } do
      other_site = create_site!(conn, other_tenant.id, %{"hostnames" => [unique_hostname()]})

      conn = delete(conn, site_path(tenant_id, other_site["data"]["id"]))

      assert json_response(conn, 404)
    end
  end

  # ---------------------------------------------------------------------------
  # Private helpers
  # ---------------------------------------------------------------------------

  defp sites_path(tenant_id), do: "/api/json/tenants/#{tenant_id}/reverse-sites"
  defp site_path(tenant_id, id), do: "#{sites_path(tenant_id)}/#{id}"

  defp unique_hostname do
    "api-#{System.unique_integer([:positive])}.acme.example"
  end

  defp site_params(attr_overrides) do
    attributes =
      Map.merge(
        %{
          "name" => "site-#{System.unique_integer([:positive])}",
          "hostnames" => [unique_hostname()],
          "upstream_scheme" => "http",
          "upstream_host" => "origin.example",
          "upstream_port" => 8080,
          "host_header_policy" => "preserve",
          "forward_headers" => true
        },
        attr_overrides
      )

    %{"data" => %{"type" => "reverse_site", "attributes" => attributes}}
  end

  defp create_site!(conn, tenant_id, attr_overrides) do
    conn = post(conn, sites_path(tenant_id), site_params(attr_overrides))
    json_response(conn, 201)
  end

  # Hostnames may be rendered as a list of strings or a list of hostname
  # objects — the contract only requires that the index/get include them.
  defp extract_hostnames(%{"attributes" => attrs} = _resource) do
    (attrs["hostnames"] || [])
    |> Enum.map(fn
      hostname when is_binary(hostname) -> hostname
      %{"hostname" => hostname} -> hostname
    end)
  end

  defp assert_error_code(json, code) do
    errors = json["errors"] || []

    assert Enum.any?(errors, fn error -> error["code"] == code end),
           "expected an error with code #{inspect(code)}, got: #{inspect(errors)}"
  end

  defp set_max_reverse_sites!(tenant_id, limit) do
    Alternera.Accounts.Tenant
    |> Ash.get!(tenant_id, authorize?: false)
    |> Ash.Changeset.for_update(:update_reverse_proxy, %{max_reverse_sites: limit},
      authorize?: false
    )
    |> Ash.update!(authorize?: false)
  end

  # Uploads a server certificate for the given tenant via the API and returns
  # its id. Used to prove cross-tenant certificate references are refused.
  defp create_server_certificate!(conn, tenant_id) do
    %{cert_pem: cert_pem, key_pem: key_pem} = generate_cert_material()

    params = %{
      "data" => %{
        "type" => "server_certificate",
        "attributes" => %{
          "name" => "cert-#{System.unique_integer([:positive])}",
          "cert_pem" => cert_pem,
          "key_pem" => key_pem
        }
      }
    }

    conn = post(conn, "/api/json/tenants/#{tenant_id}/server-certificates", params)
    json = json_response(conn, 201)
    json["data"]["id"]
  end

  defp generate_cert_material do
    today = Date.utc_today()

    suite =
      :public_key.pkix_test_data(%{
        root: [{:key, {:rsa, 2048, 65_537}}],
        peer: [
          {:key, {:rsa, 2048, 65_537}},
          # Start YESTERDAY: `pkix_test_data` stamps a bare date tuple at
          # 13:00:00 UTC, so a window opening "today" is not-yet-valid for
          # every run before 13:00 UTC and the create action refuses it.
          {:validity, {Date.to_erl(Date.add(today, -1)), Date.to_erl(Date.add(today, 365))}},
          {:extensions, [{:Extension, {2, 5, 29, 17}, false, [dNSName: ~c"cert.acme.example"]}]}
        ]
      })

    {key_type, key_der} = suite[:key]

    %{
      cert_pem: :public_key.pem_encode([{:Certificate, suite[:cert], :not_encrypted}]),
      key_pem: :public_key.pem_encode([{key_type, key_der, :not_encrypted}])
    }
  end
end
