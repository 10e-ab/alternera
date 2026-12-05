defmodule Alternera.Proxy.Streaming.BodyRewriteSpoolTest do
  @moduledoc """
  A compressed body held as a file is decoded into a spool of its own
  (`hold.spool`), never read whole into memory; the decoded file is
  released unless the result carries it. A body the steps leave over the
  threshold goes on in a file the runner wrote it out to, released here
  when the result does not carry it, and is compressed again as it is
  read, into a file of its own when the output is over 64 KiB.
  """
  # async: false: the storage directory is the global :storage_paths config,
  # `read_calls/1` traces every process, and the claim_hold tests set the
  # node's `HeldBytesBudget` limit.
  use ExUnit.Case, async: false

  alias Alternera.BodyStorage
  alias Alternera.Compression
  alias Alternera.Pipelines.Runner
  alias Alternera.Proxy.BodySpool
  alias Alternera.Proxy.HeldBytesBudget
  alias Alternera.Proxy.HeldDiskBudget
  alias Alternera.Proxy.Streaming.BodyRewrite

  @tenant_id "11111111-2222-4333-8444-555555555555"
  @append [%{"action" => "append", "value" => "!"}]
  @json_noop [%{"action" => "json_remove", "field" => "missing"}]

  setup do
    scratch = Path.join(System.tmp_dir!(), "rewrite_spool_#{System.unique_integer([:positive])}")
    File.mkdir_p!(scratch)
    prev = Application.get_env(:alternera, :storage_paths, [])

    Application.put_env(
      :alternera,
      :storage_paths,
      Keyword.put(prev, :body_storage_dir, scratch)
    )

    on_exit(fn ->
      Application.put_env(:alternera, :storage_paths, prev)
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

  defp edited_files,
    do: Path.wildcard(Path.join(BodyStorage.date_dir(@tenant_id, Date.utc_today()), "*-edited*"))

  defp encoded_files,
    do: Path.wildcard(Path.join(BodyStorage.date_dir(@tenant_id, Date.utc_today()), "*-encoded*"))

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

  test "a changed body over the threshold goes on in the runner's file, the decoded file gone",
       %{scratch: scratch} do
    plain = :binary.copy("a", 8_000)
    entity = file_body(scratch, :zlib.gzip(plain))

    # The steps' body is written out (`Runner`'s `settle_body/4`) and
    # compressed again as it is read; the output is small, so inline.
    assert {:ok, {:inline, encoded}, {:file, path, _size} = decoded, _, nil} =
             BodyRewrite.rewrite(entity, "gzip", hold(100_000), pipelines(@append), :request)

    assert File.read!(path) == plain <> "!"
    assert Path.basename(path) =~ "-held-request-edited-"
    assert :zlib.gunzip(encoded) == plain <> "!"
    assert decoded_files() == []
    assert HeldBytesBudget.stats().held_bytes == 0

    BodySpool.release_body(decoded)
    assert edited_files() == []
  end

  test "a file the runner made is released when a step answers after the edit",
       %{scratch: scratch} do
    entity = file_body(scratch, :binary.copy("a", 8_000))

    answering = [
      Map.merge(
        %{id: Ecto.UUID.generate()},
        Runner.prepare(%{
          on_receive: [
            %{"plugin" => "transform", "settings" => %{"actions" => @append}},
            %{"plugin" => "respond", "settings" => %{"status" => 201, "body" => "answered"}}
          ]
        })
      )
    ]

    assert {:unchanged, _outcomes, %{stop: %{status: :respond}}} =
             BodyRewrite.rewrite(
               entity,
               nil,
               hold(100_000),
               answering,
               :request,
               "text/plain",
               Runner.exchange(nil)
             )

    assert edited_files() == []
  end

  describe "a file body compressed again" do
    # A JSON body whose compressed form is over the encoded spool's 64 KiB
    # threshold: hex pads compress about two to one.
    setup do
      items =
        for i <- 0..2_000,
            do: %{"id" => i, "pad" => Base.encode16(:crypto.strong_rand_bytes(40))}

      {:ok, json: ~s({"meta":{"n":1},"items":) <> Jason.encode!(items) <> "}"}
    end

    @set_n [%{"action" => "json_set", "field" => "meta.n", "value" => "2"}]

    for coding <- ~w(gzip deflate br zstd) do
      test "is compressed as it is read into a file of its own (#{coding})",
           %{scratch: scratch, json: json} do
        coding = unquote(coding)
        {:ok, compressed} = Compression.compress(json, coding)
        entity = file_body(scratch, compressed)

        {result, reads} =
          read_calls(fn ->
            BodyRewrite.rewrite(entity, coding, hold(1_000_000), pipelines(@set_n), :request)
          end)

        assert {:ok, {:file, path, size} = sent, {:file, _, _} = decoded, _outcomes, nil} =
                 result

        # Decoded into a spool, edited over it, written out and compressed
        # again: no step of it read a body whole.
        assert reads == 0
        assert Path.basename(path) =~ "-held-request-encoded-"
        assert size == File.stat!(path).size
        expected = String.replace(json, ~s({"meta":{"n":1}), ~s({"meta":{"n":2}), global: false)

        assert {:ok, ^expected} =
                 Compression.decompress_capped(File.read!(path), coding, size * 4)

        assert HeldBytesBudget.stats().held_bytes == 0

        BodySpool.release_body(sent)
        BodySpool.release_body(decoded)
        assert encoded_files() == []
        assert edited_files() == []
      end
    end

    test "a small output comes back inline", %{scratch: scratch} do
      plain = :binary.copy("a", 8_000)
      entity = file_body(scratch, :zlib.gzip(plain))

      assert {:ok, {:inline, encoded}, {:file, _, _} = decoded, _, nil} =
               BodyRewrite.rewrite(entity, "gzip", hold(100_000), pipelines(@append), :request)

      assert :zlib.gunzip(encoded) == plain <> "!"
      assert encoded_files() == []
      BodySpool.release_body(decoded)
    end

    test "a disk budget with no room sends the original and drops every file",
         %{scratch: scratch, json: json} do
      {budget, entity} = tight_disk(scratch, json)

      assert {:skip, "held-disk budget"} =
               BodyRewrite.rewrite(
                 entity,
                 "gzip",
                 put_in(hold(1_000_000), [:spool, :disk_budget], budget),
                 bypassing(pipelines(@set_n)),
                 :request
               )

      assert encoded_files() == []
      assert edited_files() == []
      assert decoded_files() == []

      # The spool it was compressed into gave its claim back. The decoded
      # and the edited file are released against the instance's budget
      # (`BodySpool.release_body/1`), so their claims stay in this one.
      assert %{files: 2} = HeldDiskBudget.stats(budget)
    end

    test "a refusing pipeline's step fails as the disk budget's load: 503 with Retry-After",
         %{scratch: scratch, json: json} do
      {budget, entity} = tight_disk(scratch, json)

      assert {:unchanged, [[outcome]], %{stop: stop}} =
               BodyRewrite.rewrite(
                 entity,
                 "gzip",
                 put_in(hold(1_000_000), [:spool, :disk_budget], budget),
                 pipelines(@set_n),
                 :request,
                 "application/json",
                 Runner.exchange(nil)
               )

      assert outcome.error_type == "body_unavailable"
      assert stop.error.status == 503
      assert stop.error.retry_after_ms == 2_000
      assert stop.error.message =~ "cannot be compressed again"
      assert encoded_files() == []
      assert edited_files() == []
    end
  end

  # A disk budget of its own with room for the decoded spool (one step)
  # and the edited file (its size, claimed whole) and none for the file
  # the body is compressed again into, which claims a step at its spill.
  defp tight_disk(scratch, json) do
    budget = :"rewrite_spool_disk_#{System.unique_integer([:positive])}"
    limit = HeldDiskBudget.step_bytes() + byte_size(json) + 1_000
    start_supervised!({HeldDiskBudget, name: budget, limit_bytes: limit})
    {budget, file_body(scratch, :zlib.gzip(json))}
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
      waiter = Task.async(fn -> BodyRewrite.claim_hold(in_memory, 50_000, wait: true) end)

      # In the line (the module is serial: the only claim waiting) before
      # the holder gives its room back.
      Alternera.TestHelpers.assert_eventually(fn ->
        assert HeldBytesBudget.stats().waiting == 1
      end)

      send(holder, :release)
      assert {:ok, claim, _hold} = Task.await(waiter, 5_000)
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

  # A body held in a file that the steps edit only at JSON paths (a
  # Transform of JSON actions) is edited over the file, never read whole,
  # and goes on in the runner's file, which the entity sent is as well.
  test "a JSON edit of a file body is made over the file and goes on in the runner's file",
       %{scratch: scratch} do
    items = for i <- 0..200, do: %{"id" => i, "pad" => String.duplicate("p", 40)}
    json = ~s({"meta":{"n":1},"items":) <> Jason.encode!(items) <> "}"
    entity = file_body(scratch, json)
    set_id = [%{"action" => "json_set", "field" => "meta.n", "value" => "2"}]

    {result, reads} =
      read_calls(fn ->
        BodyRewrite.rewrite(entity, nil, hold(100_000), pipelines(set_id), :request)
      end)

    assert {:ok, {:file, path, size} = sent, sent, _outcomes, nil} = result
    expected = String.replace(json, ~s({"meta":{"n":1}), ~s({"meta":{"n":2}), global: false)
    assert File.read!(path) == expected
    assert size == byte_size(expected)
    assert Path.basename(path) =~ "-held-request-edited-"
    assert reads == 0
    assert File.read!(elem(entity, 1)) == json

    BodySpool.release_body(sent)
    assert edited_files() == []
  end

  # How often `Body.read/1` ran, in any process, while `fun` ran.
  defp read_calls(fun) do
    mfa = {Alternera.Plugin.Body, :read, 1}
    :erlang.trace_pattern(mfa, true, [:local])
    :erlang.trace(:all, true, [:call, {:tracer, self()}])

    try do
      result = fun.()
      :erlang.trace(:all, false, [:call])
      # Every trace message made so far is in the mailbox before this one.
      ref = :erlang.trace_delivered(:all)
      {result, count_reads(ref, 0)}
    after
      :erlang.trace(:all, false, [:call])
      :erlang.trace_pattern(mfa, false, [:local])
    end
  end

  defp count_reads(ref, n) do
    receive do
      {:trace, _pid, :call, {Alternera.Plugin.Body, :read, _}} -> count_reads(ref, n + 1)
      {:trace_delivered, :all, ^ref} -> n
    end
  end
end
