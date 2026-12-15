defmodule Alternera.Proxy.AuthRateLimiterTest do
  @moduledoc """
  `AuthRateLimiter` keys: an address by itself and, for IPv6, by its /64,
  which counts failing addresses rather than failures; a reverse site's failures in buckets of the site's own
  (`site_key/2`); and the uncached lookups a blocked bucket may make.
  """

  # async: true — the limiter's table is global, but every test counts under
  # addresses and site ids of its own, and the integration tests that empty
  # the table (`clear_all/0`) are `async: false`, so never run beside this.
  use ExUnit.Case, async: true

  alias Alternera.IpBlock
  alias Alternera.Proxy.AuthRateLimiter

  @max_attempts 10

  defp unique, do: System.unique_integer([:positive])

  defp fail!(key, times \\ @max_attempts) do
    for _ <- 1..times, do: AuthRateLimiter.record_failure(key)
    :ok
  end

  describe "IPv6 addresses (F49)" do
    test "one address of a /64 blocks itself, not its neighbours" do
      group = Integer.to_string(rem(unique(), 0xFFFF), 16)
      fail!("2001:db8:#{group}:1::1")

      assert AuthRateLimiter.blocked?("2001:db8:#{group}:1::1")
      refute AuthRateLimiter.blocked?("2001:db8:#{group}:1::2")

      # Blocked, it counts no further, so the /64 is not pushed on.
      assert {:blocked, _} = AuthRateLimiter.record_failure("2001:db8:#{group}:1::1")
      refute AuthRateLimiter.blocked?("2001:db8:#{group}:1::2")
    end

    test "a client that keeps failing after each block counts once at its /64" do
      group = rem(unique(), 0xFFFF)
      stale = {0x2001, 0xDB8, group, 1, 0, 0, 0, 1}
      key = stale |> :inet.ntoa() |> List.to_string()

      # Twenty block cycles, each ended by hand as its minute would end it.
      for _ <- 1..20 do
        fail!(stale)
        assert AuthRateLimiter.blocked?(stale)
        :ets.update_element(:auth_rate_limiter_failures, key, {4, 0})
      end

      refute AuthRateLimiter.blocked?({0x2001, 0xDB8, group, 1, 0, 0, 0, 2})
    end

    test "addresses rotated through one /64 block the /64" do
      group = rem(unique(), 0xFFFF)

      # One failure from each of nine fresh addresses: none blocked yet.
      for host <- 1..(@max_attempts - 1),
          do: AuthRateLimiter.record_failure({0x2001, 0xDB8, group, 1, 0, 0, 0, host})

      refute AuthRateLimiter.blocked?({0x2001, 0xDB8, group, 1, 0, 0, 0, 0xFFFF})

      # The tenth address blocks the /64.
      AuthRateLimiter.record_failure({0x2001, 0xDB8, group, 1, 0, 0, 0, @max_attempts})
      assert AuthRateLimiter.blocked?({0x2001, 0xDB8, group, 1, 0, 0, 0, 0xFFFF})
      refute AuthRateLimiter.blocked?({0x2001, 0xDB8, group, 2, 0, 0, 0, 1})

      AuthRateLimiter.clear({0x2001, 0xDB8, group, 1, 0, 0, 0, 0xFFFF})
      refute AuthRateLimiter.blocked?({0x2001, 0xDB8, group, 1, 0, 0, 0, 0xFFFF})
    end

    test "addresses still failing are counted again when the /64 starts over" do
      group = rem(unique(), 0xFFFF)
      address = fn host -> {0x2001, 0xDB8, group, 1, 0, 0, 0, host} end
      prefix = "2001:db8:#{Integer.to_string(group, 16) |> String.downcase()}:1::/64"

      # Nine addresses fail; then the /64's row is forgotten, as cleanup
      # forgets it after twice the block duration.
      for host <- 1..(@max_attempts - 1), do: AuthRateLimiter.record_failure(address.(host))
      :ets.delete(:auth_rate_limiter_failures, prefix)

      # The same nine fail again, in the /64's new window: still not blocked.
      for host <- 1..(@max_attempts - 1), do: AuthRateLimiter.record_failure(address.(host))
      refute AuthRateLimiter.blocked?(address.(0xFFFF))

      # One more address makes ten in this window, old ones included.
      AuthRateLimiter.record_failure(address.(@max_attempts))
      assert AuthRateLimiter.blocked?(address.(0xFFFF))
    end

    test "an address fails twice in one window and counts once at its /64" do
      group = rem(unique(), 0xFFFF)
      address = fn host -> {0x2001, 0xDB8, group, 1, 0, 0, 0, host} end

      for host <- 1..(@max_attempts - 1), do: fail!(address.(host), 3)
      refute AuthRateLimiter.blocked?(address.(0xFFFF))
    end

    test "clear_address/1 clears the address and leaves its /64's block" do
      group = rem(unique(), 0xFFFF)
      address = fn host -> {0x2001, 0xDB8, group, 1, 0, 0, 0, host} end

      for host <- 1..@max_attempts, do: AuthRateLimiter.record_failure(address.(host))
      assert AuthRateLimiter.blocked?(address.(1))

      AuthRateLimiter.clear_address(address.(1))
      assert AuthRateLimiter.get_failure_count(address.(1)) == 0
      assert AuthRateLimiter.blocked?(address.(1))
    end

    test "an IPv4-mapped address counts as its IPv4 form" do
      n = unique()
      v4 = "10.#{rem(div(n, 65_536), 256)}.#{rem(div(n, 256), 256)}.#{rem(n, 256)}"
      fail!("::ffff:" <> v4)
      assert AuthRateLimiter.blocked?(v4)
      AuthRateLimiter.clear(v4)
      refute AuthRateLimiter.blocked?("::ffff:" <> v4)
    end
  end

  describe "site_key/2 (F47)" do
    test "a site's failures block the address at that site only" do
      site = "site-#{unique()}"
      other = "site-#{unique()}"
      address = "2001:db8:ffff:#{Integer.to_string(rem(unique(), 0xFFFF), 16)}::1"

      fail!(AuthRateLimiter.site_key(site, address))

      assert AuthRateLimiter.blocked?(AuthRateLimiter.site_key(site, address))
      assert AuthRateLimiter.blocked_for_ms(AuthRateLimiter.site_key(site, address)) > 0
      refute AuthRateLimiter.blocked?(AuthRateLimiter.site_key(other, address))
      refute AuthRateLimiter.blocked?(address)
    end

    test "the site key counts an address however it is written" do
      site = "site-#{unique()}"
      fail!(AuthRateLimiter.site_key(site, {127, 0, 0, 1}))
      assert AuthRateLimiter.blocked?(AuthRateLimiter.site_key(site, "127.0.0.1"))
      assert AuthRateLimiter.blocked?(AuthRateLimiter.site_key(site, "::ffff:127.0.0.1"))
    end
  end

  describe "blocked_lookup_allowed?/1" do
    test "a few uncached lookups a second per bucket, counted by the /64" do
      group = rem(unique(), 0xFFFF)

      key = fn host ->
        AuthRateLimiter.site_key("site-#{group}", {0x2001, 0xDB8, group, 1, 0, 0, 0, host})
      end

      allowed = Enum.count(1..20, &AuthRateLimiter.blocked_lookup_allowed?(key.(&1)))

      # 5 a second; the second may turn over mid-loop, so at most 10.
      assert allowed >= 5 and allowed <= 10
    end
  end

  test "cleanup deletes rows past their age and keeps the rest" do
    now = System.monotonic_time(:millisecond)
    long_ago = now - 1_000_000_000
    [ended, stale, fresh] = for name <- ~w(ended stale fresh), do: "cleanup-#{name}-#{unique()}"

    :ets.insert(:auth_rate_limiter_failures, [
      {ended, 10, long_ago, long_ago, 1, nil},
      {stale, 3, long_ago, nil, 2, nil},
      {fresh, 3, now, nil, 3, nil}
    ])

    send(AuthRateLimiter, :cleanup)
    :sys.get_state(AuthRateLimiter)

    assert AuthRateLimiter.get_failure_count(ended) == 0
    assert AuthRateLimiter.get_failure_count(stale) == 0
    assert AuthRateLimiter.get_failure_count(fresh) == 3
    AuthRateLimiter.clear(fresh)
  end

  test "IpBlock.client_prefix/1" do
    assert IpBlock.client_prefix("2001:db8:1:2:3:4:5:6") == {0x2001, 0xDB8, 1, 2, 0, 0, 0, 0}
    assert IpBlock.client_prefix("::ffff:192.0.2.1") == {192, 0, 2, 1}
    assert IpBlock.client_prefix({192, 0, 2, 1}) == {192, 0, 2, 1}
    assert IpBlock.client_prefix("not an address") == nil
  end
end
