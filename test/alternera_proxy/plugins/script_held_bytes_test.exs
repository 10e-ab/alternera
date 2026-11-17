defmodule AlterneraProxy.Plugins.ScriptHeldBytesTest do
  @moduledoc """
  A Script call claims room for all it takes in (`Script.Sandbox.input_bytes/1`)
  through the plugin host before it runs (`Plugin.Host.claim_held_bytes/1`),
  as a step that loads its bodies does: ten times the bytes, at least
  8 MiB, nothing within the inline threshold. With no room now it fails as
  `memory_limit` (503 with a `Retry-After` for a request, 502 for a
  response); with a claim that could never fit, as `body_too_large`.
  """
  # async: false — the held-bytes budget's limit is the instance's.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias AlterneraProxy.Proxy.HeldBytesBudget
  alias AlterneraProxy.ScriptStep

  @context %{
    tenant_id: "00000000-0000-0000-0000-000000000000",
    pipeline_id: "00000000-0000-0000-0000-000000000001",
    pipeline_name: "script",
    step: 0,
    content_type: "text/plain"
  }

  @large :binary.copy("x", 1_000_000)

  setup do
    before = HeldBytesBudget.set_limit(200_000_000)
    on_exit(fn -> HeldBytesBudget.set_limit(before) end)
    :ok
  end

  defp run(direction, body, phase) do
    {:ok, opts} =
      ScriptStep.init(%{
        "direction" => direction,
        "language" => "lua",
        "source" => "return #{if direction == "request", do: "req", else: "res"}.body"
      })

    ScriptStep.run(body, opts, Map.put(@context, :phase, phase), [])
  end

  test "a call claims ten times what it takes in while it runs" do
    test = self()
    base = HeldBytesBudget.stats().held_bytes

    :telemetry.attach(
      "script-held-bytes-#{inspect(test)}",
      [:alternera_proxy, :held_bytes_budget, :exhausted],
      fn _event, _measurements, _meta, _config -> send(test, :exhausted) end,
      nil
    )

    on_exit(fn -> :telemetry.detach("script-held-bytes-#{inspect(test)}") end)

    # Room for one claim of ~10 MB on top of what is held: a second one
    # made while the first runs would be refused, so a pass shows it was
    # claimed and given back.
    HeldBytesBudget.set_limit(base + 15_000_000)
    assert {:ok, _writes, _summary} = run("response", @large, :response_body)
    assert {:ok, _writes, _summary} = run("response", @large, :response_body)
    assert HeldBytesBudget.stats().held_bytes == base
    refute_received :exhausted
  end

  test "with no room now a request's call fails at 503 with a Retry-After" do
    HeldBytesBudget.set_limit(HeldBytesBudget.stats().held_bytes + 15_000_000)
    {:ok, taken} = HeldBytesBudget.claim(10_000_000)
    on_exit(fn -> HeldBytesBudget.release(taken) end)

    capture_log(fn ->
      assert {:error, "memory_limit", message, %{status: 503, retry_after_ms: 2_000}} =
               run("request", @large, :request_body)

      assert message =~ "held-bytes budget could not take"
    end)
  end

  test "with no room now a response's call fails at 502" do
    HeldBytesBudget.set_limit(HeldBytesBudget.stats().held_bytes + 15_000_000)
    {:ok, taken} = HeldBytesBudget.claim(10_000_000)
    on_exit(fn -> HeldBytesBudget.release(taken) end)

    capture_log(fn ->
      assert {:error, "memory_limit", _message, %{status: 502}} =
               run("response", @large, :response_body)
    end)
  end

  test "a claim that could never fit fails as the body's size" do
    HeldBytesBudget.set_limit(5_000_000)

    capture_log(fn ->
      assert {:error, "body_too_large", message, %{status: 413}} =
               run("request", @large, :request_body)

      assert message =~ "whole held-bytes budget"
    end)
  end

  test "a small call claims nothing" do
    HeldBytesBudget.set_limit(1)
    assert {:ok, _writes, _summary} = run("response", "small", :response_body)
  end
end
