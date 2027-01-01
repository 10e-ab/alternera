defmodule Alternera.Plugins.ScriptHeldBytesTest do
  @moduledoc """
  A Script call claims room for all it takes in (`Script.Sandbox.input_bytes/1`)
  through the plugin host before it runs (`Plugin.Host.claim_held_bytes/2`),
  at its own memory factor (`Script.memory_factor/1`): 6 times the bytes
  for a script that hands the body on as a string, 22 for one that decodes
  it, 52 for one that runs it through a string function built on a list of
  characters, nothing within the inline threshold. With no room now it fails as
  `memory_limit` (503 with a `Retry-After` for a request, 502 for a
  response); with a claim that could never fit, as `body_too_large`.
  """
  # async: false — the held-bytes budget's limit is the instance's.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Alternera.Plugin.Provisional.HeapPeak
  alias Alternera.Plugin.Provisional.StepHeap
  alias Alternera.Plugins.Script
  alias Alternera.Proxy.HeldBytesBudget
  alias Alternera.ScriptStep

  @context %{
    tenant_id: "00000000-0000-0000-0000-000000000000",
    pipeline_id: "00000000-0000-0000-0000-000000000001",
    pipeline_name: "script",
    step: 0,
    content_type: "text/plain"
  }

  # Built at run time: a literal binary sits in the module's literal area
  # and counts toward no process's memory.
  defp large, do: :binary.copy("x", 1_000_000)

  setup do
    before = HeldBytesBudget.set_limit(200_000_000)
    on_exit(fn -> HeldBytesBudget.set_limit(before) end)
    :ok
  end

  defp run(direction, body, phase, source \\ nil) do
    {:ok, opts} =
      ScriptStep.init(%{
        "direction" => direction,
        "language" => "lua",
        "source" => source || "return #{if direction == "request", do: "req", else: "res"}.body"
      })

    ScriptStep.run(body, opts, Map.put(@context, :phase, phase), [])
  end

  test "a call claims six times what it takes in while it runs" do
    test = self()
    base = HeldBytesBudget.stats().held_bytes

    :telemetry.attach(
      "script-held-bytes-#{inspect(test)}",
      [:alternera, :held_bytes_budget, :exhausted],
      fn _event, _measurements, _meta, _config -> send(test, :exhausted) end,
      nil
    )

    on_exit(fn -> :telemetry.detach("script-held-bytes-#{inspect(test)}") end)

    # Room for one claim of 6 MB on top of what is held: a second one
    # made while the first runs would be refused, so a pass shows it was
    # claimed and given back.
    HeldBytesBudget.set_limit(base + 9_000_000)
    assert {:ok, _writes, _summary} = run("response", large(), :response_body)
    assert {:ok, _writes, _summary} = run("response", large(), :response_body)
    assert HeldBytesBudget.stats().held_bytes == base
    refute_received :exhausted
  end

  test "with no room now a request's call fails at 503 with a Retry-After" do
    HeldBytesBudget.set_limit(HeldBytesBudget.stats().held_bytes + 9_000_000)
    {:ok, taken} = HeldBytesBudget.claim(5_000_000)
    on_exit(fn -> HeldBytesBudget.release(taken) end)

    capture_log(fn ->
      wait_ms = max(HeldBytesBudget.claim_wait_ms(), 2_000)

      assert {:error, "memory_limit", message, %{status: 503, retry_after_ms: ^wait_ms}} =
               run("request", large(), :request_body)

      assert message =~ "held-bytes budget could not take"
    end)
  end

  test "with no room now a response's call fails at 502" do
    HeldBytesBudget.set_limit(HeldBytesBudget.stats().held_bytes + 9_000_000)
    {:ok, taken} = HeldBytesBudget.claim(5_000_000)
    on_exit(fn -> HeldBytesBudget.release(taken) end)

    capture_log(fn ->
      assert {:error, "memory_limit", _message, %{status: 502}} =
               run("response", large(), :response_body)
    end)
  end

  test "a claim that could never fit fails as the body's size" do
    HeldBytesBudget.set_limit(5_000_000)

    capture_log(fn ->
      assert {:error, "body_too_large", message, %{status: 413}} =
               run("request", large(), :request_body)

      assert message =~ "whole held-bytes budget"
    end)
  end

  test "a script that decodes the body claims its decoding factor" do
    # 22 MB for a decoding script, past a budget that takes a string one.
    HeldBytesBudget.set_limit(HeldBytesBudget.stats().held_bytes + 15_000_000)
    body = Jason.encode!(%{"pad" => :binary.copy("x", 1_000_000)})

    assert {:ok, _writes, _summary} = run("response", body, :response_body)

    capture_log(fn ->
      assert {:error, "body_too_large", _message, %{status: 502}} =
               run("response", body, :response_body, "return json.encode(json.decode(res.body))")
    end)
  end

  @mapping """
  local records = json.decode(res.body)
  return json.encode(map(records, function(r) r.seen = true return r end))
  """

  defp records(count),
    do: Jason.encode!(for(i <- 1..count, do: %{"id" => i, "pad" => "xxxxxxxxxxxxxxxxxxxx"}))

  test "a mapping script run per record claims six times its body, not its decoding factor" do
    body = records(25_000)
    assert byte_size(body) in 900_000..1_100_000
    # Room for 6 times the body, not 22.
    HeldBytesBudget.set_limit(HeldBytesBudget.stats().held_bytes + 9 * byte_size(body))

    assert {:ok, out, _summary, _extras} = run("response", body, :response_body, @mapping)
    assert [%{"id" => 1, "seen" => true} | _] = Jason.decode!(out)
  end

  test "a mapping script runs per record from 384 KiB on, as written below it" do
    # Room for 6 times the body, not 22, so only a run per record fits.
    HeldBytesBudget.set_limit(HeldBytesBudget.stats().held_bytes + 9 * 384 * 1024)
    list = records(9_000)
    pad = &(list <> String.duplicate(" ", &1 - byte_size(list)))
    assert byte_size(list) < 384 * 1024

    assert {:ok, _out, _summary, _extras} =
             run("response", pad.(384 * 1024), :response_body, @mapping)

    capture_log(fn ->
      assert {:error, "body_too_large", _message, %{status: 502}} =
               run("response", pad.(384 * 1024 - 1), :response_body, @mapping)
    end)
  end

  test "a mapping script on a body that is no array claims its decoding factor again" do
    body = Jason.encode!(%{"pad" => :binary.copy("x", 1_000_000)})
    # Room for the per-record run's claim, not for the script as written.
    HeldBytesBudget.set_limit(HeldBytesBudget.stats().held_bytes + 9 * byte_size(body))

    capture_log(fn ->
      assert {:error, "body_too_large", _message, %{status: 502}} =
               run("response", body, :response_body, @mapping)
    end)
  end

  test "the factor follows the source" do
    factor = &Script.memory_factor(%{"source" => &1})

    assert factor.("return res.body") == 6
    assert factor.("return (res.body:gsub('a', 'b'))") == 6
    assert factor.("local t = json.decode(res.body)") == 22
    assert factor.("local doc = xml.decode(res.body)") == 22
    assert factor.("return res.body:upper()") == 52
    assert factor.("return string.lower(res.body)") == 52
    assert factor.("return string.reverse(res.body)") == 52

    assert factor.("return (res.body:gsub('%d', function(d) return d end))") == 52
    assert factor.("local t = json.decode(res.body) return t.name:upper()") == 52
  end

  test "a call that keeps the body a string gets no heap sized for it" do
    _ = HeapPeak.take()
    assert {:ok, _writes, _summary} = run("response", large(), :response_body)
    assert %{peak_bytes: peak} = HeapPeak.take()
    # The body and little more: a heap sized up front would be eight
    # times it.
    assert peak < 3 * byte_size(large())
  end

  test "a call over the inline threshold notes its peak and limit, a small one nothing" do
    _ = HeapPeak.take()
    assert {:ok, _writes, _summary} = run("response", "small", :response_body)
    assert HeapPeak.take() == nil

    assert {:ok, _writes, _summary} = run("response", large(), :response_body)
    assert %{peak_bytes: peak, limit_bytes: limit} = HeapPeak.take()
    assert peak >= byte_size(large())
    assert limit == StepHeap.max_words(byte_size(large())) * 8
  end

  test "a small call claims nothing" do
    HeldBytesBudget.set_limit(1)
    assert {:ok, _writes, _summary} = run("response", "small", :response_body)
  end
end
