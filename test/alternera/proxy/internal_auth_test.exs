defmodule Alternera.Proxy.InternalAuthTest do
  use ExUnit.Case, async: true

  alias Alternera.Proxy.InternalAuth

  describe "issue/2 + consume/1" do
    test "a freshly issued token consumes once, returning its payload" do
      token = InternalAuth.issue("tenant-abc")

      assert {:ok, %{tenant_id: "tenant-abc", record_exchange: true}} =
               InternalAuth.consume(token)
    end

    test "tokens are single-use — a second consume fails" do
      token = InternalAuth.issue("tenant-abc")

      assert {:ok, _} = InternalAuth.consume(token)
      assert :error = InternalAuth.consume(token)
    end

    test "record_exchange: false is carried through" do
      token = InternalAuth.issue("tenant-abc", record_exchange: false)

      assert {:ok, %{record_exchange: false}} = InternalAuth.consume(token)
    end

    test "a trace is carried through; without one the payload has none" do
      trace_id = Uniq.UUID.uuid7()
      token = InternalAuth.issue("tenant-abc", trace_id: trace_id)
      assert {:ok, %{trace_id: ^trace_id}} = InternalAuth.consume(token)

      {:ok, payload} = "tenant-abc" |> InternalAuth.issue() |> InternalAuth.consume()
      refute Map.has_key?(payload, :trace_id)
    end

    test "a token fetch is carried through; without one the payload has none" do
      fetch = %{profile_id: "profile-1", environment_id: nil}
      token = InternalAuth.issue("tenant-abc", token_fetch: fetch)
      assert {:ok, %{token_fetch: ^fetch}} = InternalAuth.consume(token)

      {:ok, payload} = "tenant-abc" |> InternalAuth.issue() |> InternalAuth.consume()
      refute Map.has_key?(payload, :token_fetch)
    end

    test "a chosen environment is carried through, none included; unchosen, nothing" do
      token = InternalAuth.issue("tenant-abc", environment: "env-1")
      assert {:ok, %{environment: %{id: "env-1"}}} = InternalAuth.consume(token)

      token = InternalAuth.issue("tenant-abc", environment: nil)
      assert {:ok, %{environment: %{id: nil}}} = InternalAuth.consume(token)

      {:ok, payload} = "tenant-abc" |> InternalAuth.issue() |> InternalAuth.consume()
      refute Map.has_key?(payload, :environment)
    end

    test "an unknown token fails" do
      assert :error = InternalAuth.consume("never-issued")
    end

    test "a non-binary token fails" do
      assert :error = InternalAuth.consume(nil)
    end

    test "an expired token fails (and is removed)" do
      # Negative TTL => already expired the instant it's issued.
      token = InternalAuth.issue("tenant-abc", ttl_ms: -1)

      assert :error = InternalAuth.consume(token)
      # Still gone on a second look.
      assert :error = InternalAuth.consume(token)
    end

    test "a connection from another machine gets no token but one that lists its address" do
      token = InternalAuth.issue("tenant-abc")
      assert :error = InternalAuth.consume(token, {10, 0, 0, 9})
      # It was not spent on the wrong connection.
      assert {:ok, _} = InternalAuth.consume(token)

      login =
        InternalAuth.issue("tenant-abc",
          remote: [{10, 0, 0, 9}, {0xFD00, 0, 0, 0, 0, 0, 0, 9}],
          run_id: "run-1",
          reusable: true
        )

      for from <- ["10.0.0.9", {10, 0, 0, 9}, "::ffff:10.0.0.9", "fd00::9", :local] do
        assert {:ok, %{tenant_id: "tenant-abc", run_id: "run-1"}} =
                 InternalAuth.consume(login, from)
      end

      for from <- ["10.0.0.8", {10, 0, 0, 8}, "::ffff:10.0.0.8", "fd00::8", "unknown", nil] do
        assert :error = InternalAuth.consume(login, from)
      end

      # A refused address does not take the login from the others.
      assert {:ok, _} = InternalAuth.consume(login, "10.0.0.9")
      :ok = InternalAuth.revoke(login)
      assert :error = InternalAuth.consume(login, "10.0.0.9")
    end

    test "a single-use token from a listed address is spent there" do
      token = InternalAuth.issue("tenant-abc", remote: [{10, 0, 0, 9}])
      assert {:ok, _} = InternalAuth.consume(token, "10.0.0.9")
      assert :error = InternalAuth.consume(token, "10.0.0.9")
    end

    test "distinct issues produce distinct tokens" do
      t1 = InternalAuth.issue("tenant-abc")
      t2 = InternalAuth.issue("tenant-abc")

      refute t1 == t2
    end

    test "tokens are unguessably random (256 bits, url-safe)" do
      token = InternalAuth.issue("tenant-abc")
      # 32 bytes base64url (no padding) = 43 chars, url-safe alphabet only.
      assert String.length(token) == 43
      assert token =~ ~r/\A[A-Za-z0-9_-]+\z/
      # Drain it so we don't leave it pending.
      assert {:ok, _} = InternalAuth.consume(token)
    end
  end

  describe "single-use under concurrency" do
    test "exactly one of many concurrent consumers wins" do
      token = InternalAuth.issue("tenant-abc")

      results =
        1..50
        |> Task.async_stream(fn _ -> InternalAuth.consume(token) end,
          max_concurrency: 50,
          ordered: false
        )
        |> Enum.map(fn {:ok, r} -> r end)

      wins = Enum.count(results, &match?({:ok, _}, &1))
      assert wins == 1, "expected exactly one winner, got #{wins}"
    end
  end
end
