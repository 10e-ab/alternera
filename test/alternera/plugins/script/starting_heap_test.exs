defmodule Alternera.Plugins.Script.StartingHeapTest do
  @moduledoc """
  A Script step's Starting heap (`Plugins.Script.StartingHeap`): what it
  takes and refuses, and the heap a call's process then starts with. Its
  reservation is in `Alternera.Plugins.ScriptHeldBytesTest`.
  """
  use ExUnit.Case, async: true

  alias Alternera.Plugin.Provisional.HeapPeak
  alias Alternera.Plugin.Settings, as: PluginSettings
  alias Alternera.Plugins.Script
  alias Alternera.Plugins.Script.ReaperTable
  alias Alternera.Plugins.Script.Sandbox
  alias Alternera.Plugins.Script.Settings
  alias Alternera.Plugins.Script.StartingHeap
  alias Alternera.ScriptStep

  @words_per_kib 128

  defp settings(kib),
    do: %{"direction" => "response", "source" => "return res.body", "starting_heap_kib" => kib}

  @env %{
    req: %{headers: %{}, body: nil, content_type: nil},
    res: %{headers: %{}, body: "{}", content_type: "application/json"},
    own: :res,
    vars: %{},
    mode: :value,
    error: nil,
    tenant_vars: nil,
    allow_secret?: true
  }

  # The words the process of a running call starts with (`min_heap_size`),
  # read while its script loops; the run is ended with its caller.
  defp start_words(limits) do
    source = "while true do end"
    limits = [timeout_ms: 20_000, reaper_table: ReaperTable.table()] ++ limits
    caller = spawn(fn -> Sandbox.run(source, Settings.hash(source), @env, limits) end)
    call = await_call(caller)
    {:garbage_collection, gc} = Process.info(call, :garbage_collection)
    Process.exit(caller, :kill)
    gc[:min_heap_size]
  end

  # The call process stands in the reaper's table once it runs.
  defp await_call(caller, tries \\ 500) do
    {:monitors, monitors} = Process.info(caller, :monitors)

    case for({:process, pid} <- monitors, :ets.member(ReaperTable.table(), pid), do: pid) do
      [call] ->
        call

      [] when tries > 0 ->
        Process.sleep(10)
        await_call(caller, tries - 1)
    end
  end

  test "a call's process starts with it, without it with 256 KiB" do
    automatic = start_words([])
    assert automatic in 32_768..65_536

    set = start_words(starting_heap_kib: 4096)
    # The VM rounds up to its next heap size.
    assert set in 524_288..(524_288 * 2)

    lower = start_words(starting_heap_kib: 64)
    assert lower < automatic

    most = start_words(starting_heap_kib: 262_144, memory_limit: {:flat, 16})
    assert most in 65_536..(65_536 * 2)
  end

  test "it takes 32 to 262144 KiB, absent is automatic" do
    assert {:ok, %{starting_heap_kib: 2048}} = Script.init(settings(2048))

    assert {:ok, %{starting_heap_kib: nil}} =
             Script.init(Map.delete(settings(1), "starting_heap_kib"))

    for refused <- [31, 262_145, 0, -1, "lots", 1.5] do
      assert [%{key: ["starting_heap_kib"]}] = PluginSettings.errors(Script, settings(refused))
    end
  end

  test "it is at most 1/32 of the call's limit" do
    assert StartingHeap.words(2048, 16_777_216) == 2048 * @words_per_kib
    assert StartingHeap.words(262_144, 16_777_216) == 524_288
  end

  # A collection copies the heap, and the copies count against the limit.
  test "a call started at the most its limit allows lives through its collections" do
    source = "local n = 0 for i = 1, 600000 do n = n + i end return n"

    for mib <- [1, 2, 3, 4, 7, 12, 16, 24, 48, 64, 100, 200] do
      for set <- [[], [starting_heap_kib: 262_144]] do
        limits = [memory_limit: {:flat, mib}] ++ set
        result = Sandbox.run(source, Settings.hash(source), @env, limits)
        assert {mib, set, {:ok, 180_000_300_000, nil}} == {mib, set, result}
      end
    end
  end

  # Started at an eighth of 5 and 8 MiB, the worker was stopped. Under 5 MiB
  # some bodies stop it from the automatic start too.
  test "a record worker at the most its limit allows gets through a long body" do
    body =
      "[" <>
        Enum.map_join(1..4000, ",", &~s({"id":#{&1},"name":"row #{&1}","v":[1,2,3,4,5]})) <> "]"

    for mib <- [5, 6, 8] do
      opts =
        ScriptStep.init!(%{
          "direction" => "response",
          "source" => "function each(r) r.seen = true return r end",
          "memory_limit" => %{"mode" => "flat", "mib" => mib},
          "starting_heap_kib" => 262_144
        })

      context = %{phase: :response_body, tenant_id: nil, step_id: "map"}
      assert {:ok, [], {filter, state}} = ScriptStep.stream_init(opts, context)

      state =
        for(<<piece::binary-size(16_000) <- body>>, do: piece)
        |> Enum.reduce(state, fn piece, state ->
          assert {^mib, {:ok, _out, state}} = {mib, filter.chunk(piece, state)}
          state
        end)

      filter.abort(:closed, state)
    end
  end

  test "a call of a step that sets it notes its peak, whatever it takes in" do
    source = "return 1"

    for {set, noted?} <- [{[], false}, {[starting_heap_kib: 256], true}] do
      _ = HeapPeak.take()
      assert {:ok, 1, nil} = Sandbox.run(source, Settings.hash(source), @env, set)
      assert is_map(HeapPeak.take()) == noted?
    end
  end

  test "only one over 1 MiB is reserved" do
    assert StartingHeap.reserved_bytes(nil, 16_777_216) == 0
    assert StartingHeap.reserved_bytes(1024, 16_777_216) == 0
    assert StartingHeap.reserved_bytes(1025, 16_777_216) == 1025 * 1024
    assert StartingHeap.reserved_bytes(4096, 65_536) == 0
  end
end
