defmodule Alternera.Proxy.BodySpoolTest do
  # async: false: the storage directory is the global :storage_paths config
  # (see body_tee_test.exs).
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Alternera.BodyStorage
  alias Alternera.Plugin.Body
  alias Alternera.Proxy.BodySpool
  alias Alternera.Proxy.HeldBytesBudget
  alias Alternera.Proxy.HeldDiskBudget

  @tenant_id "11111111-2222-4333-8444-555555555555"
  @threshold 1024

  setup do
    scratch =
      Path.join(System.tmp_dir!(), "body_spool_test_#{System.unique_integer([:positive])}")

    File.mkdir_p!(scratch)
    prev = Application.get_env(:alternera, :storage_paths, [])

    Application.put_env(
      :alternera,
      :storage_paths,
      Keyword.put(prev, :body_storage_dir, scratch)
    )

    # config/test.exs silences the logger; the failure log is the contract.
    Logger.put_module_level(BodySpool, :error)

    on_exit(fn ->
      Logger.delete_module_level(BodySpool)
      Application.put_env(:alternera, :storage_paths, prev)
      File.chmod(scratch, 0o755)
      _ = File.rm_rf(scratch)
    end)

    {:ok, scratch: scratch}
  end

  defp open(opts \\ []) do
    [
      exchange_id: "0192f0aa-0000-7000-8000-00000000abcd",
      side: :request,
      threshold: @threshold,
      tenant_id: @tenant_id,
      url: "http://api.example.com/upload",
      content_type: "application/json"
    ]
    |> Keyword.merge(opts)
    |> BodySpool.open()
  end

  defp feed_all(spool, chunks) do
    Enum.reduce(chunks, spool, fn chunk, spool ->
      {:ok, spool} = BodySpool.feed(spool, chunk)
      spool
    end)
  end

  describe "under or at the threshold" do
    test "the body stays in memory" do
      spool = feed_all(open(), ["abc", "def"])
      assert BodySpool.size(spool) == 6
      assert BodySpool.to_body(spool) == {:ok, {:inline, "abcdef"}}
    end

    test "a body of exactly the threshold is inline" do
      bytes = :binary.copy("a", @threshold)
      spool = feed_all(open(), [bytes])
      assert BodySpool.to_body(spool) == {:ok, {:inline, bytes}}
    end

    test "an empty body is inline" do
      assert BodySpool.to_body(open()) == {:ok, {:inline, ""}}
    end
  end

  test "an exchange id with a `_` is refused: the sweep could not match its file" do
    assert_raise ArgumentError, fn -> open(exchange_id: "ex_1") end
  end

  test "a side held_file?/1 does not name is refused: the sweep could not match its file" do
    for side <- ["streamed-request", "streamed-response", "call-raw", :response] do
      assert %BodySpool{} = open(side: side), inspect(side)
    end

    for side <- ["other", "streamed-call", "request_x", "request-raw-decoded", nil] do
      assert_raise ArgumentError, fn -> open(side: side) end
    end
  end

  describe "keep_fresh/1" do
    test "moves a spilled file's modification time; a spool in memory has no file" do
      in_memory = open() |> feed_all(["abc"])
      assert BodySpool.keep_fresh(in_memory) == in_memory

      spool = feed_all(open(side: "streamed-response"), [:binary.copy("x", @threshold + 1)])
      path = spool.tee.file_path
      old = System.os_time(:second) - 7_200
      File.touch!(path, old)

      spool = BodySpool.keep_fresh(spool)
      assert File.stat!(path, time: :posix).mtime > old

      # At most once a minute: a second call right after does not touch.
      File.touch!(path, old)
      assert BodySpool.keep_fresh(spool) == spool
      assert File.stat!(path, time: :posix).mtime == old

      BodySpool.discard(spool)
    end
  end

  describe "held_file?/1" do
    test "names every spool file and its links, never a recorded body" do
      for name <- [
            "ex1-held-request_api.bin",
            "ex1-held-response_api.json",
            "ex1-held-call_api.bin",
            "ex1-held-call-raw_api.bin",
            "ex1-held-request-decoded_api.bin",
            "ex1-held-request-entity_api.bin",
            "ex1-held-streamed-request_api.bin",
            "ex1-held-streamed-response_api.json",
            "ex1-held-response_api.bin.link-42",
            "ex1-held-response-edited-7_api.json"
          ] do
        assert BodyStorage.held_file?("/storage/tenants/t/2026/10/11/" <> name), name
      end

      for name <- [
            "ex2_api-held-request_v1.json",
            "ex2-rewritten-request_api.bin",
            "ex2_api-held-streamed-response_v1.json",
            "ex2-held-other_api.bin",
            "ex2-held-streamed-call_api.bin",
            "ex2-held-request.bin"
          ] do
        refute BodyStorage.held_file?(name), name
      end
    end

    test "edited_file?/1 names only a step's own result file" do
      assert BodyStorage.edited_file?("/s/t/2026/10/11/ex1-held-response-edited-7_api.json")
      assert BodyStorage.edited_file?("ex1-held-request-edited-12_api.bin")
      refute BodyStorage.edited_file?("ex1-held-response_api.json")
      refute BodyStorage.edited_file?("ex1-held-response-decoded_api.json")
      refute BodyStorage.edited_file?("ex1-held-response-edited-x_api.json")
    end
  end

  describe "remove_edited/2" do
    test "removes the result a step's dead process left, with its disk claim; a name that is not digits removes nothing" do
      budget = :"edited_disk_budget_#{System.unique_integer([:positive])}"
      start_supervised!({HeldDiskBudget, name: budget, limit_bytes: 10 * 1024 * 1024})

      opts = [
        exchange_id: "0192f0aa-0000-7000-8000-00000000abce",
        side: :response,
        threshold: @threshold,
        tenant_id: @tenant_id,
        url: "http://api.example.com/upload",
        content_type: "application/json",
        disk_budget: budget
      ]

      # The step's process spills its result and ends without closing it.
      task =
        Task.async(fn ->
          {:ok, spool} = BodySpool.open_edited(opts, "7")
          {:ok, _spool} = BodySpool.feed(spool, String.duplicate("x", 100_000))
          :spilled
        end)

      assert :spilled = Task.await(task)

      dir = BodyStorage.date_dir(@tenant_id, Date.utc_today())
      [path] = Path.wildcard(Path.join(dir, "*-edited-7_*"))
      assert %{files: 1} = HeldDiskBudget.stats(budget)

      Logger.put_module_level(BodySpool, :warning)
      log = capture_log(fn -> assert :ok = BodySpool.remove_edited(opts, "*") end)
      assert log =~ "a spool name is digits"
      assert File.exists?(path)
      assert %{files: 1} = HeldDiskBudget.stats(budget)

      assert :ok = BodySpool.remove_edited(opts, "7")
      refute File.exists?(path)
      assert %{held_bytes: 0, files: 0} = HeldDiskBudget.stats(budget)
    end
  end

  describe "over the threshold" do
    test "the body is written to one file, byte for byte" do
      bytes = :crypto.strong_rand_bytes(5 * @threshold + 3)
      chunks = for <<chunk::binary-size(700) <- bytes>>, do: chunk
      rest = binary_part(bytes, 700 * length(chunks), byte_size(bytes) - 700 * length(chunks))

      spool = feed_all(open(), chunks ++ [rest])
      assert BodySpool.size(spool) == byte_size(bytes)

      assert {:ok, {:file, path, size}} = BodySpool.to_body(spool)
      assert size == byte_size(bytes)
      assert File.read!(path) == bytes
    end

    test "the file carries <exchange>-held-<side> and lives in the tenant's date directory" do
      spool = feed_all(open(side: :response), [:binary.copy("x", @threshold + 1)])
      {:ok, {:file, path, _}} = BodySpool.to_body(spool)

      assert Path.basename(path) =~ ~r/^0192f0aa-0000-7000-8000-00000000abcd-held-response_/
      assert Path.dirname(path) == BodyStorage.date_dir(@tenant_id, Date.utc_today())
      assert BodyStorage.held_file?(path)
    end

    test "the file is readable by the proxy's own user only" do
      spool = feed_all(open(), [:binary.copy("x", @threshold + 1)])
      {:ok, {:file, path, _}} = BodySpool.to_body(spool)

      assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o600
    end

    test "spools whatever the tenant's save_large_payload_to_file_domains say" do
      # The spool is not a recording: the domains decide where a recorded
      # body goes, never whether a held one spills.
      spool = feed_all(open(url: "http://not-listed.example/"), [:binary.copy("x", 2000)])
      assert {:ok, {:file, _path, 2000}} = BodySpool.to_body(spool)
    end

    test "spilling emits a telemetry event naming the file" do
      ref = make_ref()
      test_pid = self()

      :telemetry.attach(
        ref,
        [:alternera, :body_spool, :spilled],
        fn _event, measurements, metadata, _ -> send(test_pid, {ref, measurements, metadata}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(ref) end)

      spool = feed_all(open(), ["small", :binary.copy("x", 2000), "more"])
      {:ok, {:file, path, _}} = BodySpool.to_body(spool)

      assert_received {^ref, %{threshold: @threshold}, %{path: ^path, record_id: record_id}}
      assert record_id =~ "-held-request"
      refute_received {^ref, _, _}
    end

    test "Body.release/1 removes the file" do
      spool = feed_all(open(), [:binary.copy("x", 2000)])
      {:ok, {:file, path, _} = body} = BodySpool.to_body(spool)
      assert Body.release(body) == :ok
      refute File.exists?(path)
    end
  end

  # A spool nothing but the recording reads (a streamed body as sent) is
  # opened with the tenant's recording limit as `:max_size`: the recorder
  # keeps a body's start past it, so the rest is counted, not written.
  describe "with a max_size" do
    test "the file stops at the cap; to_recorded_body/1 gives it with the whole size" do
      bytes = :crypto.strong_rand_bytes(5_000)

      spool =
        feed_all(open(max_size: 3_000), [
          binary_part(bytes, 0, 2_500),
          binary_part(bytes, 2_500, 2_500)
        ])

      assert BodySpool.size(spool) == 5_000
      assert {:ok, {:file, path, 3_000}, 5_000} = BodySpool.to_recorded_body(spool)
      assert File.read!(path) == binary_part(bytes, 0, 3_000)
    end

    test "a cap under the threshold keeps the start in memory" do
      spool = feed_all(open(max_size: 500), [:binary.copy("x", 400), :binary.copy("y", 1_600)])

      assert {:ok, {:inline, kept}, 2_000} = BodySpool.to_recorded_body(spool)
      assert kept == :binary.copy("x", 400) <> :binary.copy("y", 100)
    end

    test "a body within the cap is whole" do
      spool = feed_all(open(max_size: 3_000), [:binary.copy("x", 2_000)])
      assert {:ok, {:file, _path, 2_000}, 2_000} = BodySpool.to_recorded_body(spool)
    end

    test "a spool without a cap gives the whole body and its size" do
      spool = feed_all(open(), [:binary.copy("x", 2_000)])
      assert {:ok, {:file, _path, 2_000}, 2_000} = BodySpool.to_recorded_body(spool)

      assert {:ok, {:inline, "abc"}, 3} =
               open() |> feed_all(["abc"]) |> BodySpool.to_recorded_body()
    end

    # A spool the steps read is never capped; one that was is no body for them.
    test "to_body/1 gives a capped spool up as failed, with its file" do
      spool = feed_all(open(max_size: 3_000), [:binary.copy("x", 5_000)])
      assert {:error, :spool_failed} = BodySpool.to_body(spool)

      assert Path.wildcard(
               Path.join(BodyStorage.date_dir(@tenant_id, Date.utc_today()), "*-held-*")
             ) == []
    end

    test "keep_fresh/1 moves a capped file's modification time" do
      spool = feed_all(open(max_size: 3_000), [:binary.copy("x", 5_000)])
      path = spool.tee.file_path
      File.touch!(path, System.os_time(:second) - 3_600)
      %BodySpool{touched_at: touched} = BodySpool.keep_fresh(spool)

      assert is_integer(touched)
      assert File.stat!(path, time: :posix).mtime > System.os_time(:second) - 60
      BodySpool.discard(spool)
    end
  end

  describe "discard/1" do
    test "removes a partial file" do
      spool = feed_all(open(), [:binary.copy("x", 2000)])
      [path] = Path.wildcard(Path.join(BodyStorage.date_dir(@tenant_id, Date.utc_today()), "*"))
      assert File.exists?(path)

      assert BodySpool.discard(spool) == :ok
      refute File.exists?(path)
    end

    test "is a no-op for a spool still in memory" do
      assert open() |> feed_all(["abc"]) |> BodySpool.discard() == :ok
    end
  end

  describe "a spool that cannot write" do
    test "an unwritable storage directory fails the feed that spills, with an error log",
         %{scratch: scratch} do
      File.chmod!(scratch, 0o500)

      log =
        capture_log(fn ->
          {:ok, spool} = BodySpool.feed(open(), "abc")
          more = :binary.copy("x", 2000)

          # The failure came at the spill: every byte fed is handed back.
          assert BodySpool.feed(spool, more) == {:error, :spool_failed, "abc" <> more}
        end)

      assert log =~ "spool failed"
      assert Path.wildcard(Path.join(scratch, "**/*-held-*")) == []
    end
  end

  describe "the disk budget" do
    setup do
      budget = :"spool_disk_budget_#{System.unique_integer([:positive])}"
      start_supervised!({HeldDiskBudget, name: budget, limit_bytes: 10 * 1024 * 1024})
      Logger.put_module_level(BodySpool, :warning)
      {:ok, budget: budget}
    end

    test "a spilled file claims a step at a time as it grows", %{budget: budget} do
      spool = open(disk_budget: budget) |> feed_all([:binary.copy("x", 2000)])
      step = HeldDiskBudget.step_bytes()
      assert %{held_bytes: ^step, files: 1} = HeldDiskBudget.stats(budget)

      {:ok, body} = BodySpool.to_body(spool)
      Body.release(body)
      BodySpool.discard(spool)
      assert %{held_bytes: 0, files: 0} = HeldDiskBudget.stats(budget)
    end

    # The sender says the length and need not send it: claimed whole, a few
    # stalled bodies took the budget of every tenant.
    test "a declared length is claimed a step at a time", %{budget: budget} do
      step = HeldDiskBudget.step_bytes()

      spools =
        for _ <- 1..2,
            do:
              open(disk_budget: budget, declared: 1024 * 1024 * 1024)
              |> feed_all([:binary.copy("x", 2000)])

      assert HeldDiskBudget.stats(budget).held_bytes == 2 * step
      Enum.each(spools, &BodySpool.discard/1)
    end

    test "the last step of a declared length is what is left of it", %{budget: budget} do
      step = HeldDiskBudget.step_bytes()
      declared = step + 1_000

      spool =
        open(disk_budget: budget, declared: declared)
        |> feed_all([:binary.copy("x", step), :binary.copy("x", 1_000)])

      assert HeldDiskBudget.stats(budget).held_bytes == declared
      BodySpool.discard(spool)
    end

    test "the sweep keeps the claims of a live spool: its file exists before it claims" do
      budget = :"spool_swept_budget_#{System.unique_integer([:positive])}"

      start_supervised!(
        {HeldDiskBudget, name: budget, limit_bytes: 10 * 1024 * 1024, sweep_ms: 5},
        id: budget
      )

      spool = open(disk_budget: budget) |> feed_all([:binary.copy("x", 2000)])
      {:ok, spool} = BodySpool.feed(spool, :binary.copy("y", 2000))
      Process.sleep(50)

      step = HeldDiskBudget.step_bytes()
      assert %{held_bytes: ^step, files: 1} = HeldDiskBudget.stats(budget)
      BodySpool.discard(spool)
      assert %{held_bytes: 0, files: 0} = HeldDiskBudget.stats(budget)
    end

    test "a declared length under a step claims its own size", %{budget: budget} do
      spool = open(disk_budget: budget, declared: 3000) |> feed_all([:binary.copy("x", 3000)])

      assert %{held_bytes: 3000, files: 1} = HeldDiskBudget.stats(budget)
      BodySpool.discard(spool)
      assert %{held_bytes: 0} = HeldDiskBudget.stats(budget)
    end

    test "a full budget at the spill hands every byte back as :disk_budget",
         %{budget: budget, scratch: scratch} do
      HeldDiskBudget.set_limit(1, budget)

      log =
        capture_log(fn ->
          {:ok, spool} = BodySpool.feed(open(disk_budget: budget), "abc")
          more = :binary.copy("x", 2000)
          assert BodySpool.feed(spool, more) == {:error, :disk_budget, "abc" <> more}
        end)

      assert log =~ "disk budget"
      assert Path.wildcard(Path.join(scratch, "**/*-held-*")) == []
      assert %{held_bytes: 0, files: 0} = HeldDiskBudget.stats(budget)
    end

    test "a budget full mid-file loses the bytes written: nothing is recovered",
         %{budget: budget, scratch: scratch} do
      HeldDiskBudget.set_limit(HeldDiskBudget.step_bytes(), budget)
      spool = open(disk_budget: budget) |> feed_all([:binary.copy("x", 2000)])

      capture_log(fn ->
        more = :binary.copy("y", HeldDiskBudget.step_bytes())
        assert BodySpool.feed(spool, more) == {:error, :disk_budget, nil}
      end)

      assert Path.wildcard(Path.join(scratch, "**/*-held-*")) == []
      assert %{held_bytes: 0, files: 0} = HeldDiskBudget.stats(budget)
    end

    test "an open file's next bytes are claimed before they are written", %{budget: budget} do
      step = HeldDiskBudget.step_bytes()
      HeldDiskBudget.set_limit(step, budget)

      capture_log(fn ->
        spool =
          open(
            disk_budget: budget,
            recording: true,
            max_size: 2 * step,
            side: "streamed-response"
          )
          |> feed_all([:binary.copy("a", 2000), :binary.copy("b", step)])

        # The second write would pass the one step claimed at the spill: it
        # is refused unwritten, and the file keeps the 2000 bytes it has.
        assert {:ok, {:file, path, 2000}, _size} = BodySpool.to_recorded_body(spool)
        assert File.stat!(path).size == 2000
        File.rm!(path)
      end)
    end

    test "release_body/2 gives a released body's claim back at once", %{budget: budget} do
      spool = open(disk_budget: budget) |> feed_all([:binary.copy("x", 2000)])
      assert %{files: 1} = HeldDiskBudget.stats(budget)

      {:ok, {:file, path, _size} = body} = BodySpool.to_body(spool)
      BodySpool.release_body(body, budget)
      refute File.exists?(path)
      assert %{held_bytes: 0, files: 0} = HeldDiskBudget.stats(budget)
    end

    test "a recording spool stops where the budget is full and keeps its start",
         %{budget: budget} do
      HeldDiskBudget.set_limit(1, budget)

      capture_log(fn ->
        spool =
          open(
            disk_budget: budget,
            recording: true,
            max_size: 1_000_000,
            side: "streamed-response"
          )
          |> feed_all([:binary.copy("a", 2000), :binary.copy("b", 3000)])

        assert BodySpool.size(spool) == 5000
        assert {:ok, {:file, path, 2000}, 5000} = BodySpool.to_recorded_body(spool)
        assert File.read!(path) == :binary.copy("a", 2000)

        # The start the spill wrote before it could claim is on disk, so it
        # is counted, over the limit, and a claim after it is refused.
        assert %{held_bytes: 2000, files: 1} = HeldDiskBudget.stats(budget)
        HeldDiskBudget.set_limit(10_000, budget)
        assert {:error, :budget_exhausted} = HeldDiskBudget.grow("other", 9_000, budget)

        HeldDiskBudget.release(path, budget)
        assert %{held_bytes: 0, files: 0} = HeldDiskBudget.stats(budget)
        File.rm!(path)
      end)
    end
  end

  describe "the held-bytes budget" do
    # A held body of unknown length claims memory a step at a time
    # (`:memory_claim`); a step the budget refuses spills the spool early.
    setup do
      memory = :"spool_memory_budget_#{System.unique_integer([:positive])}"
      start_supervised!({HeldBytesBudget, name: memory, limit_bytes: 200_000})
      disk = :"spool_disk_budget_#{System.unique_integer([:positive])}"
      start_supervised!({HeldDiskBudget, name: disk, limit_bytes: 10 * 1024 * 1024})
      Logger.put_module_level(BodySpool, :warning)
      {:ok, memory: memory, disk: disk}
    end

    defp memory_spool(memory, disk, first, threshold) do
      {:ok, claim} = HeldBytesBudget.claim(first, memory)
      spool = open(threshold: threshold, disk_budget: disk, memory_claim: {claim, first})
      {spool, claim}
    end

    test "grows its claim in steps as the body comes, never past the threshold",
         %{memory: memory, disk: disk} do
      {spool, claim} = memory_spool(memory, disk, 1000, 150_000)

      spool = feed_all(spool, [:binary.copy("a", 900)])
      assert %{held_bytes: 1000} = HeldBytesBudget.stats(memory)

      # Past the claim: a step of at least 64 KiB, not the bytes alone.
      spool = feed_all(spool, [:binary.copy("b", 200)])
      assert %{held_bytes: 66_536} = HeldBytesBudget.stats(memory)

      # The next step doubles what it has, cut at the threshold.
      spool = feed_all(spool, [:binary.copy("c", 70_000)])
      assert %{held_bytes: 133_072} = HeldBytesBudget.stats(memory)
      spool = feed_all(spool, [:binary.copy("d", 70_000)])
      assert %{held_bytes: 150_000} = HeldBytesBudget.stats(memory)
      refute BodySpool.spilled?(spool)

      BodySpool.discard(spool)
      HeldBytesBudget.release(claim)
      assert %{held_bytes: 0} = HeldBytesBudget.stats(memory)
    end

    test "a step the budget refuses spills to the file, byte for byte",
         %{memory: memory, disk: disk} do
      {spool, claim} = memory_spool(memory, disk, 1000, 150_000)
      {:ok, other} = HeldBytesBudget.claim(150_000, memory)

      spool = feed_all(spool, [:binary.copy("a", 900), :binary.copy("b", 5000)])
      assert BodySpool.spilled?(spool)
      assert %{held_bytes: 151_000} = HeldBytesBudget.stats(memory)
      assert %{files: 1} = HeldDiskBudget.stats(disk)

      {:ok, {:file, path, 5900} = body} = BodySpool.to_body(spool)
      assert File.read!(path) == :binary.copy("a", 900) <> :binary.copy("b", 5000)
      BodySpool.release_body(body, disk)

      HeldBytesBudget.release(other)
      HeldBytesBudget.release(claim)
    end

    test "with the disk budget full too, the feed hands every byte back",
         %{memory: memory, disk: disk} do
      {spool, claim} = memory_spool(memory, disk, 1000, 150_000)
      {:ok, other} = HeldBytesBudget.claim(150_000, memory)
      HeldDiskBudget.set_limit(1, disk)

      capture_log(fn ->
        {:ok, spool} = BodySpool.feed(spool, "abc")
        more = :binary.copy("x", 5000)
        assert BodySpool.feed(spool, more) == {:error, :disk_budget, "abc" <> more}
      end)

      HeldBytesBudget.release(other)
      HeldBytesBudget.release(claim)
    end
  end
end
