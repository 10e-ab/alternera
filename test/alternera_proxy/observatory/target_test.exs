defmodule AlterneraProxy.Observatory.TargetTest do
  @moduledoc """
  Resource tests for `Observatory.Target` (027): validations, write-only
  API-key encryption (Vault) with nil-passthrough on update, unique name,
  local-target destroy refusal, and the `active` read.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Observatory.Target

  @actor AlterneraProxy.SystemActor.new()

  defp create_target(attrs) do
    base = %{
      name: "target-#{System.unique_integer([:positive])}",
      proxy_host: "127.0.0.1",
      phoenix_host: "127.0.0.1"
    }

    Target
    |> Ash.Changeset.for_create(:create, Map.merge(base, attrs), actor: @actor)
    |> Ash.create()
  end

  describe "creation and validation" do
    test "creates with defaults" do
      assert {:ok, target} = create_target(%{name: "staging"})
      assert target.name == "staging"
      assert target.proxy_port == 8888
      assert target.phoenix_port == 4000
      assert target.phoenix_scheme == :http
      assert target.enabled == true
      assert target.is_local == false
      assert target.telemetry_node == nil
      assert target.test_auth_mode == :auto
    end

    test "name is required" do
      assert {:error, %Ash.Error.Invalid{}} = create_target(%{name: nil})
    end

    test "name must be unique" do
      assert {:ok, _} = create_target(%{name: "dup"})
      assert {:error, %Ash.Error.Invalid{}} = create_target(%{name: "dup"})
    end

    test "hosts are required" do
      assert {:error, %Ash.Error.Invalid{}} = create_target(%{proxy_host: nil})
      assert {:error, %Ash.Error.Invalid{}} = create_target(%{phoenix_host: nil})
    end

    test "ports must be in range" do
      assert {:error, %Ash.Error.Invalid{}} = create_target(%{proxy_port: 0})
      assert {:error, %Ash.Error.Invalid{}} = create_target(%{proxy_port: 70_000})
      assert {:error, %Ash.Error.Invalid{}} = create_target(%{phoenix_port: -1})
    end

    test "phoenix_scheme is constrained" do
      assert {:ok, t} = create_target(%{phoenix_scheme: :https})
      assert t.phoenix_scheme == :https
      assert {:error, %Ash.Error.Invalid{}} = create_target(%{phoenix_scheme: :ftp})
    end

    test "test_auth_mode defaults to :auto and accepts :ip/:basic/:none" do
      assert {:ok, auto} = create_target(%{})
      assert auto.test_auth_mode == :auto

      assert {:ok, basic} = create_target(%{test_auth_mode: :basic})
      assert basic.test_auth_mode == :basic

      assert {:ok, ip} = create_target(%{test_auth_mode: :ip})
      assert ip.test_auth_mode == :ip

      assert {:ok, none} = create_target(%{test_auth_mode: :none})
      assert none.test_auth_mode == :none
    end

    test "test_auth_mode rejects invalid values" do
      assert {:error, %Ash.Error.Invalid{}} = create_target(%{test_auth_mode: :ntlm})
    end
  end

  describe "API key encryption" do
    test "keys are encrypted at rest and decrypt round-trip" do
      assert {:ok, target} =
               create_target(%{system_api_key: "sys-secret-1", load_api_key: "load-secret-1"})

      assert is_binary(target.encrypted_system_api_key)
      assert target.encrypted_system_api_key != "sys-secret-1"
      assert is_binary(target.encrypted_load_api_key)
      assert target.encrypted_load_api_key != "load-secret-1"

      assert {:ok, "sys-secret-1"} = Target.get_decrypted_system_api_key(target)
      assert {:ok, "load-secret-1"} = Target.get_decrypted_load_api_key(target)
    end

    test "missing keys decrypt to {:ok, nil}" do
      assert {:ok, target} = create_target(%{})
      assert target.encrypted_system_api_key == nil
      assert {:ok, nil} = Target.get_decrypted_system_api_key(target)
      assert {:ok, nil} = Target.get_decrypted_load_api_key(target)
    end

    test "update without key arguments keeps existing ciphertext (nil-passthrough)" do
      {:ok, target} = create_target(%{system_api_key: "keep-me"})
      original_ciphertext = target.encrypted_system_api_key

      assert {:ok, updated} =
               target
               |> Ash.Changeset.for_update(:update, %{name: "renamed"}, actor: @actor)
               |> Ash.update()

      assert updated.encrypted_system_api_key == original_ciphertext
      assert {:ok, "keep-me"} = Target.get_decrypted_system_api_key(updated)
    end

    test "update with key argument rotates the ciphertext" do
      {:ok, target} = create_target(%{system_api_key: "old-key"})

      assert {:ok, updated} =
               target
               |> Ash.Changeset.for_update(:update, %{system_api_key: "new-key"}, actor: @actor)
               |> Ash.update()

      assert updated.encrypted_system_api_key != target.encrypted_system_api_key
      assert {:ok, "new-key"} = Target.get_decrypted_system_api_key(updated)
    end
  end

  describe "local target protection" do
    test "is_local target cannot be destroyed" do
      {:ok, local} = create_target(%{name: "local-prot", is_local: true})

      assert {:error, %Ash.Error.Invalid{}} = Ash.destroy(local, actor: @actor)
      assert {:ok, _} = Ash.get(Target, local.id, actor: @actor)
    end

    test "regular target can be destroyed" do
      {:ok, target} = create_target(%{name: "deletable"})
      assert :ok = Ash.destroy(target, actor: @actor)
    end
  end

  describe "read policy (defense-in-depth, PR #70 review)" do
    test "non-admin actors see no targets (read policy filters everything)" do
      {:ok, _} = create_target(%{name: "policy-#{System.unique_integer([:positive])}"})

      regular_user = %AlterneraProxy.Accounts.User{is_super_admin: false}
      assert {:ok, []} = Ash.read(Target, actor: regular_user)

      # Anonymous actor: filtered empty or outright forbidden — either way,
      # nothing is exposed
      assert match?({:ok, []}, Ash.read(Target, actor: nil)) or
               match?({:error, %Ash.Error.Forbidden{}}, Ash.read(Target, actor: nil))
    end
  end

  describe "single local target invariant" do
    test "a second is_local target is refused by the partial unique index" do
      {:ok, _} = create_target(%{name: "only-local", is_local: true})

      assert {:error, %Ash.Error.Invalid{}} =
               create_target(%{name: "second-local", is_local: true})
    end
  end

  describe "is_local immutability" do
    test "update refuses is_local (would defeat destroy protection)" do
      {:ok, local} = create_target(%{name: "immutable-local", is_local: true})

      assert {:error, %Ash.Error.Invalid{}} =
               local
               |> Ash.Changeset.for_update(:update, %{is_local: false}, actor: @actor)
               |> Ash.update()

      {:ok, reloaded} = Ash.get(Target, local.id, actor: @actor)
      assert reloaded.is_local == true
    end
  end

  describe "active read" do
    test "excludes disabled targets" do
      {:ok, enabled} = create_target(%{name: "on-#{System.unique_integer([:positive])}"})

      {:ok, disabled} =
        create_target(%{name: "off-#{System.unique_integer([:positive])}", enabled: false})

      {:ok, active} = Target |> Ash.Query.for_read(:active, %{}, actor: @actor) |> Ash.read()
      ids = Enum.map(active, & &1.id)

      assert enabled.id in ids
      refute disabled.id in ids
    end
  end
end
