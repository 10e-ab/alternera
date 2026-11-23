defmodule AlterneraProxy.PluginWasmFramework.RuntimeNoSlotTest do
  @moduledoc """
  A call that gets no slot before its deadline ends as `:timeout`, with
  no guest time, rather than crashing (`Runtime.Wasmex`).
  """
  # Serial: the test holds every slot of the node's one `Slots` server,
  # which every other call on the node would wait behind.
  use ExUnit.Case, async: false

  alias AlterneraProxy.PluginWasmFramework.Frame
  alias AlterneraProxy.PluginWasmFramework.Modules
  alias AlterneraProxy.PluginWasmFramework.Runtime
  alias AlterneraProxy.PluginWasmFramework.Runtime.Wasmex, as: WasmexRuntime
  alias AlterneraProxy.PluginWasmFramework.Slots

  @wasm_path Path.expand("fixtures/test_guest.wasm", __DIR__)

  test "a call that never gets a slot times out with no guest time" do
    {:ok, module} = Modules.load(@wasm_path, WasmexRuntime)

    test = self()

    # The holder takes slots until one is refused: every slot, whatever
    # the limit the server follows now (`Slots.limit/0`).
    holder =
      spawn(fn ->
        take_every_slot()
        send(test, :holding)

        receive do
          :done -> :ok
        end
      end)

    on_exit(fn -> Process.exit(holder, :kill) end)
    assert_receive :holding, 5_000

    {:ok, frame} = Frame.request("loop", %{})
    limits = %{timeout_ms: 100, memory_bytes: 32 * 1_048_576, tenant: :other}

    assert {:timeout, %{guest_us: 0}, nil} =
             WasmexRuntime.call(
               module.prepared,
               "alternera_run",
               frame,
               limits,
               Runtime.no_host()
             )

    send(holder, :done)
  end

  defp take_every_slot do
    case Slots.acquire(self(), :hog, System.monotonic_time(:millisecond) + 50) do
      {:ok, _slot} -> take_every_slot()
      :busy -> :ok
    end
  end
end
