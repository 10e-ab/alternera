defmodule AlterneraProxy.SystemSettingsAssistantTest do
  @moduledoc """
  The assistant half of `AlterneraProxy.SystemSettings` (spec 057, C2/C4):
  the installation switch and retention, kept on the same singleton row as
  the licence key and the email configuration without ever touching them,
  not gated on `:multi_user`, and cached in `:persistent_term`.
  """

  # async: false — the assistant settings are cached in one application-wide
  # persistent term, which every other test reading `assistant_enabled?/0`
  # would see change under it.
  use AlterneraProxy.DataCase, async: false

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.SystemSettings

  setup do
    SystemSettings.clear_assistant_cache()
    on_exit(&SystemSettings.clear_assistant_cache/0)
    :ok
  end

  test "defaults with no row: enabled, 30 days" do
    assert %{enabled: true, retention_days: 30} = SystemSettings.assistant()
    assert SystemSettings.assistant_enabled?()
  end

  test "put_assistant/1 writes and reads back" do
    assert {:ok, %{enabled: false, retention_days: 7}} =
             SystemSettings.put_assistant(%{enabled: false, retention_days: 7})

    SystemSettings.clear_assistant_cache()
    assert %{enabled: false, retention_days: 7} = SystemSettings.assistant()
  end

  test "a key left out keeps its stored value" do
    {:ok, _} = SystemSettings.put_assistant(%{enabled: false, retention_days: 7})

    assert {:ok, %{enabled: false, retention_days: 90}} =
             SystemSettings.put_assistant(%{"retention_days" => 90})
  end

  test "upserts without touching the email columns" do
    {:ok, _} =
      SystemSettings.put_email(%{
        enabled: true,
        relay: "smtp.example.com",
        sender_address: "proxy@example.com",
        password: "s3cret"
      })

    {:ok, _} = SystemSettings.put_assistant(%{enabled: false, retention_days: 5})

    email = SystemSettings.email()
    assert email.enabled
    assert email.relay == "smtp.example.com"
    assert email.sender_address == "proxy@example.com"
    assert email.password == "s3cret"

    assert %{enabled: false, retention_days: 5} = SystemSettings.assistant()

    # And the other way round: an email write leaves the assistant settings.
    {:ok, _} = SystemSettings.put_email(%{sender_name: "Someone"})
    SystemSettings.clear_assistant_cache()
    assert %{enabled: false, retention_days: 5} = SystemSettings.assistant()
  end

  test "is not gated on :multi_user" do
    Licensing.put_test_override(:features, %{multi_user: false})

    assert {:error, :not_licensed} = SystemSettings.put_email(%{enabled: false})
    assert {:ok, %{enabled: false}} = SystemSettings.put_assistant(%{enabled: false})
    assert SystemSettings.assistant_enabled?() == false
  end

  test "assistant_enabled?/0 reflects a write immediately" do
    assert SystemSettings.assistant_enabled?()

    {:ok, _} = SystemSettings.put_assistant(%{enabled: false})
    refute SystemSettings.assistant_enabled?()

    {:ok, _} = SystemSettings.put_assistant(%{enabled: true})
    assert SystemSettings.assistant_enabled?()
  end

  test "retention_days outside 1..3650 is refused" do
    for days <- [0, 4000] do
      assert {:error, %Ash.Error.Invalid{}} =
               SystemSettings.put_assistant(%{retention_days: days})
    end

    assert SystemSettings.assistant().retention_days == 30
  end

  test "a test override replaces the settings for the calling process" do
    SystemSettings.put_test_override(:assistant, %{enabled: false})
    refute SystemSettings.assistant_enabled?()
    assert SystemSettings.assistant().retention_days == 30

    SystemSettings.delete_test_override(:assistant)
    assert SystemSettings.assistant_enabled?()
  end
end
