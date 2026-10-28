defmodule AlterneraProxy.SystemSettingsSsrfAllowlistTest do
  @moduledoc """
  `SystemSettings.put_ssrf_allowlist/1` and `read_ssrf_allowlist/0`: the
  `:multi_user` gate, entry validation, that a save reaches this node's
  snapshot and is announced to the others, and that it leaves the licence
  key and email columns alone.
  """
  # async: false — a save replaces the VM-global saved-allowlist snapshot.
  use AlterneraProxy.DataCase, async: false

  alias AlterneraProxy.Accounts.InstallationSettings
  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Licensing.Store, as: LicensingStore
  alias AlterneraProxy.Proxy.SsrfAllowlist
  alias AlterneraProxy.SystemActor
  alias AlterneraProxy.SystemSettings

  setup do
    Licensing.put_test_override(:features, %{multi_user: true})
    on_exit(&SsrfAllowlist.clear_saved/0)
    :ok
  end

  test "a save is stored, normalised, and in this node's snapshot" do
    assert {:ok, ["mule.local", "10.0.0.7"]} =
             SystemSettings.put_ssrf_allowlist(" Mule.local, 10.0.0.7 ")

    assert {:ok, ["mule.local", "10.0.0.7"]} = SystemSettings.read_ssrf_allowlist()
    assert SsrfAllowlist.saved() == ["mule.local", "10.0.0.7"]
    assert "mule.local" in SsrfAllowlist.effective()
  end

  test "a save is announced to the other nodes" do
    :ok = Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, SsrfAllowlist.pubsub_topic())
    assert {:ok, ["a"]} = SystemSettings.put_ssrf_allowlist(["a"])
    assert_receive {:ssrf_allowlist_changed, origin}
    assert origin == node()
  end

  test "an empty save clears the list" do
    assert {:ok, ["a"]} = SystemSettings.put_ssrf_allowlist(["a"])
    assert {:ok, []} = SystemSettings.put_ssrf_allowlist("")
    assert {:ok, []} = SystemSettings.read_ssrf_allowlist()
    assert SsrfAllowlist.saved() == []
  end

  test "refused entries are named and nothing is saved" do
    assert {:ok, ["a"]} = SystemSettings.put_ssrf_allowlist(["a"])

    assert {:error, {:invalid, [{"169.254.169.254", message}]}} =
             SystemSettings.put_ssrf_allowlist(["b", "169.254.169.254"])

    assert message =~ "never allowed"
    assert {:ok, ["a"]} = SystemSettings.read_ssrf_allowlist()
    assert SsrfAllowlist.saved() == ["a"]
  end

  test "the action refuses an invalid entry that bypassed the facade" do
    assert {:error, %Ash.Error.Invalid{}} =
             InstallationSettings.set_ssrf_allowlist(
               %{ssrf_allowlist: ["http://x.example"]},
               actor: SystemActor.new(),
               authorize?: false
             )
  end

  test "without the multi_user gate nothing is saved" do
    Licensing.put_test_override(:features, %{multi_user: false})

    assert {:error, :not_licensed} = SystemSettings.put_ssrf_allowlist(["a"])
    assert {:ok, []} = SystemSettings.read_ssrf_allowlist()
  end

  test "a save leaves the licence key and email settings alone" do
    :ok = LicensingStore.put_key("RPL1-test-key")

    assert {:ok, _} =
             SystemSettings.put_email(%{
               enabled: true,
               relay: "smtp.example.com",
               sender_address: "proxy@example.com"
             })

    assert {:ok, ["a"]} = SystemSettings.put_ssrf_allowlist(["a"])

    assert {:ok, "RPL1-test-key"} = LicensingStore.fetch_key()
    assert SystemSettings.email().relay == "smtp.example.com"
  end
end
