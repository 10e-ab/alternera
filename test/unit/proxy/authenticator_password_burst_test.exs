defmodule Alternera.Proxy.AuthenticatorPasswordBurstTest do
  @moduledoc """
  The failed sign-in limit holds for guesses that arrive together. Every
  connection read "not blocked" before the first refusal was counted, so a
  burst from one address had each of its guesses verified.
  """
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Proxy.Authenticator
  alias Alternera.Proxy.AuthRateLimiter
  alias Alternera.Settings.Defaults

  setup do
    # An address of this run's own: the limiter's table is the node's.
    ip = "198.18.#{:rand.uniform(250)}.#{:rand.uniform(250)}"
    on_exit(fn -> AuthRateLimiter.clear(ip) end)

    tenant = create_tenant()
    client = create_client(tenant)
    %{ip: ip, client: client}
  end

  defp basic(username, password),
    do: %{"proxy-authorization" => "Basic " <> Base.encode64("#{username}:#{password}")}

  # As a door does it: the check, then the count.
  defp sign_in(headers, ip) do
    case Authenticator.authenticate(headers, ip) do
      {:ok, _id, _info} = ok ->
        ok

      {:error, reason} = error ->
        AuthRateLimiter.record_failure(ip, reason)
        error
    end
  end

  defp burst(count, fun) do
    1..count
    |> Task.async_stream(fun, max_concurrency: count, timeout: 30_000)
    |> Enum.map(fn {:ok, result} -> result end)
  end

  test "a burst of wrong passwords gets about as many guesses as the limit", ctx do
    results = burst(100, &sign_in(basic(ctx.client.username, "wrong-#{&1}"), ctx.ip))

    checked = Enum.count(results, &(&1 == {:error, :authentication_failed}))
    refused = Enum.count(results, &(&1 == {:error, :rate_limited}))

    assert checked + refused == 100
    assert AuthRateLimiter.blocked?(ctx.ip)
    # The limit, and what was let in between a refusal and its count.
    limit = Defaults.failed_auth_max_attempts()
    assert checked in limit..(2 * limit)
  end

  test "a burst with the right password is let in, all of it", ctx do
    password = ctx.client.__metadata__.plaintext_password
    results = burst(50, fn _n -> sign_in(basic(ctx.client.username, password), ctx.ip) end)

    assert Enum.all?(results, &match?({:ok, _id, _info}, &1))
  end

  # PostgreSQL takes neither in a text value, so the lookup failed and the
  # refusal passed for an outage: never counted, a Bcrypt round each.
  test "a username that is no text is a wrong one, not an outage", ctx do
    for username <- ["a\0b", "a\xFFb"] do
      assert {:error, :authentication_failed} = sign_in(basic(username, "x"), ctx.ip)
    end

    assert AuthRateLimiter.get_failure_count(ctx.ip) == 2
  end

  test "a caller that dies with a check under way gives its place back", ctx do
    test = self()
    limit = Defaults.failed_auth_max_attempts()

    holders =
      for _n <- 1..limit do
        spawn(fn ->
          AuthRateLimiter.check_password(ctx.ip, fn ->
            send(test, :checking)
            Process.sleep(:infinity)
          end)
        end)
      end

    for _n <- 1..limit, do: assert_receive(:checking, 1_000)

    waiting = Task.async(fn -> AuthRateLimiter.check_password(ctx.ip, fn -> :checked end) end)
    assert Task.yield(waiting, 100) == nil

    holders |> hd() |> Process.exit(:kill)
    assert Task.await(waiting, 1_000) == :checked
    Enum.each(holders, &Process.exit(&1, :kill))
  end
end
