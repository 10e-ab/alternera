defmodule AlterneraProxy.Licensing.FreeEditionTest do
  @moduledoc """
  `config :alternera_proxy, :pro_edition` off — the Free edition. Loads a
  signed key through the global signing-key env and the singleton
  `installation_settings` row, hence `async: false`; the edition itself is
  a process-scoped override.
  """
  use AlterneraProxy.DataCase, async: false

  import ExUnit.CaptureLog
  import AlterneraProxy.LicenseFixtures

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Licensing.{Loader, Store}

  setup do
    pause_loader()
    {pub, priv} = keypair()
    Application.put_env(:alternera_proxy, :licensing_public_key, pub)

    on_exit(fn ->
      Application.delete_env(:alternera_proxy, :licensing_public_key)
      Licensing.activate(nil)
    end)

    :ok = Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, Licensing.pubsub_topic())
    %{priv: priv}
  end

  defp free_edition, do: Licensing.put_test_override(:pro_edition, false)

  test "pro_edition?/0 follows the config and the override" do
    assert Licensing.pro_edition?()
    free_edition()
    refute Licensing.pro_edition?()
    Licensing.delete_test_override(:pro_edition)
    assert Licensing.pro_edition?()
  end

  test "the :pro flag licenses nothing in the Free edition" do
    Licensing.put_test_override(:pro, true)
    assert Licensing.pro?()
    assert %{state: :configured} = Licensing.status()

    free_edition()
    refute Licensing.pro?()
    assert %{state: :none, license: nil} = Licensing.status()
    refute Licensing.feature_enabled?(:compiled_pipelines)
    refute Licensing.feature_enabled?(:multi_user)
  end

  test "a loaded key is invisible in the Free edition", %{priv: priv} do
    Licensing.put_test_override(:pro, false)
    capture_log(fn -> Licensing.activate(token(priv)) end)
    assert Licensing.pro?()
    assert %{name: "Acme AB"} = Licensing.license()

    free_edition()
    refute Licensing.pro?()
    assert Licensing.license() == nil
    assert %{state: :none, license: nil, days_left: nil} = Licensing.status()
    refute Licensing.feature_enabled?(:compiled_pipelines)

    # A subset key grants nothing there either.
    capture_log(fn -> Licensing.activate(token(priv, %{features: ["variables"]})) end)
    refute Licensing.feature_enabled?(:variables)
  end

  test "the free features and an explicit :features override still apply" do
    free_edition()
    Licensing.put_test_override(:pro, true)

    assert Licensing.feature_enabled?(:test_staleness)
    assert Licensing.feature_enabled?(:secure_ingress)
    refute Licensing.feature_enabled?(:metrics)

    Licensing.put_test_override(:features, %{metrics: true, secure_ingress: false})
    assert Licensing.feature_enabled?(:metrics)
    refute Licensing.feature_enabled?(:secure_ingress)
  end

  test "install_key/1 is refused and stores nothing", %{priv: priv} do
    free_edition()

    assert {:error, :free_edition} = Licensing.install_key(token(priv))
    assert {:ok, nil} = Store.fetch_key()
    refute Licensing.pro?()
    refute_receive {:license_changed, _}

    assert Licensing.describe_error(:free_edition) =~ "Free edition"
    assert Licensing.describe_error(:free_edition) =~ "ALTERNERA_PROXY_PRO"
  end

  test "reload/0 leaves a stored key alone", %{priv: priv} do
    Licensing.put_test_override(:pro, false)
    key = token(priv)
    :ok = Store.put_key(key)
    on_exit(fn -> Store.clear_key() end)

    free_edition()
    assert Licensing.key_stored?()
    assert :ok = Licensing.reload()
    assert Licensing.license() == nil
    refute Licensing.pro?()

    # The same store, read in the licensable edition, licenses the node.
    Licensing.delete_test_override(:pro_edition)
    capture_log(fn -> assert :ok = Licensing.reload() end)
    assert Licensing.pro?()
  end

  test "key_stored?/0" do
    refute Licensing.key_stored?()
    :ok = Store.put_key("RPL1-anything")
    on_exit(fn -> Store.clear_key() end)
    assert Licensing.key_stored?()
  end

  test "the loader warns once at boot about a stored key and reads nothing", %{priv: priv} do
    Licensing.put_test_override(:pro, false)
    :ok = Store.put_key(token(priv))
    on_exit(fn -> Store.clear_key() end)
    free_edition()

    # config/test.exs silences the logger; the warning is the point here.
    Logger.configure(level: :warning)
    on_exit(fn -> Logger.configure(level: :none) end)

    log = capture_log(fn -> assert {:ok, %{booted_without_key: false}} = Loader.init([]) end)
    assert log =~ "A license key is stored but this is the Free edition"
    assert Licensing.license() == nil
    refute_receive :reload, 50

    :ok = Store.clear_key()
    log = capture_log(fn -> assert {:ok, _} = Loader.init([]) end)
    refute log =~ "Free edition"
  end
end
