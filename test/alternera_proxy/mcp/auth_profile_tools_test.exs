defmodule AlterneraProxy.Mcp.AuthProfileToolsTest do
  @moduledoc """
  MCP contract tests for the auth-profile admin tools (025 T011), per
  `specs/025-host-bound-authorization/contracts/mcp-auth-profile-tools.md`:

  - list/get return masked secrets + `token_status` shape.
  - create/update/delete/set_auth_profile_token allowed for tenant_admin,
    denied for test_admin/log_viewer; reads allowed for all three roles;
    `fetch_auth_profile_token` for tenant_admin and test_admin.
  - `set_auth_profile_token` only works on a `:static_token` profile.
  - `fetch_auth_profile_token` returns ok/error without ever exposing the
    token value.

  MCP tools are plain Ash generic actions authorized by
  `AlterneraProxy.Checks.ApiKeyRole`, which only inspects
  `actor.__metadata__.api_key.role` — so a lightweight plain-map actor (no
  real ApiKey/User/membership records) is sufficient here, exactly like
  `AlterneraProxy.Checks.ApiKeyRoleTest`.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Mcp.AdminTools
  alias AlterneraProxy.TestHelpers
  alias AlterneraProxy.Testing.AuthProfile

  setup do
    tenant = TestHelpers.create_tenant()
    {:ok, tenant: tenant}
  end

  defp actor(tenant, role), do: TestHelpers.member_with_key(tenant, role)

  defp run(action, args, tenant, role) do
    AdminTools
    |> Ash.ActionInput.for_action(action, args, actor: actor(tenant, role), tenant: tenant.id)
    |> Ash.run_action()
  end

  defp create_profile!(tenant, attrs \\ %{}) do
    base = %{
      name: "P-#{System.unique_integer([:positive])}",
      host_pattern: "api-#{System.unique_integer([:positive])}.example.com",
      grant_type: :static_token,
      static_token: "tok"
    }

    AuthProfile
    |> Ash.Changeset.for_create(:create, Map.merge(base, attrs), tenant: tenant.id)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  describe "list_auth_profiles" do
    test "masks secrets, sorted by host_pattern", %{tenant: tenant} do
      create_profile!(tenant, %{host_pattern: "zzz.example.com"})

      create_profile!(tenant, %{
        host_pattern: "aaa.example.com",
        grant_type: :oauth2_client_credentials,
        token_url: "http://idp.example.com/token",
        client_id: "demo",
        client_secret: "s3cret",
        static_token: nil
      })

      assert {:ok, %{auth_profiles: profiles, count: 2}} =
               run(:list_auth_profiles, %{}, tenant, :tenant_admin)

      assert Enum.map(profiles, & &1.host_pattern) == ["aaa.example.com", "zzz.example.com"]

      [aaa, zzz] = profiles
      assert aaa.client_secret == "••••••••"
      assert aaa.static_token == nil
      assert zzz.static_token == "••••••••"
      assert zzz.client_secret == nil
    end

    test "allowed for tenant_admin, test_admin, and log_viewer", %{tenant: tenant} do
      create_profile!(tenant)

      for role <- [:tenant_admin, :test_admin, :log_viewer] do
        assert {:ok, %{count: 1}} = run(:list_auth_profiles, %{}, tenant, role)
      end
    end
  end

  describe "get_auth_profile" do
    test "returns masked profile plus token_status shape", %{tenant: tenant} do
      profile = create_profile!(tenant)

      assert {:ok, result} =
               run(:get_auth_profile, %{auth_profile_id: profile.id}, tenant, :tenant_admin)

      assert result.id == profile.id
      assert result.static_token == "••••••••"

      assert %{state: "none", expires_at: nil, fetched_at: nil, last_result: nil} =
               result.token_status
    end

    test "token_status reflects a fetched token", %{tenant: tenant} do
      profile = create_profile!(tenant)

      assert {:ok, %{ok: true}} =
               run(
                 :fetch_auth_profile_token,
                 %{auth_profile_id: profile.id},
                 tenant,
                 :tenant_admin
               )

      assert {:ok, result} =
               run(:get_auth_profile, %{auth_profile_id: profile.id}, tenant, :tenant_admin)

      assert result.token_status.state == "valid"
    end

    test "allowed for tenant_admin, test_admin, and log_viewer", %{tenant: tenant} do
      profile = create_profile!(tenant)

      for role <- [:tenant_admin, :test_admin, :log_viewer] do
        assert {:ok, _} = run(:get_auth_profile, %{auth_profile_id: profile.id}, tenant, role)
      end
    end
  end

  describe "create_auth_profile" do
    test "tenant_admin can create; secrets are masked in the response", %{tenant: tenant} do
      assert {:ok, result} =
               run(
                 :create_auth_profile,
                 %{
                   name: "New profile",
                   host_pattern: "new.example.com",
                   grant_type: :static_token,
                   static_token: "s3cr3t"
                 },
                 tenant,
                 :tenant_admin
               )

      assert result.static_token == "••••••••"
      assert {:ok, _} = Ash.get(AuthProfile, result.id, tenant: tenant.id, authorize?: false)
    end

    test "denied for test_admin and log_viewer", %{tenant: tenant} do
      for role <- [:test_admin, :log_viewer] do
        assert {:error, %Ash.Error.Forbidden{}} =
                 run(
                   :create_auth_profile,
                   %{
                     name: "Nope",
                     host_pattern: "nope-#{role}.example.com",
                     grant_type: :static_token,
                     static_token: "x"
                   },
                   tenant,
                   role
                 )
      end
    end
  end

  describe "update_auth_profile" do
    test "tenant_admin can update; nil/omitted args leave fields untouched", %{tenant: tenant} do
      profile = create_profile!(tenant)

      assert {:ok, result} =
               run(
                 :update_auth_profile,
                 %{auth_profile_id: profile.id, name: "Renamed"},
                 tenant,
                 :tenant_admin
               )

      assert result.name == "Renamed"
      assert result.host_pattern == profile.host_pattern
    end

    test "denied for test_admin and log_viewer", %{tenant: tenant} do
      profile = create_profile!(tenant)

      for role <- [:test_admin, :log_viewer] do
        assert {:error, %Ash.Error.Forbidden{}} =
                 run(
                   :update_auth_profile,
                   %{auth_profile_id: profile.id, name: "Nope"},
                   tenant,
                   role
                 )
      end
    end
  end

  describe "delete_auth_profile" do
    test "tenant_admin can delete", %{tenant: tenant} do
      profile = create_profile!(tenant)

      assert {:ok, %{deleted: true, auth_profile_id: id}} =
               run(:delete_auth_profile, %{auth_profile_id: profile.id}, tenant, :tenant_admin)

      assert id == profile.id

      assert {:ok, nil} =
               Ash.get(AuthProfile, profile.id,
                 tenant: tenant.id,
                 authorize?: false,
                 error?: false
               )
    end

    test "denied for test_admin and log_viewer", %{tenant: tenant} do
      profile = create_profile!(tenant)

      for role <- [:test_admin, :log_viewer] do
        assert {:error, %Ash.Error.Forbidden{}} =
                 run(:delete_auth_profile, %{auth_profile_id: profile.id}, tenant, role)
      end
    end
  end

  describe "set_auth_profile_token" do
    test "updates the managed token slot for a static_token profile", %{tenant: tenant} do
      profile = create_profile!(tenant, %{static_token: "old"})

      assert {:ok, result} =
               run(
                 :set_auth_profile_token,
                 %{auth_profile_id: profile.id, static_token: "new"},
                 tenant,
                 :tenant_admin
               )

      assert result.static_token == "••••••••"

      reloaded = Ash.get!(AuthProfile, profile.id, tenant: tenant.id, authorize?: false)
      assert AuthProfile.get_decrypted_static_token(reloaded) == {:ok, "new"}
    end

    test "errors on a non-static_token profile", %{tenant: tenant} do
      profile =
        create_profile!(tenant, %{
          grant_type: :oauth2_client_credentials,
          token_url: "http://idp.example.com/token",
          client_id: "demo",
          client_secret: "s3cret",
          static_token: nil
        })

      assert {:error, _} =
               run(
                 :set_auth_profile_token,
                 %{auth_profile_id: profile.id, static_token: "new"},
                 tenant,
                 :tenant_admin
               )
    end

    test "denied for test_admin and log_viewer", %{tenant: tenant} do
      profile = create_profile!(tenant)

      for role <- [:test_admin, :log_viewer] do
        assert {:error, %Ash.Error.Forbidden{}} =
                 run(
                   :set_auth_profile_token,
                   %{auth_profile_id: profile.id, static_token: "new"},
                   tenant,
                   role
                 )
      end
    end
  end

  describe "fetch_auth_profile_token" do
    test "returns ok + expires_at, never the token value", %{tenant: tenant} do
      profile = create_profile!(tenant)

      assert {:ok, result} =
               run(
                 :fetch_auth_profile_token,
                 %{auth_profile_id: profile.id},
                 tenant,
                 :tenant_admin
               )

      assert result.ok == true
      assert Map.has_key?(result, :expires_at)
      refute Map.has_key?(result, :token)
      refute inspect(result) =~ "tok"
    end

    test "returns ok: false with an error detail when the token can't be fetched (no HTTP call)",
         %{
           tenant: tenant
         } do
      profile =
        create_profile!(tenant, %{
          grant_type: :oauth2_client_credentials,
          token_url: "{{MISSING_AUTH_PROFILE_VAR}}",
          client_id: "demo",
          client_secret: "s3cret",
          static_token: nil
        })

      assert {:ok, %{ok: false, error: detail}} =
               run(
                 :fetch_auth_profile_token,
                 %{auth_profile_id: profile.id},
                 tenant,
                 :tenant_admin
               )

      assert detail =~ "MISSING_AUTH_PROFILE_VAR"
    end

    # INT-7 of docs/PROXY_SECURITY_REVIEW.md: a forced fetch spends the
    # profile's credentials at the token endpoint, so it needs the role that
    # may run a probe by hand, not the one that may read.
    test "allowed for tenant_admin and test_admin, refused for log_viewer", %{tenant: tenant} do
      profile = create_profile!(tenant)

      for role <- [:tenant_admin, :test_admin] do
        assert {:ok, %{ok: true}} =
                 run(:fetch_auth_profile_token, %{auth_profile_id: profile.id}, tenant, role)
      end

      assert {:error, %Ash.Error.Forbidden{}} =
               run(:fetch_auth_profile_token, %{auth_profile_id: profile.id}, tenant, :log_viewer)
    end
  end
end
