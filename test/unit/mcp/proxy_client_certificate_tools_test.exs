defmodule AlterneraProxy.Mcp.ProxyClientCertificateToolsTest do
  @moduledoc """
  T004 — MCP contract test for the five proxy client certificate tools
  (specs/029-secure-forward-proxy/contracts/proxy_client_certificates_api.md):

    * `list_proxy_client_certs`   → `%{proxy_client_certificates: [formatted…]}`
    * `create_proxy_client_cert`  → formatted cert (fingerprint_sha256 lowercase
      hex; formatter never emits `cert_pem`); errors render as
      `<snake_case_code>: <message>` via `describe_error/1`
    * `delete_proxy_client_cert`  → `%{deleted: true}`
    * `activate_proxy_client_cert` / `deactivate_proxy_client_cert`
      → formatted cert with the flipped `active` flag

  Plus the `update_proxy_user` extension (existing tool in `Mcp.AdminTools`)
  carrying the unified auth model's `auth_methods` / `auth_match` arguments
  (Phase 3.5b amendment — formerly `require_credentials_with_cert`).

  MCP tools are plain Ash generic actions authorized by
  `AlterneraProxy.Checks.ApiKeyRole` (actor-metadata role check), so a
  lightweight plain-map actor is sufficient — same approach as
  `AlterneraProxy.Mcp.ClientCertificateToolsTest` (028). Reads allow
  tenant_admin/test_admin/log_viewer; writes are tenant_admin only.

  Written TDD-first (RED): fails until the 029 implementation adds
  `SSL.ProxyClientCertificate` and the actions to
  `AlterneraProxy.Mcp.CertificateTools`.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Accounts.ProxyUser
  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Mcp.AdminTools
  alias AlterneraProxy.Mcp.CertificateTools
  alias AlterneraProxy.Test.MtlsFixtures
  alias AlterneraProxy.TestHelpers

  # Contract "Response resource fields" — mirrored by the MCP formatter.
  @formatted_fields [
    :id,
    :name,
    :description,
    :subject,
    :serial_number,
    :fingerprint_sha256,
    :valid_from,
    :valid_until,
    :active,
    :proxy_user_id,
    :inserted_at,
    :updated_at
  ]

  setup do
    # Writes are gated on the :secure_ingress license feature. The override is
    # scoped to this test process (and anything it spawns), so async stays safe.
    global = Application.get_env(:alternera_proxy, :features, %{})
    Licensing.put_test_override(:features, Map.put(global, :secure_ingress, true))

    fx = MtlsFixtures.fixtures()
    tenant = TestHelpers.create_tenant()
    proxy_user = TestHelpers.create_proxy_user(tenant)

    {:ok, fx: fx, tenant: tenant, proxy_user: proxy_user}
  end

  defp actor(tenant, role), do: TestHelpers.member_with_key(tenant, role)

  defp run(action, args, tenant, role, resource \\ CertificateTools) do
    resource
    |> Ash.ActionInput.for_action(action, args, actor: actor(tenant, role), tenant: tenant.id)
    |> Ash.run_action()
  end

  defp valid_args(fx, proxy_user, overrides) do
    Map.merge(
      %{
        name: "mcp-access-cert",
        cert_pem: fx.client.cert_pem,
        proxy_user_id: proxy_user.id
      },
      overrides
    )
  end

  # Registration for tests exercising list/delete/activate — goes through the
  # create tool because that is the only registration surface under test at
  # this layer (the resource is also new in 029).
  defp create_cert!(tenant, fx, proxy_user, overrides \\ %{}) do
    {:ok, cert} =
      run(:create_proxy_client_cert, valid_args(fx, proxy_user, overrides), tenant, :tenant_admin)

    cert
  end

  defp refute_cert_pem(cert_map) when is_map(cert_map) do
    refute Map.has_key?(cert_map, :cert_pem),
           "formatter must never emit :cert_pem, got keys: #{inspect(Map.keys(cert_map))}"

    refute Map.has_key?(cert_map, "cert_pem")
  end

  # The whole error rendered as text, however the tool chose to wrap it.
  defp error_text(error) do
    message =
      if is_exception(error) do
        Exception.message(error)
      else
        ""
      end

    message <> " " <> inspect(error, limit: :infinity, printable_limit: :infinity)
  end

  describe "list_proxy_client_certs" do
    test "returns formatted certs for the tenant's registrations", %{
      tenant: tenant,
      fx: fx,
      proxy_user: proxy_user
    } do
      _a = create_cert!(tenant, fx, proxy_user, %{name: "cert-a"})

      _b =
        create_cert!(tenant, fx, proxy_user, %{
          name: "cert-b",
          cert_pem: MtlsFixtures.stranger_client().cert_pem
        })

      assert {:ok, %{proxy_client_certificates: certs}} =
               run(:list_proxy_client_certs, %{}, tenant, :tenant_admin)

      assert length(certs) == 2
      assert Enum.sort(Enum.map(certs, & &1.name)) == ["cert-a", "cert-b"]

      for cert <- certs do
        for field <- @formatted_fields do
          assert Map.has_key?(cert, field),
                 "expected #{inspect(field)} in list entry: #{inspect(Map.keys(cert))}"
        end

        refute_cert_pem(cert)
      end
    end

    test "readable by every authenticated role", %{
      tenant: tenant,
      fx: fx,
      proxy_user: proxy_user
    } do
      _cert = create_cert!(tenant, fx, proxy_user)

      for role <- [:tenant_admin, :test_admin, :log_viewer] do
        assert {:ok, %{proxy_client_certificates: [_]}} =
                 run(:list_proxy_client_certs, %{}, tenant, role)
      end
    end

    test "does not see another tenant's certificates", %{
      tenant: tenant,
      fx: fx,
      proxy_user: proxy_user
    } do
      _cert = create_cert!(tenant, fx, proxy_user)
      other_tenant = TestHelpers.create_tenant()

      assert {:ok, %{proxy_client_certificates: []}} =
               run(:list_proxy_client_certs, %{}, other_tenant, :tenant_admin)
    end
  end

  describe "create_proxy_client_cert — happy path" do
    test "returns the formatted cert incl. lowercase-hex fingerprint", %{
      tenant: tenant,
      fx: fx,
      proxy_user: proxy_user
    } do
      args = valid_args(fx, proxy_user, %{description: "acme ingest access"})

      assert {:ok, result} = run(:create_proxy_client_cert, args, tenant, :tenant_admin)

      assert result.name == "mcp-access-cert"
      assert result.description == "acme ingest access"
      assert result.fingerprint_sha256 == fx.client.fingerprint_sha256
      assert result.fingerprint_sha256 == String.downcase(result.fingerprint_sha256)
      assert result.fingerprint_sha256 =~ ~r/\A[0-9a-f]{64}\z/
      assert result.proxy_user_id == proxy_user.id
      assert result.active == true
      assert %DateTime{} = result.valid_from
      assert %DateTime{} = result.valid_until

      refute_cert_pem(result)

      # And it is visible through the list tool.
      assert {:ok, %{proxy_client_certificates: [listed]}} =
               run(:list_proxy_client_certs, %{}, tenant, :tenant_admin)

      assert listed.id == result.id
    end
  end

  describe "licensing — writes require :secure_ingress" do
    setup %{tenant: tenant, fx: fx, proxy_user: proxy_user} do
      # A cert to aim the delete/activate/deactivate tools at, registered
      # while the feature is still licensed.
      {:ok, cert} =
        run(:create_proxy_client_cert, valid_args(fx, proxy_user, %{}), tenant, :tenant_admin)

      # Now revoke the license for the rest of the test.
      global = Application.get_env(:alternera_proxy, :features, %{})
      Licensing.put_test_override(:features, Map.put(global, :secure_ingress, false))

      {:ok, cert: cert}
    end

    test "every write tool is refused, while reads still work", ctx do
      # These tools run with authorize?: false, so the resource's own
      # FeatureEnabled policy never fires — without an explicit gate the MCP
      # surface would happily mint access certificates on an installation
      # where JSON:API answers 403.
      writes = [
        {:create_proxy_client_cert, valid_args(ctx.fx, ctx.proxy_user, %{})},
        {:generate_proxy_client_cert,
         %{name: "unlicensed-gen", proxy_user_id: ctx.proxy_user.id}},
        {:delete_proxy_client_cert, %{certificate_id: ctx.cert.id}},
        {:activate_proxy_client_cert, %{certificate_id: ctx.cert.id}},
        {:deactivate_proxy_client_cert, %{certificate_id: ctx.cert.id}}
      ]

      for {tool, args} <- writes do
        assert {:error, error} = run(tool, args, ctx.tenant, :tenant_admin),
               "#{tool} must be refused without the :secure_ingress license"

        assert error_text(error) =~ "license",
               "#{tool} should say a license is required, got: #{error_text(error)}"
      end

      # Reading is not gated — an unlicensed installation can still see what
      # it registered while licensed.
      assert {:ok, %{proxy_client_certificates: [_ | _]}} =
               run(:list_proxy_client_certs, %{}, ctx.tenant, :tenant_admin)
    end
  end

  describe "create_proxy_client_cert — error rendering (describe_error/1)" do
    test "a bad PEM renders as `invalid_pem: <message>`", %{
      tenant: tenant,
      fx: fx,
      proxy_user: proxy_user
    } do
      args = valid_args(fx, proxy_user, %{cert_pem: "not a certificate"})

      assert {:error, error} = run(:create_proxy_client_cert, args, tenant, :tenant_admin)

      text = error_text(error)

      assert text =~ ~r/invalid_pem: \S/,
             "expected `invalid_pem: <message>` in: #{text}"
    end
  end

  describe "generate_proxy_client_cert" do
    test "returns the formatted cert plus cert_pem and one-time private_key_pem", %{
      tenant: tenant,
      proxy_user: proxy_user
    } do
      args = %{name: "generated-access", proxy_user_id: proxy_user.id, validity_days: 30}

      assert {:ok, result} = run(:generate_proxy_client_cert, args, tenant, :tenant_admin)

      assert result.name == "generated-access"
      assert result.proxy_user_id == proxy_user.id
      assert result.active == true
      assert result.fingerprint_sha256 =~ ~r/\A[0-9a-f]{64}\z/

      assert result.cert_pem =~ "BEGIN CERTIFICATE"
      assert result.private_key_pem =~ "PRIVATE KEY"

      # ~30 days of validity as requested.
      days = DateTime.diff(result.valid_until, DateTime.utc_now(), :day)
      assert days in 29..30

      # The key was returned ONCE — list output stays PEM-free.
      assert {:ok, %{proxy_client_certificates: [listed]}} =
               run(:list_proxy_client_certs, %{}, tenant, :tenant_admin)

      assert listed.id == result.id
      refute_cert_pem(listed)
      refute Map.has_key?(listed, :private_key_pem)
    end

    test "write-role only; invalid validity_days is refused", %{
      tenant: tenant,
      proxy_user: proxy_user
    } do
      for role <- [:test_admin, :log_viewer] do
        assert {:error, %Ash.Error.Forbidden{}} =
                 run(
                   :generate_proxy_client_cert,
                   %{name: "nope", proxy_user_id: proxy_user.id},
                   tenant,
                   role
                 )
      end

      assert {:error, _} =
               run(
                 :generate_proxy_client_cert,
                 %{name: "bad-days", proxy_user_id: proxy_user.id, validity_days: 0},
                 tenant,
                 :tenant_admin
               )

      assert {:ok, %{proxy_client_certificates: []}} =
               run(:list_proxy_client_certs, %{}, tenant, :tenant_admin)
    end
  end

  describe "delete_proxy_client_cert" do
    test "tenant_admin deletes; the certificate is gone from the list", %{
      tenant: tenant,
      fx: fx,
      proxy_user: proxy_user
    } do
      cert = create_cert!(tenant, fx, proxy_user)

      assert {:ok, %{deleted: true}} =
               run(:delete_proxy_client_cert, %{certificate_id: cert.id}, tenant, :tenant_admin)

      assert {:ok, %{proxy_client_certificates: []}} =
               run(:list_proxy_client_certs, %{}, tenant, :tenant_admin)
    end

    test "unknown id → error", %{tenant: tenant} do
      assert {:error, _} =
               run(
                 :delete_proxy_client_cert,
                 %{certificate_id: Ash.UUID.generate()},
                 tenant,
                 :tenant_admin
               )
    end
  end

  describe "activate / deactivate_proxy_client_cert" do
    test "deactivate then activate flips the active flag", %{
      tenant: tenant,
      fx: fx,
      proxy_user: proxy_user
    } do
      cert = create_cert!(tenant, fx, proxy_user)
      assert cert.active == true

      assert {:ok, deactivated} =
               run(
                 :deactivate_proxy_client_cert,
                 %{certificate_id: cert.id},
                 tenant,
                 :tenant_admin
               )

      assert deactivated.active == false
      refute_cert_pem(deactivated)

      assert {:ok, activated} =
               run(:activate_proxy_client_cert, %{certificate_id: cert.id}, tenant, :tenant_admin)

      assert activated.active == true
      refute_cert_pem(activated)
    end

    test "unknown id → error", %{tenant: tenant} do
      for action <- [:activate_proxy_client_cert, :deactivate_proxy_client_cert] do
        assert {:error, _} =
                 run(action, %{certificate_id: Ash.UUID.generate()}, tenant, :tenant_admin)
      end
    end
  end

  describe "policy enforcement (role matrix)" do
    test "write tools are denied for test_admin and log_viewer", %{
      tenant: tenant,
      fx: fx,
      proxy_user: proxy_user
    } do
      cert = create_cert!(tenant, fx, proxy_user)

      for role <- [:test_admin, :log_viewer] do
        assert {:error, %Ash.Error.Forbidden{}} =
                 run(
                   :create_proxy_client_cert,
                   valid_args(fx, proxy_user, %{
                     name: "nope-#{role}",
                     cert_pem: MtlsFixtures.stranger_client().cert_pem
                   }),
                   tenant,
                   role
                 )

        assert {:error, %Ash.Error.Forbidden{}} =
                 run(:delete_proxy_client_cert, %{certificate_id: cert.id}, tenant, role)

        assert {:error, %Ash.Error.Forbidden{}} =
                 run(:activate_proxy_client_cert, %{certificate_id: cert.id}, tenant, role)

        assert {:error, %Ash.Error.Forbidden{}} =
                 run(:deactivate_proxy_client_cert, %{certificate_id: cert.id}, tenant, role)
      end

      # Nothing was mutated by the denied calls.
      assert {:ok, %{proxy_client_certificates: [%{active: true}]}} =
               run(:list_proxy_client_certs, %{}, tenant, :tenant_admin)
    end
  end

  describe "update_proxy_user carries auth_methods / auth_match" do
    test "tenant_admin sets cert+password require-all and it is persisted", %{
      tenant: tenant,
      proxy_user: proxy_user
    } do
      assert {:ok, result} =
               run(
                 :update_proxy_user,
                 %{
                   proxy_user_id: proxy_user.id,
                   auth_methods: [:password, :client_cert],
                   auth_match: :all
                 },
                 tenant,
                 :tenant_admin,
                 AdminTools
               )

      assert Enum.sort(result.auth_methods) == ["client_cert", "password"]
      assert result.auth_match == "all"

      reloaded = Ash.get!(ProxyUser, proxy_user.id, tenant: tenant.id, authorize?: false)
      assert Enum.sort(reloaded.auth_methods) == [:client_cert, :password]
      assert reloaded.auth_match == :all

      # And back to the default password-only OR policy.
      assert {:ok, %{auth_methods: ["password"], auth_match: "any"}} =
               run(
                 :update_proxy_user,
                 %{proxy_user_id: proxy_user.id, auth_methods: [:password], auth_match: :any},
                 tenant,
                 :tenant_admin,
                 AdminTools
               )

      reloaded = Ash.get!(ProxyUser, proxy_user.id, tenant: tenant.id, authorize?: false)
      assert reloaded.auth_methods == [:password]
      assert reloaded.auth_match == :any
    end

    test "enabling password on a password-less user mints and returns a password once", %{
      tenant: tenant
    } do
      ip_user =
        AlterneraProxy.TestHelpers.create_proxy_user(tenant, %{
          auth_methods: [:ip],
          auth_match: :any
        })

      assert {:ok, result} =
               run(
                 :update_proxy_user,
                 %{proxy_user_id: ip_user.id, auth_methods: [:password, :ip], auth_match: :any},
                 tenant,
                 :tenant_admin,
                 AdminTools
               )

      assert is_binary(result.password) and byte_size(result.password) > 0

      # A follow-up update that keeps password enabled does NOT rotate or
      # re-surface the password.
      assert {:ok, result2} =
               run(
                 :update_proxy_user,
                 %{proxy_user_id: ip_user.id, display_name: "still password"},
                 tenant,
                 :tenant_admin,
                 AdminTools
               )

      refute Map.has_key?(result2, :password)
    end
  end
end
