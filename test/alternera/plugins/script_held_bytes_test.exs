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

  alias Alternera.Pipelines.Runner
  alias Alternera.Plugin.Provisional.HeapPeak
  alias Alternera.Plugin.Provisional.StepHeap
  alias Alternera.Plugin.Settings
  alias Alternera.Plugins.Script
  alias Alternera.Plugins.Script.MemoryLimit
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

  describe "a step's Memory limit" do
    @mib 1_048_576

    defp run_limited(memory_limit, body, source \\ "return res.body", phase \\ :response_body) do
      direction = if phase == :request_body, do: "request", else: "response"

      opts =
        ScriptStep.init!(%{
          "direction" => direction,
          "language" => "lua",
          "source" => source,
          "memory_limit" => memory_limit
        })

      ScriptStep.run(body, opts, Map.put(@context, :phase, phase), [])
    end

    defp flat(mib), do: %{"mode" => "flat", "mib" => mib}

    # Leaves `bytes` of room on top of what is held.
    defp room(bytes), do: HeldBytesBudget.set_limit(HeldBytesBudget.stats().held_bytes + bytes)

    test "above the automatic limit reserves the difference while the script runs" do
      base = HeldBytesBudget.stats().held_bytes

      # 200 MiB is 72 over the automatic 128. Twice, so it was given back.
      room(73 * @mib)
      assert elem(run_limited(flat(200), "{}"), 0) == :ok
      assert elem(run_limited(flat(200), "{}"), 0) == :ok
      assert HeldBytesBudget.stats().held_bytes == base

      # Body × over it does the same: 200 MiB against 128.
      assert elem(run_limited(%{"mode" => "body", "factor" => 200}, large()), 0) == :ok
    end

    test "within the automatic limit a small call reserves nothing" do
      HeldBytesBudget.set_limit(1)
      assert elem(run_limited(flat(128), "{}"), 0) == :ok
      assert elem(run_limited(flat(16), "{}"), 0) == :ok
    end

    test "with no room now it fails as memory_limit, 503 for a request, naming the setting" do
      room(80 * @mib)
      {:ok, taken} = HeldBytesBudget.claim(20 * @mib)
      on_exit(fn -> HeldBytesBudget.release(taken) end)

      capture_log(fn ->
        assert {:error, "memory_limit", message, %{status: 503, retry_after_ms: _}} =
                 run_limited(flat(200), "{}", "return req.body", :request_body)

        assert message =~ "Memory limit (Flat 200 MiB)"
        assert message =~ "72 MiB of the proxy's memory"
        assert message =~ "no room for it now"
      end)
    end

    test "one the whole budget could never take is the step's fault, not the body's" do
      HeldBytesBudget.set_limit(50 * @mib)

      capture_log(fn ->
        assert {:error, :memory_limit, message} = run_limited(flat(200), "{}")
        assert message =~ "more than it has set aside for pipelines"
      end)
    end

    test "below what the call would reserve, it reserves the limit" do
      # 22 MB for the decoding script; held to 10 MiB, it fits in 11.
      source = "local t = json.decode(res.body) return res.body"
      body = Jason.encode!(%{"pad" => :binary.copy("x", 1_000_000)})
      room(11 * @mib)

      capture_log(fn ->
        assert {:error, "body_too_large", _message, _extras} =
                 run("response", body, :response_body, source)
      end)

      assert elem(run_limited(flat(10), body, source), 0) == :ok
    end

    test "in Stream mode the difference is reserved until the stream ends" do
      opts =
        ScriptStep.init!(%{
          "direction" => "response",
          "language" => "lua",
          "source" => "function each(r) return r end",
          "memory_limit" => flat(200)
        })

      base = HeldBytesBudget.stats().held_bytes
      room(73 * @mib)
      context = Map.put(@context, :phase, :response_body)
      assert {:ok, [], {filter, state}} = ScriptStep.stream_init(opts, context)
      assert {:ok, [], {_filter, waiting}} = ScriptStep.stream_init(opts, context)
      # The starts only asked.
      assert HeldBytesBudget.stats().held_bytes == base
      assert {:ok, _out, state} = filter.chunk(~s([{"id": 1},), state)
      assert HeldBytesBudget.stats().held_bytes == base + 72 * @mib

      # A second stream finds no room, and says so before its head is out.
      capture_log(fn ->
        assert {:error, :memory_limit, message} = ScriptStep.stream_init(opts, context)
        assert message =~ "Memory limit (Flat 200 MiB)"

        # One whose room went after its start fails at its first record.
        assert {:error, :memory_limit, _message} = filter.chunk(~s([{"id": 1},), waiting)
      end)

      # The client goes away: the worker's claim is given back.
      filter.abort(:closed, state)
      assert eventually(fn -> HeldBytesBudget.stats().held_bytes == base end)
    end

    test "a Stream step that finds no room has its body held, and then fails with a status" do
      settings = %{
        "language" => "lua",
        "source" => "function each(r) return r end",
        "memory_limit" => flat(200)
      }

      sections = %{on_receive: [%{"id" => "map", "plugin" => "script", "settings" => settings}]}
      scope = Map.take(@context, [:tenant_id, :pipeline_id, :pipeline_name])

      pipelines = [
        Map.merge(
          %{id: @context.pipeline_id, name: "script", tenant_id: @context.tenant_id},
          Runner.prepare(sections, scope)
        )
      ]

      exchange = Runner.exchange(%{method: "POST", headers: [], url: "http://a.test/"})
      json = "application/json"
      plan = fn -> Runner.plan_body(pipelines, :request_body, exchange, json) end

      room(80 * @mib)
      assert {:stream, _plan} = plan.()
      {:ok, taken} = HeldBytesBudget.claim(20 * @mib)
      on_exit(fn -> HeldBytesBudget.release(taken) end)

      capture_log(fn ->
        assert {:hold, _reason} = plan.()

        result = Runner.run_body(pipelines, :request_body, ~s([{"id": 1}]), json, exchange)
        assert %{status: :error, error: %{type: "memory_limit"}} = result
      end)
    end

    test "a Starting heap over 1 MiB is reserved, in place of a smaller claim" do
      start = fn kib, limit ->
        settings = %{
          "direction" => "response",
          "source" => "return res.body",
          "starting_heap_kib" => kib
        }

        settings = if limit, do: Map.put(settings, "memory_limit", limit), else: settings

        ScriptStep.run(
          "{}",
          ScriptStep.init!(settings),
          Map.put(@context, :phase, :response_body),
          []
        )
      end

      base = HeldBytesBudget.stats().held_bytes
      room(5 * @mib)
      assert elem(start.(4 * 1024, nil), 0) == :ok
      assert elem(start.(4 * 1024, nil), 0) == :ok
      assert HeldBytesBudget.stats().held_bytes == base
      # 1/32 of 64 MiB: 2 are reserved, not 64.
      room(3 * @mib)
      assert elem(start.(64 * 1024, flat(64)), 0) == :ok

      capture_log(fn ->
        assert {:error, :memory_limit, message} = start.(4 * 1024, nil)
        assert message =~ "Starting heap (4096 KiB) needs 4 MiB"
      end)

      HeldBytesBudget.set_limit(1)
      assert elem(start.(1024, nil), 0) == :ok
    end

    test "a Stream step's Starting heap is reserved for its worker" do
      opts =
        ScriptStep.init!(%{
          "direction" => "response",
          "source" => "function each(r) return r end",
          "starting_heap_kib" => 4 * 1024
        })

      base = HeldBytesBudget.stats().held_bytes
      room(5 * @mib)
      context = Map.put(@context, :phase, :response_body)
      assert {:ok, [], {filter, state}} = ScriptStep.stream_init(opts, context)
      assert {:ok, _out, state} = filter.chunk(~s([{"id": 1},), state)
      assert HeldBytesBudget.stats().held_bytes == base + 4 * @mib

      {:min_heap_size, words} =
        state.worker.worker
        |> Process.info(:garbage_collection)
        |> elem(1)
        |> List.keyfind(:min_heap_size, 0)

      assert words * 8 >= 4 * @mib
      filter.abort(:closed, state)
      assert eventually(fn -> HeldBytesBudget.stats().held_bytes == base end)
    end

    test "the node's ceiling is the installation's max_memory_mib" do
      before = Application.fetch_env(:alternera_plugin_script, :max_memory_mib)
      Application.put_env(:alternera_plugin_script, :max_memory_mib, 32)

      on_exit(fn ->
        case before do
          {:ok, mib} -> Application.put_env(:alternera_plugin_script, :max_memory_mib, mib)
          :error -> Application.delete_env(:alternera_plugin_script, :max_memory_mib)
        end
      end)

      settings = %{"direction" => "response", "source" => "return res.body"}

      assert {:error, _refused} = Script.init(Map.put(settings, "memory_limit", flat(33)))
      assert {:ok, _opts} = Script.init(Map.put(settings, "memory_limit", flat(32)))

      # A step saved under a higher ceiling still loads, held to this one.
      stored = Map.put(settings, "memory_limit", flat(64))
      assert {:ok, %{memory_limit: limit}, [_skipped]} = Settings.load(Script, stored)
      assert MemoryLimit.bytes(limit, 0) == 32 * @mib
    end

    defp eventually(check, tries \\ 100) do
      cond do
        check.() -> true
        tries == 0 -> false
        true -> Process.sleep(10) && eventually(check, tries - 1)
      end
    end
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
