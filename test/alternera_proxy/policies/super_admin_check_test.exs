defmodule AlterneraProxy.Policies.SuperAdminCheckTest do
  use ExUnit.Case, async: false

  alias AlterneraProxy.Policies.SuperAdminCheck

  setup do
    original_pro = Application.get_env(:alternera_proxy, :pro)

    on_exit(fn ->
      if is_nil(original_pro) do
        Application.delete_env(:alternera_proxy, :pro)
      else
        Application.put_env(:alternera_proxy, :pro, original_pro)
      end
    end)

    :ok
  end

  describe "match?/3" do
    test "returns false for nil actor" do
      Application.put_env(:alternera_proxy, :pro, true)
      refute SuperAdminCheck.match?(nil, %{}, [])
    end

    test "returns false for non-super-admin on PRO" do
      Application.put_env(:alternera_proxy, :pro, true)
      actor = %{is_super_admin: false}
      refute SuperAdminCheck.match?(actor, %{}, [])
    end

    test "returns true for super admin on PRO" do
      Application.put_env(:alternera_proxy, :pro, true)
      actor = %{is_super_admin: true}
      assert SuperAdminCheck.match?(actor, %{}, [])
    end

    test "returns false for super admin on Free tier" do
      Application.put_env(:alternera_proxy, :pro, false)
      actor = %{is_super_admin: true}
      refute SuperAdminCheck.match?(actor, %{}, [])
    end

    test "returns false for non-super-admin on Free tier" do
      Application.put_env(:alternera_proxy, :pro, false)
      actor = %{is_super_admin: false}
      refute SuperAdminCheck.match?(actor, %{}, [])
    end

    test "returns false when is_super_admin key is missing" do
      Application.put_env(:alternera_proxy, :pro, true)
      actor = %{email: "test@example.com"}
      refute SuperAdminCheck.match?(actor, %{}, [])
    end

    test "respects feature_enabled? override for super_admin_bypass" do
      original_features = Application.get_env(:alternera_proxy, :features)

      try do
        Application.put_env(:alternera_proxy, :pro, false)
        Application.put_env(:alternera_proxy, :features, %{super_admin_bypass: true})

        actor = %{is_super_admin: true}
        assert SuperAdminCheck.match?(actor, %{}, [])
      after
        if is_nil(original_features) do
          Application.delete_env(:alternera_proxy, :features)
        else
          Application.put_env(:alternera_proxy, :features, original_features)
        end
      end
    end
  end

  describe "describe/1" do
    test "returns a description string" do
      assert is_binary(SuperAdminCheck.describe([]))
    end
  end
end
