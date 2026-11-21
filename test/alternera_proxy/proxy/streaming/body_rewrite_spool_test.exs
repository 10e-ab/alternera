defmodule AlterneraProxy.Proxy.Streaming.BodyRewriteSpoolTest do
  @moduledoc """
  A compressed body held as a file is decoded into a spool of its own
  (`hold.spool`), never read whole into memory; the decoded file is
  released unless the result carries it.
  """
  # async: false: the storage directory is the global :storage_paths config.
  use ExUnit.Case, async: false

  alias AlterneraProxy.BodyStorage
  alias AlterneraProxy.Pipelines.Runner
  alias AlterneraProxy.Proxy.BodySpool
  alias AlterneraProxy.Proxy.HeldBytesBudget
  alias AlterneraProxy.Proxy.Streaming.BodyRewrite

  @tenant_id "11111111-2222-4333-8444-555555555555"
  @append [%{"action" => "append", "value" => "!"}]
  @json_noop [%{"action" => "json_remove", "field" => "missing"}]

  setup do
    scratch = Path.join(System.tmp_dir!(), "rewrite_spool_#{System.unique_integer([:positive])}")
    File.mkdir_p!(scratch)
    prev = Application.get_env(:alternera_proxy, :storage_paths, [])

    Application.put_env(
      :alternera_proxy,
      :storage_paths,
      Keyword.put(prev, :body_storage_dir, scratch)
    )

    on_exit(fn ->
      Application.put_env(:alternera_proxy, :storage_paths, prev)
      _ = File.rm_rf(scratch)
    end)

    {:ok, scratch: scratch}
  end

  defp pipelines(actions) do
    [
      Map.merge(
        %{id: Ecto.UUID.generate()},
        Runner.prepare(%{
          on_receive: [%{"plugin" => "transform", "settings" => %{"actions" => actions}}]
        })
      )
    ]
  end

  defp bypassing(pipelines), do: Enum.map(pipelines, &Map.put(&1, :over_limit, "bypass"))

  defp hold(cap) do
    %{
      cap: cap,
      over_limit: :bypass,
      source: :tenant,
      spool: [
        exchange_id: "0192f0aa-0000-7000-8000-00000000beef",
        side: :request,
        threshold: 1024,
        tenant_id: @tenant_id,
        url: "http://api.example.com/",
        content_type: "application/json"
      ]
    }
  end

  defp file_body(scratch, bytes) do
    path = Path.join(scratch, "entity-#{System.unique_integer([:positive])}")
    File.write!(path, bytes)
    {:file, path, byte_size(bytes)}
  end

  defp decoded_files,
    do: Path.wildcard(Path.join(BodyStorage.date_dir(@tenant_id, Date.utc_today()), "*-decoded*"))

  test "a gzip file over the threshold decodes into a spooled file", %{scratch: scratch} do
    plain = :binary.copy("abcdefgh", 1_000)
    entity = file_body(scratch, :zlib.gzip(plain))

    # Content type only: the steps leave the body, so the decoded file is
    # the result's and stays.
    assert {:ok, ^entity, {:file, path, size}, _outcomes, "text/csv", _exchange} =
             BodyRewrite.rewrite(
               entity,
               "gzip",
               hold(100_000),
               script_type_only(),
               :request,
               "application/json",
               Runner.exchange(nil)
             )

    assert size == byte_size(plain)
    assert File.read!(path) == plain
    assert Path.basename(path) =~ "-held-request-decoded"
  end

  test "a changed body comes back inline and the decoded file is gone", %{scratch: scratch} do
    plain = :binary.copy("a", 8_000)
    entity = file_body(scratch, :zlib.gzip(plain))

    assert {:ok, {:inline, encoded}, {:inline, decoded}, _, nil} =
             BodyRewrite.rewrite(entity, "gzip", hold(100_000), pipelines(@append), :request)

    assert decoded == plain <> "!"
    assert :zlib.gunzip(encoded) == plain <> "!"
    assert decoded_files() == []
  end

  test "an unchanged body leaves no decoded file", %{scratch: scratch} do
    json = ~s({"a":") <> :binary.copy("b", 8_000) <> ~s("})
    entity = file_body(scratch, :zlib.gzip(json))

    assert {:unchanged, _} =
             BodyRewrite.rewrite(entity, "gzip", hold(100_000), pipelines(@json_noop), :request)

    assert decoded_files() == []
  end

  test "a body that decodes past the cap is not held, its spool removed", %{scratch: scratch} do
    entity = file_body(scratch, :zlib.gzip(:binary.copy("a", 50_000)))

    assert {:skip, "body over the cap"} =
             BodyRewrite.rewrite(
               entity,
               "gzip",
               hold(10_000),
               bypassing(pipelines(@append)),
               :request
             )

    assert {:unchanged, [[%{error_type: "body_too_large"}]]} =
             BodyRewrite.rewrite(entity, "gzip", hold(10_000), pipelines(@append), :request)

    assert decoded_files() == []
  end

  test "a truncated stream cannot be decoded, its spool removed", %{scratch: scratch} do
    gzipped = :zlib.gzip(:crypto.strong_rand_bytes(20_000))
    entity = file_body(scratch, binary_part(gzipped, 0, div(byte_size(gzipped), 2)))

    assert {:skip, "body cannot be decoded" <> _} =
             BodyRewrite.rewrite(
               entity,
               "gzip",
               hold(100_000),
               bypassing(pipelines(@append)),
               :request
             )

    assert {:unchanged, [[%{error_type: "body_unavailable"}]]} =
             BodyRewrite.rewrite(entity, "gzip", hold(100_000), pipelines(@append), :request)

    assert decoded_files() == []
  end

  describe "claim_hold/2 for a hold that spools" do
    # The held-bytes budget counts the bytes held in memory: a hold that
    # spools keeps at most its threshold there.
    setup do
      before = HeldBytesBudget.set_limit(100_000)
      on_exit(fn -> HeldBytesBudget.set_limit(before) end)
    end

    test "claims at most the spool threshold" do
      spooling = hold(1_000_000)
      assert {:ok, claim, _hold} = BodyRewrite.claim_hold(spooling, 500_000)
      HeldBytesBudget.release(claim)

      assert {:ok, claim, _hold} = BodyRewrite.claim_hold(spooling, nil)
      HeldBytesBudget.release(claim)
    end

    test "with no length known claims a first step and hands the claim to the spool" do
      threshold = 90_000
      spooling = Map.update!(hold(1_000_000), :spool, &Keyword.put(&1, :threshold, threshold))
      held = HeldBytesBudget.stats().held_bytes

      assert {:ok, claim, hold} = BodyRewrite.claim_hold(spooling, nil)
      first = BodySpool.first_memory_step(threshold)
      assert first < threshold
      assert HeldBytesBudget.stats().held_bytes - held == first
      assert {^claim, ^first} = Keyword.fetch!(hold.spool, :memory_claim)
      HeldBytesBudget.release(claim)
    end

    test "a hold without a spool still claims the body's length" do
      in_memory = Map.delete(hold(1_000_000), :spool)
      assert {:error, :budget_exhausted} = BodyRewrite.claim_hold(in_memory, 500_000)
    end

    test "a budget below the threshold still refuses" do
      HeldBytesBudget.set_limit(1_000)
      assert {:error, :budget_exhausted} = BodyRewrite.claim_hold(hold(1_000_000), 500_000)
    end

    test "wait: true waits in the budget's line for room (an HTTP/1.1 connection's hold)" do
      HeldBytesBudget.set_limit(HeldBytesBudget.stats().held_bytes + 100_000)
      in_memory = Map.delete(hold(1_000_000), :spool)
      test = self()

      holder =
        spawn(fn ->
          {:ok, taken} = HeldBytesBudget.claim(80_000)
          send(test, :taken)

          receive do
            :release -> HeldBytesBudget.release(taken)
          end
        end)

      assert_receive :taken
      # Without wait it is refused at once; with it, it gets the room the
      # holder gives back.
      assert {:error, :budget_exhausted} = BodyRewrite.claim_hold(in_memory, 50_000)
      Process.send_after(holder, :release, 100)
      assert {:ok, claim, _hold} = BodyRewrite.claim_hold(in_memory, 50_000, wait: true)
      HeldBytesBudget.release(claim)
    end
  end

  defp script_type_only do
    [
      Map.merge(
        %{id: Ecto.UUID.generate()},
        Runner.prepare(%{
          on_receive: [
            %{
              "plugin" => "script",
              "settings" => %{"source" => ~s|return req.body, "text/csv"|}
            }
          ]
        })
      )
    ]
  end
end
