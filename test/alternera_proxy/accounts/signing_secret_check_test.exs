defmodule AlterneraProxy.Accounts.SigningSecretCheckTest do
  @moduledoc """
  `TOKEN_SIGNING_SECRET` was checked for presence only. An empty one is
  refused at boot (`config/runtime.exs`); a short one is reported, at boot
  and as an installation notification, until it is replaced.
  """

  # async: false — the notification is installation-scoped, one row under a
  # fixed reference: a concurrent test asserting on installation
  # notifications would see it come and go.
  use AlterneraProxy.DataCase, async: false

  alias AlterneraProxy.Accounts.SigningSecretCheck
  alias AlterneraProxy.Monitoring.SystemNotifications

  @reference "system:token_signing_secret:short"

  test "a secret of at least 32 bytes passes" do
    assert SigningSecretCheck.classify(String.duplicate("a", 32)) == :ok
    assert SigningSecretCheck.classify("short") == {:short, 5}
  end

  test "a short secret raises the notification, a long one resolves it" do
    SigningSecretCheck.run("short")
    assert %{severity: :warning} = SystemNotifications.fetch_active(@reference)

    SigningSecretCheck.run(:crypto.strong_rand_bytes(48) |> Base.encode64())
    assert SystemNotifications.fetch_active(@reference) == nil
  end
end
