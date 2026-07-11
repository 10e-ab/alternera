defmodule ReactiveProxy.Contract.TenantRetentionWeeksTest do
  @moduledoc """
  Contract test for Tenant http_exchanges_retention attribute.

  Tests that:
  - New tenant gets default http_exchanges_retention from Settings.Defaults
  - Update rejects value below RETENTION_MIN_WEEKS
  - Update rejects value above RETENTION_MAX_WEEKS
  - Update accepts value within bounds
  """

  use ReactiveProxy.DataCase, async: false

  alias ReactiveProxy.Accounts.Tenant
  # Note: Defaults is used by the module under test
  # alias ReactiveProxy.Settings.Defaults

  # Save and restore Application config around tests
  setup do
    # Save original config
    original_retention = Application.get_env(:reactive_proxy, :retention)

    on_exit(fn ->
      # Restore original config
      if original_retention do
        Application.put_env(:reactive_proxy, :retention, original_retention)
      else
        Application.delete_env(:reactive_proxy, :retention)
      end
    end)

    # Clear config for clean test state
    Application.delete_env(:reactive_proxy, :retention)

    :ok
  end

  describe "http_exchanges_retention attribute" do
    test "tenant has http_exchanges_retention attribute" do
      tenant = create_tenant()
      assert Map.has_key?(tenant, :http_exchanges_retention)
    end
  end

  describe "new tenant gets default http_exchanges_retention" do
    test "uses configured default_weeks when set" do
      Application.put_env(:reactive_proxy, :retention, default_weeks: 8)

      tenant = create_tenant()

      assert tenant.http_exchanges_retention == 8
    end

    test "uses fallback default (4) when config not set" do
      Application.delete_env(:reactive_proxy, :retention)

      tenant = create_tenant()

      assert tenant.http_exchanges_retention == 4
    end
  end

  describe "update rejects value below min_weeks" do
    test "rejects value below minimum" do
      Application.put_env(:reactive_proxy, :retention, min_weeks: 2)
      tenant = create_tenant()

      assert {:error, error} =
               tenant
               |> Ash.Changeset.for_update(:update, %{http_exchanges_retention: 1})
               |> Ash.update(authorize?: false)

      assert error_message_contains?(error, "at least 2")
    end

    test "rejects zero" do
      Application.put_env(:reactive_proxy, :retention, min_weeks: 1)
      tenant = create_tenant()

      assert {:error, error} =
               tenant
               |> Ash.Changeset.for_update(:update, %{http_exchanges_retention: 0})
               |> Ash.update(authorize?: false)

      # May be caught by Ash constraint ("greater than or equal to") or custom validation ("at least")
      assert error_message_contains?(error, "1") and
               (error_message_contains?(error, "at least") or
                  error_message_contains?(error, "greater than or equal"))
    end

    test "rejects negative values" do
      tenant = create_tenant()

      assert {:error, _error} =
               tenant
               |> Ash.Changeset.for_update(:update, %{http_exchanges_retention: -1})
               |> Ash.update(authorize?: false)
    end
  end

  describe "update rejects value above max_weeks" do
    test "rejects value above maximum" do
      Application.put_env(:reactive_proxy, :retention, max_weeks: 12)
      tenant = create_tenant()

      assert {:error, error} =
               tenant
               |> Ash.Changeset.for_update(:update, %{http_exchanges_retention: 13})
               |> Ash.update(authorize?: false)

      assert error_message_contains?(error, "at most 12")
    end

    test "rejects value significantly above maximum" do
      Application.put_env(:reactive_proxy, :retention, max_weeks: 12)
      tenant = create_tenant()

      assert {:error, error} =
               tenant
               |> Ash.Changeset.for_update(:update, %{http_exchanges_retention: 100})
               |> Ash.update(authorize?: false)

      assert error_message_contains?(error, "at most 12")
    end
  end

  describe "update accepts value within bounds" do
    test "accepts value equal to minimum" do
      Application.put_env(:reactive_proxy, :retention, min_weeks: 2, max_weeks: 12)
      tenant = create_tenant()

      assert {:ok, updated} =
               tenant
               |> Ash.Changeset.for_update(:update, %{http_exchanges_retention: 2})
               |> Ash.update(authorize?: false)

      assert updated.http_exchanges_retention == 2
    end

    test "accepts value equal to maximum" do
      Application.put_env(:reactive_proxy, :retention, min_weeks: 1, max_weeks: 12)
      tenant = create_tenant()

      assert {:ok, updated} =
               tenant
               |> Ash.Changeset.for_update(:update, %{http_exchanges_retention: 12})
               |> Ash.update(authorize?: false)

      assert updated.http_exchanges_retention == 12
    end

    test "accepts value in middle of range" do
      Application.put_env(:reactive_proxy, :retention, min_weeks: 1, max_weeks: 12)
      tenant = create_tenant()

      assert {:ok, updated} =
               tenant
               |> Ash.Changeset.for_update(:update, %{http_exchanges_retention: 6})
               |> Ash.update(authorize?: false)

      assert updated.http_exchanges_retention == 6
    end
  end

  describe "validation with custom installation limits" do
    test "enterprise installation with 52 week max" do
      Application.put_env(:reactive_proxy, :retention, min_weeks: 1, max_weeks: 52)
      tenant = create_tenant()

      # 52 weeks should be accepted
      assert {:ok, updated} =
               tenant
               |> Ash.Changeset.for_update(:update, %{http_exchanges_retention: 52})
               |> Ash.update(authorize?: false)

      assert updated.http_exchanges_retention == 52

      # 53 weeks should be rejected
      assert {:error, _} =
               updated
               |> Ash.Changeset.for_update(:update, %{http_exchanges_retention: 53})
               |> Ash.update(authorize?: false)
    end

    test "free tier installation with 4 week max" do
      Application.put_env(:reactive_proxy, :retention,
        min_weeks: 1,
        max_weeks: 4,
        default_weeks: 2
      )

      tenant = create_tenant()

      # Default should be 2
      assert tenant.http_exchanges_retention == 2

      # 5 weeks should be rejected
      assert {:error, _} =
               tenant
               |> Ash.Changeset.for_update(:update, %{http_exchanges_retention: 5})
               |> Ash.update(authorize?: false)
    end
  end

  # Helper functions

  defp create_tenant do
    Tenant
    |> Ash.Changeset.for_create(:create, %{
      name: "Test Tenant #{System.unique_integer([:positive])}"
    })
    |> Ash.create!(authorize?: false)
  end

  defp error_message_contains?(error, substring) do
    error
    |> inspect()
    |> String.downcase()
    |> String.contains?(String.downcase(substring))
  end
end
