defmodule Alternera.Proxy.AuthenticatorUsernameLogTest do
  @moduledoc """
  The username of a Proxy-Authorization header is any bytes the client put
  inside the Base64, CR, LF and ESC included. It is logged quoted
  (`inspect/1`), so an unknown user cannot write lines of its own into the
  console log.
  """
  use Alternera.DataCase, async: true

  import ExUnit.CaptureLog

  alias Alternera.Proxy.Authenticator

  setup do
    Authenticator.start_test_instance(self())
    Alternera.LogLevelHelpers.raise_module_level(Authenticator, :warning)
  end

  test "an unknown username with a newline and ESC is logged escaped" do
    # A colon would end the username: the password follows the first one.
    username = "x\n12.00.00 [error] forged line\e[2J"
    header = "Basic " <> Base.encode64("#{username}:pw")

    log =
      capture_log(fn ->
        assert {:error, _} =
                 Authenticator.authenticate(%{"proxy-authorization" => header}, "203.0.113.5")
      end)

    assert log =~ "No active client found with username"
    refute log =~ "\n12.00.00 [error] forged line"
    refute log =~ "\e[2J"
    assert log =~ ~S(\n12.00.00 [error] forged line\e[2J)
  end
end
