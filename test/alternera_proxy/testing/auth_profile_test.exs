defmodule AlterneraProxy.Testing.AuthProfileTest do
  @moduledoc """
  Resource tests for `AuthProfile` (025): admin-only writes (stricter than
  Variable), member reads, cross-tenant isolation, partial-unique host pattern,
  host-pattern + grant-conditional validation, secret encryption/masking, and
  the `set_static_token` action.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.TestHelpers
  alias AlterneraProxy.Testing.AuthProfile

  setup do
    tenant = TestHelpers.create_tenant()
    {:ok, tenant: tenant}
  end

  defp member(tenant, role) do
    user = TestHelpers.create_user()
    TestHelpers.create_membership(user, tenant, role)
    user
  end

  defp create(tenant_id, attrs, opts) do
    base = %{
      name: "P-#{System.unique_integer([:positive])}",
      host_pattern: "api.example.com",
      grant_type: :static_token,
      static_token: "tok"
    }

    AuthProfile
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(base, attrs),
      Keyword.put(opts, :tenant, tenant_id)
    )
    |> Ash.create(Keyword.put(opts, :tenant, tenant_id))
  end

  describe "write policies (tenant_admin only)" do
    test "tenant_admin can create", %{tenant: tenant} do
      admin = member(tenant, "tenant_admin")
      assert {:ok, _} = create(tenant.id, %{host_pattern: "admin.example.com"}, actor: admin)
    end

    test "test_admin CANNOT create", %{tenant: tenant} do
      user = member(tenant, "test_admin")

      assert {:error, %Ash.Error.Forbidden{}} =
               create(tenant.id, %{host_pattern: "ta.example.com"}, actor: user)
    end

    test "log_viewer CANNOT create", %{tenant: tenant} do
      user = member(tenant, "log_viewer")

      assert {:error, %Ash.Error.Forbidden{}} =
               create(tenant.id, %{host_pattern: "lv.example.com"}, actor: user)
    end

    test "tenant_admin can update and destroy", %{tenant: tenant} do
      admin = member(tenant, "tenant_admin")
      {:ok, profile} = create(tenant.id, %{host_pattern: "up.example.com"}, actor: admin)

      assert {:ok, updated} =
               profile
               |> Ash.Changeset.for_update(:update, %{name: "Renamed"}, actor: admin)
               |> Ash.update(tenant: tenant.id, actor: admin)

      assert updated.name == "Renamed"
      assert :ok = Ash.destroy(updated, tenant: tenant.id, actor: admin)
    end

    test "test_admin cannot update", %{tenant: tenant} do
      {:ok, profile} = create(tenant.id, %{host_pattern: "noup.example.com"}, authorize?: false)
      user = member(tenant, "test_admin")

      assert {:error, %Ash.Error.Forbidden{}} =
               profile
               |> Ash.Changeset.for_update(:update, %{name: "Nope"}, actor: user)
               |> Ash.update(tenant: tenant.id, actor: user)
    end
  end

  describe "read policies (any member)" do
    test "test_admin and log_viewer can read; non-member cannot", %{tenant: tenant} do
      {:ok, _profile} = create(tenant.id, %{host_pattern: "read.example.com"}, authorize?: false)

      for role <- ["tenant_admin", "test_admin", "log_viewer"] do
        user = member(tenant, role)
        assert {:ok, [_ | _]} = Ash.read(AuthProfile, tenant: tenant.id, actor: user)
      end

      other = member(TestHelpers.create_tenant(), "tenant_admin")
      assert {:ok, []} = Ash.read(AuthProfile, tenant: tenant.id, actor: other)
    end
  end

  describe "cross-tenant isolation" do
    test "a profile is not visible from another tenant", %{tenant: tenant} do
      {:ok, _} = create(tenant.id, %{host_pattern: "iso.example.com"}, authorize?: false)
      other = TestHelpers.create_tenant()

      assert {:ok, []} = Ash.read(AuthProfile, tenant: other.id, authorize?: false)
    end
  end

  describe "unique enabled host pattern" do
    test "duplicate enabled host pattern is rejected", %{tenant: tenant} do
      {:ok, _} = create(tenant.id, %{host_pattern: "dup.example.com"}, authorize?: false)

      assert {:error, _} =
               create(tenant.id, %{host_pattern: "dup.example.com"}, authorize?: false)
    end

    test "duplicate allowed when one is disabled", %{tenant: tenant} do
      {:ok, _} =
        create(tenant.id, %{host_pattern: "dis.example.com", enabled: false}, authorize?: false)

      assert {:ok, _} =
               create(tenant.id, %{host_pattern: "dis.example.com", enabled: true},
                 authorize?: false
               )
    end
  end

  describe "host_pattern validation" do
    for bad <- [
          "http://api.example.com",
          "api.example.com:8080",
          "api.example.com/path",
          "a.*.com",
          # Shapes HostPattern parses but auth profiles do not take
          # (feature 044): any host, a regex, a malformed suffix.
          "*",
          "^api\\d+\\.example\\.com$",
          "**.example.com",
          ".example.com",
          "api..example.com",
          "*.0.0.1",
          "-api.example.com"
        ] do
      test "rejects #{bad}", %{tenant: tenant} do
        assert {:error, _} =
                 create(tenant.id, %{host_pattern: unquote(bad)}, authorize?: false)
      end
    end

    test "accepts exact and wildcard, stored lowercased", %{tenant: tenant} do
      assert {:ok, exact} =
               create(tenant.id, %{host_pattern: "API.Example.com"}, authorize?: false)

      assert exact.host_pattern == "api.example.com"

      assert {:ok, wild} =
               create(tenant.id, %{host_pattern: "*.svc.example.com"}, authorize?: false)

      assert wild.host_pattern == "*.svc.example.com"
    end

    test "accepts a one-label suffix and IP literals", %{tenant: tenant} do
      for pattern <- ["*.ai", "10.0.0.1", "localhost"] do
        assert {:ok, profile} = create(tenant.id, %{host_pattern: pattern}, authorize?: false)
        assert profile.host_pattern == pattern
      end
    end
  end

  describe "grant-conditional validations" do
    test "oauth2_client_credentials requires token_url + client_id", %{tenant: tenant} do
      assert {:error, _} =
               create(
                 tenant.id,
                 %{grant_type: :oauth2_client_credentials, client_id: "c", static_token: nil},
                 authorize?: false
               )
    end

    test "static_token requires the static_token argument", %{tenant: tenant} do
      assert {:error, _} =
               create(tenant.id, %{grant_type: :static_token, static_token: nil},
                 authorize?: false
               )
    end
  end

  describe "secret encryption + masking" do
    test "client_secret stored encrypted, decryptable, masked via display", %{tenant: tenant} do
      {:ok, profile} =
        create(
          tenant.id,
          %{
            grant_type: :oauth2_client_credentials,
            host_pattern: "sec.example.com",
            token_url: "http://sec.example.com/token",
            client_id: "demo",
            client_secret: "s3cret",
            static_token: nil
          },
          authorize?: false
        )

      assert is_binary(profile.encrypted_client_secret)
      refute profile.encrypted_client_secret == "s3cret"
      assert AuthProfile.get_decrypted_client_secret(profile) == {:ok, "s3cret"}

      loaded = Ash.load!(profile, [:display_client_secret], authorize?: false)
      assert loaded.display_client_secret == "••••••••"
    end
  end

  describe "set_static_token action" do
    test "updates the managed token slot", %{tenant: tenant} do
      {:ok, profile} =
        create(tenant.id, %{host_pattern: "slot.example.com", static_token: "old"},
          authorize?: false
        )

      {:ok, updated} =
        profile
        |> Ash.Changeset.for_update(:set_static_token, %{static_token: "new"}, authorize?: false)
        |> Ash.update(tenant: tenant.id, authorize?: false)

      assert AuthProfile.get_decrypted_static_token(updated) == {:ok, "new"}
    end
  end
end
