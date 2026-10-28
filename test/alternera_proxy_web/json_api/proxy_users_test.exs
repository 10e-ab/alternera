defmodule AlterneraProxyWeb.JsonApi.ProxyUsersTest do
  @moduledoc """
  JSON:API contract for `/api/json/tenants/:tenant_id/proxy-users`, covering
  the one-time delivery of a minted password.

  Adding `:password` to a user that never had one mints a password (the
  unified auth model's `:update` change, feature 029). It exists ONLY in the
  action's metadata, so a route without a `metadata` block leaves the caller
  with password auth enabled and a password nobody knows — recoverable only
  outside JSON:API. These tests pin the delivery and the recovery route.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  alias AlterneraProxy.Accounts.ApiKey
  alias AlterneraProxy.Proxy.Authenticator
  alias AlterneraProxy.TestHelpers

  setup %{conn: conn} do
    tenant = TestHelpers.create_tenant()
    admin = TestHelpers.create_user(%{current_tenant_id: tenant.id})

    conn =
      conn
      |> put_req_header("authorization", "Bearer #{mint_api_key(admin, :tenant_admin)}")
      |> put_req_header("content-type", "application/vnd.api+json")

    {:ok, conn: conn, tenant: tenant, tenant_id: tenant.id}
  end

  describe "PATCH update — minting a password" do
    test "enabling :password on an IP-only user returns the minted password in meta", ctx do
      user =
        TestHelpers.create_proxy_user(ctx.tenant, %{auth_methods: [:ip], auth_match: :any})

      conn = patch(ctx.conn, user_path(ctx.tenant_id, user.id), patch_body(["ip", "password"]))

      assert conn.status == 200
      json = json_response(conn, 200)

      assert password = json["meta"]["plaintext_password"],
             "a minted password must reach the caller, or nobody knows it"

      assert is_binary(password) and byte_size(password) > 0

      # It is a real, usable credential — not a placeholder.
      assert {:ok, _user_id, _info} =
               Authenticator.authenticate(%{
                 "proxy-authorization" => "Basic #{Base.encode64("#{user.username}:#{password}")}"
               })
    end

    test "removing :password retires the hash, so re-adding it mints a NEW password", ctx do
      # Otherwise the old hash survives the round trip and silently becomes
      # valid again — a forgotten or compromised password reactivated with
      # no signal to the admin and nothing returned to the caller.
      user =
        TestHelpers.create_proxy_user(ctx.tenant, %{auth_methods: [:password], auth_match: :any})

      original = user.__metadata__[:plaintext_password]

      assert {:ok, _id, _info} =
               Authenticator.authenticate(%{
                 "proxy-authorization" => "Basic #{Base.encode64("#{user.username}:#{original}")}"
               })

      # Remove :password.
      conn = patch(ctx.conn, user_path(ctx.tenant_id, user.id), patch_body(["ip"]))
      assert conn.status == 200

      # Re-add it: a fresh password must be minted and returned.
      conn = patch(ctx.conn, user_path(ctx.tenant_id, user.id), patch_body(["ip", "password"]))
      assert conn.status == 200

      assert minted = json_response(conn, 200)["meta"]["plaintext_password"],
             "re-adding :password must mint a fresh password, not revive the old hash"

      refute minted == original

      refute match?(
               {:ok, _, _},
               Authenticator.authenticate(%{
                 "proxy-authorization" => "Basic #{Base.encode64("#{user.username}:#{original}")}"
               })
             ),
             "the retired password must not authenticate after being re-enabled"

      assert {:ok, _id, _info} =
               Authenticator.authenticate(%{
                 "proxy-authorization" => "Basic #{Base.encode64("#{user.username}:#{minted}")}"
               })
    end

    test "an unrelated update does not mint or leak a password", ctx do
      user =
        TestHelpers.create_proxy_user(ctx.tenant, %{auth_methods: [:password], auth_match: :any})

      body = %{
        "data" => %{
          "type" => "proxy_user",
          "id" => user.id,
          "attributes" => %{"display_name" => "Renamed"}
        }
      }

      conn = patch(ctx.conn, user_path(ctx.tenant_id, user.id), body)

      assert conn.status == 200
      json = json_response(conn, 200)
      assert json["data"]["attributes"]["display_name"] == "Renamed"

      refute json["meta"]["plaintext_password"],
             "a live password must never be rotated or echoed by an unrelated edit"
    end
  end

  describe "PATCH :id/regenerate" do
    test "returns the new password so a lost one is recoverable over JSON:API", ctx do
      user =
        TestHelpers.create_proxy_user(ctx.tenant, %{auth_methods: [:password], auth_match: :any})

      body = %{"data" => %{"type" => "proxy_user", "id" => user.id, "attributes" => %{}}}
      conn = patch(ctx.conn, user_path(ctx.tenant_id, user.id) <> "/regenerate", body)

      assert conn.status == 200
      assert password = json_response(conn, 200)["meta"]["plaintext_password"]

      assert {:ok, _user_id, _info} =
               Authenticator.authenticate(%{
                 "proxy-authorization" => "Basic #{Base.encode64("#{user.username}:#{password}")}"
               })
    end
  end

  ## ── helpers ────────────────────────────────────────────────────────

  defp user_path(tenant_id, id), do: "/api/json/tenants/#{tenant_id}/proxy-users/#{id}"

  defp patch_body(auth_methods) do
    %{
      "data" => %{
        "type" => "proxy_user",
        "attributes" => %{"auth_methods" => auth_methods}
      }
    }
  end

  defp mint_api_key(user, role) do
    {:ok, api_key} =
      ApiKey
      |> Ash.Changeset.for_create(
        :create,
        %{
          user_id: user.id,
          name: "test key #{System.unique_integer([:positive])}",
          role: role,
          expires_at: DateTime.add(DateTime.utc_now(), 365, :day)
        },
        authorize?: false
      )
      |> Ash.create()

    api_key.__metadata__[:plaintext_api_key]
  end
end
