defmodule AlterneraProxy.Licensing.StoreTest do
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Licensing.Store

  describe "fetch_key/0" do
    test "returns {:ok, nil} when no row exists" do
      assert {:ok, nil} = Store.fetch_key()
    end
  end

  describe "put_key/1" do
    test "round-trips through fetch_key/0" do
      assert :ok = Store.put_key("RPL1-abc123")
      assert {:ok, "RPL1-abc123"} = Store.fetch_key()
    end

    test "putting twice keeps a single row with the latest value" do
      assert :ok = Store.put_key("RPL1-first")
      assert :ok = Store.put_key("RPL1-second")

      assert {:ok, "RPL1-second"} = Store.fetch_key()

      assert {:ok, rows} =
               Ash.read(AlterneraProxy.Accounts.InstallationSettings,
                 actor: AlterneraProxy.SystemActor.new(),
                 authorize?: false
               )

      assert length(rows) == 1
    end
  end

  describe "clear_key/0" do
    test "clears a previously stored key" do
      assert :ok = Store.put_key("RPL1-something")
      assert :ok = Store.clear_key()
      assert {:ok, nil} = Store.fetch_key()
    end

    test "on an empty table is a no-op success" do
      assert :ok = Store.clear_key()
      assert {:ok, nil} = Store.fetch_key()
    end
  end
end
