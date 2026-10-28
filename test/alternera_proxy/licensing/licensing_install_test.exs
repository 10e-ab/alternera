defmodule AlterneraProxy.LicensingInstallTest do
  @moduledoc """
  `install_key/1`, `remove_key/0` and `reload/0` against the real store.
  Mutates the application env and the singleton row, hence `async: false`.
  """
  use AlterneraProxy.DataCase, async: false

  import ExUnit.CaptureLog
  import AlterneraProxy.LicenseFixtures

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Licensing.Store

  setup do
    Licensing.put_test_override(:pro, false)
    pause_loader()
    {pub, priv} = keypair()
    Application.put_env(:alternera_proxy, :licensing_public_key, pub)

    on_exit(fn ->
      Application.delete_env(:alternera_proxy, :licensing_public_key)
      Licensing.activate(nil)
    end)

    :ok = Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, Licensing.pubsub_topic())
    %{pub: pub, priv: priv}
  end

  test "install_key verifies, stores, applies and announces", %{priv: priv} do
    key = token(priv)
    assert {:ok, %{name: "Acme AB"}} = capture_result(fn -> Licensing.install_key(key) end)
    assert {:ok, ^key} = Store.fetch_key()
    assert Licensing.pro?()
    assert %{state: :valid} = Licensing.status()
    this = node()
    assert_receive {:license_changed, ^this}
  end

  test "install_key trims what was pasted", %{priv: priv} do
    key = token(priv)
    assert {:ok, _} = capture_result(fn -> Licensing.install_key("  " <> key <> "\n") end)
    assert {:ok, ^key} = Store.fetch_key()
  end

  test "a key that does not verify is refused and nothing is stored" do
    {_pub, other_priv} = keypair()
    assert {:error, :bad_signature} = Licensing.install_key(token(other_priv))
    assert {:ok, nil} = Store.fetch_key()
    refute Licensing.pro?()
    refute_receive {:license_changed, _}
  end

  test "remove_key clears the row and drops to Free mode", %{priv: priv} do
    capture_result(fn -> Licensing.install_key(token(priv)) end)
    assert Licensing.pro?()
    assert :ok = Licensing.remove_key()
    assert {:ok, nil} = Store.fetch_key()
    refute Licensing.pro?()
    assert %{state: :none} = Licensing.status()
  end

  test "reload picks up what another node stored", %{priv: priv} do
    key = token(priv)
    :ok = Store.put_key(key)
    refute Licensing.pro?()
    capture_log(fn -> Licensing.reload() end)
    assert Licensing.pro?()
    assert Licensing.license().id == "lic_test"
  end

  test "a stored key that no longer verifies is reported, not raised", %{priv: priv} do
    :ok = Store.put_key(token(priv))
    {other_pub, _} = keypair()
    Application.put_env(:alternera_proxy, :licensing_public_key, other_pub)
    capture_log(fn -> Licensing.reload() end)
    assert %{state: :invalid, reason: :bad_signature} = Licensing.status()
    refute Licensing.pro?()
  end

  # capture_log returns the log, not the function's result.
  defp capture_result(fun) do
    parent = self()
    capture_log(fn -> send(parent, {:result, fun.()}) end)
    receive do: ({:result, r} -> r)
  end
end
