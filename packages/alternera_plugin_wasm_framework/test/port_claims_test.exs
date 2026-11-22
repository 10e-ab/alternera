defmodule AlterneraProxy.PluginWasmFramework.PortClaimsTest do
  @moduledoc """
  `Runtime.Port` claims a guest's growth past the free floor against the
  application's held-bytes budget (`claim: true`), in steps, gives it back
  when the call ends, and ends the call as a refused claim when the budget
  has no room.

  Serial: it replaces the SDK's host (`:alternera_plugin_sdk, :host`), an
  application env every other test reads.
  """
  use ExUnit.Case, async: false

  alias AlterneraProxy.Plugin.Test, as: PluginTest
  alias AlterneraProxy.PluginWasmFramework.ClaimingHost
  alias AlterneraProxy.PluginWasmFramework.Frame
  alias AlterneraProxy.PluginWasmFramework.Modules
  alias AlterneraProxy.PluginWasmFramework.Runtime
  alias AlterneraProxy.PluginWasmFramework.Runtime.Port
  alias AlterneraProxy.PluginWasmFramework.Runtime.Port.Binary
  alias AlterneraProxy.PluginWasmFramework.TestLanguage

  if not Binary.available?() do
    @moduletag skip: "the WebAssembly host program is not built"
  end

  @wasm_path Path.expand("fixtures/test_guest.wasm", __DIR__)
  @mib 1_048_576

  setup do
    host = Application.fetch_env!(:alternera_plugin_sdk, :host)
    Application.put_env(:alternera_plugin_sdk, :host, ClaimingHost)
    on_exit(fn -> Application.put_env(:alternera_plugin_sdk, :host, host) end)
    {:ok, module} = Modules.load(@wasm_path, Port)
    %{prepared: module.prepared}
  end

  defp grow(prepared, claim?) do
    {:ok, frame} = Frame.request("grow", %{})
    limits = %{timeout_ms: 5_000, memory_bytes: 32 * @mib, claim: claim?}
    Port.call(prepared, "alternera_run", frame, limits, Runtime.no_host())
  end

  test "growth past the free floor is claimed in steps and given back", %{prepared: prepared} do
    ClaimingHost.set_budget(1_024 * @mib)
    {{:ok, reply}, stats, nil} = grow(prepared, true)
    assert Frame.decode_reply(reply) == :allocation_refused
    assert stats.memory_bytes > Port.free_bytes()

    claims = ClaimingHost.claims()
    assert claims != []
    assert Enum.all?(claims, &(&1 > 0 and rem(&1, 4 * @mib) == 0))
    assert Enum.sum(claims) + Port.free_bytes() >= stats.memory_bytes
    assert ClaimingHost.held() == 0
  end

  test "a refused claim ends the call as one", %{prepared: prepared} do
    ClaimingHost.set_budget(2 * @mib)

    assert {{:error, {:claim_refused, :busy, message}}, _stats, nil} = grow(prepared, true)
    assert message =~ "no room"
    assert ClaimingHost.held() == 0
  end

  # Serial already: the runtime is an application env every test reads.
  test "a language step whose claim is refused fails as the host's refusal" do
    runtime = Application.get_env(:alternera_plugin_wasm_framework, :runtime)
    Application.put_env(:alternera_plugin_wasm_framework, :runtime, :port)
    on_exit(fn ->
      if runtime,
        do: Application.put_env(:alternera_plugin_wasm_framework, :runtime, runtime),
        else: Application.delete_env(:alternera_plugin_wasm_framework, :runtime)
    end)
    ClaimingHost.set_budget(2 * @mib)

    step =
      PluginTest.step!(TestLanguage, %{
        "direction" => "request",
        "source" => "grow",
        "reads_body" => false,
        "target" => %{"in" => "vars", "name" => "got"},
        "memory_limit" => %{"mode" => "flat", "mib" => 32}
      })

    context = PluginTest.context(%{phase: :request, side: :request, tenant_id: "claims"})

    assert {:error, "memory_limit", _message, %{status: 503}} =
             normalise(PluginTest.run_step(step, :request, %{method: "GET", path: "/"}, context))

    assert ClaimingHost.held() == 0
  end

  defp normalise({:error, type, message, extra}), do: {:error, type, message, extra}
  defp normalise({:error, type, message}), do: {:error, type, message, %{}}
  defp normalise(other), do: other

  test "a call that does not ask claims nothing", %{prepared: prepared} do
    ClaimingHost.set_budget(0)
    assert {{:ok, _reply}, _stats, nil} = grow(prepared, false)
    assert ClaimingHost.claims() == []
  end
end
