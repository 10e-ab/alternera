defmodule Alternera.Accounts.SigningSecretCheckTest do
  @moduledoc """
  `TOKEN_SIGNING_SECRET` was checked for presence only. An empty one is
  refused at boot (`config/runtime.exs`); a short one is reported, at boot
  and as an installation notification, until it is replaced.
  """

  # async: false — the notification is installation-scoped, one row under a
  # fixed reference: a concurrent test asserting on installation
  # notifications would see it come and go.
  use Alternera.DataCase, async: false

  alias Alternera.Accounts.SigningSecretCheck
  alias Alternera.Monitoring.SystemNotifications

  @reference "system:token_signing_secret:short"

  test "a secret of at least 32 bytes passes" do
    assert SigningSecretCheck.classify(String.duplicate("a", 32)) == :ok
    assert SigningSecretCheck.classify("short") == {:short, 5}
  end

  describe "a placeholder from an example file" do
    # `.env.example` shipped this value, and it is exactly 32 bytes: it
    # passed as a good secret, while anyone with the repository could sign a
    # password-reset token with it.
    test "is not a secret, whatever its length" do
      placeholder = "generate_with_mix_phx_gen_secret"

      assert byte_size(placeholder) == SigningSecretCheck.min_bytes()
      assert SigningSecretCheck.classify(placeholder) == :placeholder

      for value <- [
            "GENERATE_WITH_OPENSSL_RAND_BASE64_48_PLEASE",
            "  change_me_to_a_long_random_value_please",
            "changeme"
          ] do
        assert SigningSecretCheck.classify(value) == :placeholder
      end
    end

    test "a random secret is not taken for one" do
      for _ <- 1..50 do
        secret = :crypto.strong_rand_bytes(48) |> Base.encode64()
        refute SigningSecretCheck.placeholder?(secret)
      end

      refute SigningSecretCheck.placeholder?(nil)
    end

    test "is reported as an error, and resolved by a real secret" do
      SigningSecretCheck.run("generate_with_mix_phx_gen_secret")
      assert %{severity: :error} = SystemNotifications.fetch_active(@reference)

      SigningSecretCheck.run(:crypto.strong_rand_bytes(48) |> Base.encode64())
      assert SystemNotifications.fetch_active(@reference) == nil
    end

    test ".env.example ships no value that would pass as a signing secret" do
      root = Path.expand("../../..", __DIR__)

      for line <- root |> Path.join(".env.example") |> File.read!() |> String.split("\n"),
          String.starts_with?(line, ["TOKEN_SIGNING_SECRET=", "SECRET_KEY_BASE="]) do
        [_name, value] = String.split(line, "=", parts: 2)

        assert SigningSecretCheck.classify(value) != :ok,
               "#{line} is a published value that passes the signing-secret check"
      end
    end

    # config/runtime.exs cannot call this module (a release's config provider
    # runs before the application's modules are loadable), so it restates
    # the prefixes: production refuses a placeholder at boot, development
    # treats it as unset.
    test "config/runtime.exs refuses the same prefixes" do
      runtime = File.read!(Path.expand("../../../config/runtime.exs", __DIR__))

      assert runtime =~ inspect(SigningSecretCheck.placeholder_prefixes())
      assert runtime =~ "from_env = if placeholder_secret?.(from_env)"

      assert runtime =~
               ~r/placeholder_secret\?\.\(secret\) ->\s+raise "`TOKEN_SIGNING_SECRET` is a placeholder/
    end
  end

  test "a short secret raises the notification, a long one resolves it" do
    SigningSecretCheck.run("short")
    assert %{severity: :warning} = SystemNotifications.fetch_active(@reference)

    SigningSecretCheck.run(:crypto.strong_rand_bytes(48) |> Base.encode64())
    assert SystemNotifications.fetch_active(@reference) == nil
  end
end
