defmodule ReactiveProxy.Accounts.ApiKeyValidityTest do
  @moduledoc """
  Unit tests for ApiKey validity — revoked (disabled) and expired key behaviour.
  """
  use ReactiveProxy.DataCase, async: true

  alias ReactiveProxy.Accounts.{ApiKey, Tenant, User}

  defp create_tenant do
    Tenant
    |> Ash.Changeset.for_create(:create, %{name: "Test Tenant #{System.unique_integer()}"})
    |> Ash.create(authorize?: false)
  end

  defp create_user do
    User
    |> Ash.Changeset.for_create(:register_with_password, %{
      email: "test-#{System.unique_integer()}@example.com",
      password: "password123!",
      password_confirmation: "password123!"
    })
    |> Ash.create(authorize?: false)
  end

  defp create_api_key(tenant_id, user_id, overrides \\ %{}) do
    params =
      Map.merge(
        %{
          tenant_id: tenant_id,
          user_id: user_id,
          name: "Test Key #{System.unique_integer()}",
          role: :log_viewer,
          expires_at: DateTime.add(DateTime.utc_now(), 30, :day)
        },
        overrides
      )

    ApiKey
    |> Ash.Changeset.for_create(:create, params)
    |> Ash.create(authorize?: false)
  end

  # Creates a valid key then backdates it via Ecto to simulate an expired key.
  # Needed because the create validation rejects past expiry dates.
  defp create_expired_api_key(tenant_id, user_id) do
    import Ecto.Query
    {:ok, api_key} = create_api_key(tenant_id, user_id)
    past = DateTime.add(DateTime.utc_now(), -1, :day)

    ReactiveProxy.Repo.update_all(
      from(k in ReactiveProxy.Accounts.ApiKey, where: k.id == ^api_key.id),
      set: [expires_at: past]
    )

    Ash.get(ApiKey, api_key.id, authorize?: false)
  end

  describe "valid calculation" do
    test "active key is valid" do
      {:ok, tenant} = create_tenant()
      {:ok, user} = create_user()
      {:ok, api_key} = create_api_key(tenant.id, user.id)

      {:ok, loaded} = Ash.load(api_key, :valid, authorize?: false)
      assert loaded.valid == true
    end

    test "disabled key is not valid" do
      {:ok, tenant} = create_tenant()
      {:ok, user} = create_user()
      {:ok, api_key} = create_api_key(tenant.id, user.id)
      {:ok, revoked} = Ash.update(api_key, %{disabled: true}, authorize?: false)

      {:ok, loaded} = Ash.load(revoked, :valid, authorize?: false)
      assert loaded.valid == false
    end

    test "expired key is not valid" do
      {:ok, tenant} = create_tenant()
      {:ok, user} = create_user()
      {:ok, api_key} = create_expired_api_key(tenant.id, user.id)

      {:ok, loaded} = Ash.load(api_key, :valid, authorize?: false)
      assert loaded.valid == false
    end

    test "disabled and expired key is not valid" do
      {:ok, tenant} = create_tenant()
      {:ok, user} = create_user()
      {:ok, api_key} = create_expired_api_key(tenant.id, user.id)
      {:ok, revoked} = Ash.update(api_key, %{disabled: true}, authorize?: false)

      {:ok, loaded} = Ash.load(revoked, :valid, authorize?: false)
      assert loaded.valid == false
    end
  end

  describe "disabled attribute" do
    test "new key defaults to not disabled" do
      {:ok, tenant} = create_tenant()
      {:ok, user} = create_user()
      {:ok, api_key} = create_api_key(tenant.id, user.id)

      assert api_key.disabled == false
    end

    test "key can be revoked by setting disabled: true" do
      {:ok, tenant} = create_tenant()
      {:ok, user} = create_user()
      {:ok, api_key} = create_api_key(tenant.id, user.id)

      {:ok, revoked} = Ash.update(api_key, %{disabled: true}, authorize?: false)
      assert revoked.disabled == true
    end

    test "revoked key can be re-enabled" do
      {:ok, tenant} = create_tenant()
      {:ok, user} = create_user()
      {:ok, api_key} = create_api_key(tenant.id, user.id)
      {:ok, revoked} = Ash.update(api_key, %{disabled: true}, authorize?: false)

      {:ok, restored} = Ash.update(revoked, %{disabled: false}, authorize?: false)
      assert restored.disabled == false

      {:ok, loaded} = Ash.load(restored, :valid, authorize?: false)
      assert loaded.valid == true
    end
  end

  describe "expires_at validation on create" do
    test "rejects a key with expires_at in the past" do
      {:ok, tenant} = create_tenant()
      {:ok, user} = create_user()

      result =
        ApiKey
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          user_id: user.id,
          name: "Already Expired",
          role: :log_viewer,
          expires_at: DateTime.add(DateTime.utc_now(), -1, :day)
        })
        |> Ash.create(authorize?: false)

      assert {:error, %Ash.Error.Invalid{}} = result
    end

    test "accepts a key with expires_at in the future" do
      {:ok, tenant} = create_tenant()
      {:ok, user} = create_user()

      assert {:ok, _api_key} = create_api_key(tenant.id, user.id)
    end
  end

  describe "user_id is forced from actor on create" do
    test "actor user_id overrides any user_id in params" do
      alias ReactiveProxy.Accounts.UserTenantMembership
      {:ok, tenant} = create_tenant()
      {:ok, user} = create_user()
      {:ok, other_user} = create_user()

      # Make user a tenant_admin so role validation passes
      Ash.Seed.seed!(UserTenantMembership, %{
        user_id: user.id,
        tenant_id: tenant.id,
        role: :tenant_admin
      })

      # Try to forge key ownership by passing other_user.id in params.
      # The actor: option must be passed to for_create so changes run with the actor.
      result =
        ApiKey
        |> Ash.Changeset.for_create(
          :create,
          %{
            tenant_id: tenant.id,
            user_id: other_user.id,
            name: "Forged Key",
            role: :tenant_admin,
            expires_at: DateTime.add(DateTime.utc_now(), 30, :day)
          },
          actor: user
        )
        |> Ash.create(authorize?: false)

      assert {:ok, api_key} = result
      # user_id must be forced to the actor's id, not the passed other_user.id
      assert api_key.user_id == user.id
    end
  end
end
