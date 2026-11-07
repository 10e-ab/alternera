defmodule AlterneraProxy.Proxy.AuthUnavailableTest do
  @moduledoc """
  A credential the forward door could not check, because the database did
  not answer its lookup, is refused (407) but not counted against the
  client address in `Proxy.AuthRateLimiter`: the failure is the proxy's,
  as the reverse door already treats it (`Proxy.ReverseSignIn`). Counted,
  ten requests of a client during an outage blocked it for a minute after
  the database came back.

  The test process checks out no sandbox connection, so its reads fail as
  an outage's do.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias AlterneraProxy.Proxy.Authenticator
  alias AlterneraProxy.Proxy.AuthRateLimiter

  @ip "203.0.113.77"

  setup do
    AuthRateLimiter.clear(@ip)
    on_exit(fn -> AuthRateLimiter.clear(@ip) end)
  end

  test "a refusal the proxy could not check is not counted; a wrong credential is" do
    for _ <- 1..12 do
      assert :ok = AuthRateLimiter.record_failure(@ip, :authentication_unavailable)
    end

    assert AuthRateLimiter.get_failure_count(@ip) == 0

    AuthRateLimiter.record_failure(@ip, :invalid_credentials)
    assert AuthRateLimiter.get_failure_count(@ip) == 1
  end

  test "a password whose user cannot be looked up is unavailable, not invalid" do
    user = "outage-#{System.unique_integer([:positive])}"
    header = "Basic " <> Base.encode64("#{user}:secret")

    capture_log(fn ->
      assert {:error, :authentication_unavailable} =
               Authenticator.authenticate(%{"proxy-authorization" => header}, @ip)
    end)
  end
end
