defmodule AlterneraProxy.PluginWasmFramework.RuntimeCases do
  @moduledoc """
  The behaviour every `PluginWasmFramework.Runtime` keeps, as tests over
  the test guest: `use RuntimeCases, runtime: Mod` in a test module runs
  them against `Mod`. A fresh instance per call, host calls served in the
  calling process, the time and memory limits, traps, and nothing left in
  the caller's mailbox after a call that ran out of time.
  """

  defmacro __using__(opts) do
    runtime = Keyword.fetch!(opts, :runtime)

    quote do
      alias AlterneraProxy.PluginWasmFramework.Frame
      alias AlterneraProxy.PluginWasmFramework.Modules
      alias AlterneraProxy.PluginWasmFramework.Runtime

      @runtime unquote(runtime)
      @wasm_path Path.expand("fixtures/test_guest.wasm", Path.dirname(__ENV__.file))
      @limits %{timeout_ms: 2_000, memory_bytes: 32 * 1_048_576}

      setup_all do
        {:ok, module} = Modules.load(@wasm_path, @runtime)
        %{prepared: module.prepared}
      end

      defp call(prepared, source, limits \\ @limits, host \\ Runtime.no_host()) do
        {:ok, frame} = Frame.request(source, %{})
        @runtime.call(prepared, "alternera_run", frame, limits, host)
      end

      test "the fixture is the build its checksum names" do
        [sum | _] = File.read!(@wasm_path <> ".sha256") |> String.split()
        assert Modules.digest(File.read!(@wasm_path)) == sum
      end

      test "a module is compiled once per node", %{prepared: prepared} do
        assert {:ok, %{prepared: ^prepared}} = Modules.load(@wasm_path, @runtime)
      end

      test "a call answers its reply and the memory it used", %{prepared: prepared} do
        {{:ok, reply}, stats, nil} = call(prepared, "return hi")
        assert {:returned, {:raw, "hi"}, nil, %{}} = Frame.decode_reply(reply)
        assert stats.memory_bytes > 0
      end

      test "an export without input answers its value", %{prepared: prepared} do
        assert {{:ok, 0}, _stats, nil} =
                 @runtime.call(prepared, "alternera_abi", :none, @limits, Runtime.no_host())
      end

      test "every call gets a fresh instance", %{prepared: prepared} do
        for _round <- 1..3 do
          {{:ok, reply}, _stats, nil} = call(prepared, "global")
          assert {:returned, {:raw, "fresh"}, nil, %{}} = Frame.decode_reply(reply)
        end
      end

      test "host calls run in the calling process and thread their state",
           %{prepared: prepared} do
        parent = self()

        host = %{
          state: 0,
          call: fn op, arg, n ->
            send(parent, {:host_call, self(), op, arg})
            {{:ok, ~s(["answer #{n}"])}, n + 1}
          end,
          body: fn _which, _offset, _len, n -> {:none, n} end
        }

        {{:ok, reply}, _stats, 1} = call(prepared, ~s(host kit.op ["x"]), @limits, host)
        assert_received {:host_call, ^parent, "kit.op", ~s(["x"])}
        assert {:returned, {:json, ["answer 0"]}, nil, %{}} = Frame.decode_reply(reply)
      end

      test "a host call's error reaches the guest", %{prepared: prepared} do
        host = %{
          Runtime.no_host()
          | call: fn _op, _arg, s -> {{:error, "kind", "went wrong"}, s} end
        }

        {{:ok, reply}, _stats, nil} = call(prepared, ~s(hostcatch kit.op []), @limits, host)
        assert {:returned, {:raw, "caught"}, nil, %{}} = Frame.decode_reply(reply)
      end

      test "a body is read in pieces", %{prepared: prepared} do
        body = String.duplicate("0123456789", 50)

        host = %{
          state: nil,
          call: fn _op, _arg, s -> {{:ok, "[]"}, s} end,
          body: fn
            :request, offset, len, s ->
              {binary_part(body, min(offset, 500), min(len, max(500 - offset, 0))), s}

            :response, _offset, _len, s ->
              {:none, s}
          end
        }

        {{:ok, reply}, _stats, nil} = call(prepared, "body request", @limits, host)
        assert {:returned, {:raw, ^body}, nil, %{}} = Frame.decode_reply(reply)
      end

      test "many host calls in one run", %{prepared: prepared} do
        host = %{
          state: 0,
          call: fn "log", _arg, n -> {{:ok, "[]"}, n + 1} end,
          body: fn _w, _o, _l, n -> {:none, n} end
        }

        assert {{:ok, _reply}, _stats, 200} = call(prepared, "hostloop 200", @limits, host)
      end

      test "a call reports how long its guest ran, outside its host calls",
           %{prepared: prepared} do
        host = %{
          state: nil,
          call: fn _op, _arg, state ->
            Process.sleep(30)
            {{:ok, "[]"}, state}
          end,
          body: fn _which, _offset, _len, state -> {:none, state} end
        }

        started = System.monotonic_time(:microsecond)

        assert {{:ok, _reply}, %{guest_us: guest_us}, nil} =
                 call(prepared, ~s(host kit.op ["x"]), @limits, host)

        elapsed = System.monotonic_time(:microsecond) - started
        assert guest_us >= 0
        # The 30 ms the host call took is not the guest's.
        assert guest_us <= elapsed - 30_000
      end

      test "a call past its time ends as :timeout and leaves no message behind",
           %{prepared: prepared} do
        started = System.monotonic_time(:millisecond)
        assert {:timeout, stats, nil} = call(prepared, "loop", %{@limits | timeout_ms: 100})
        # The guest ran until it was stopped, outside the BEAM's schedulers.
        assert stats.guest_us > 0
        assert System.monotonic_time(:millisecond) - started < 400
        Process.sleep(50)
        refute_received _anything
      end

      test "an allocation over the limit is reported by the guest", %{prepared: prepared} do
        {{:ok, reply}, stats, nil} =
          call(prepared, "grow", %{@limits | memory_bytes: 8 * 1_048_576})

        assert Frame.decode_reply(reply) == :allocation_refused
        assert stats.memory_bytes <= 8 * 1_048_576
      end

      test "a module whose memory does not fit is the memory limit", %{prepared: prepared} do
        assert {:memory_limit, _stats, nil} = call(prepared, "return hi", %{@limits | memory_bytes: 65_536})
      end

      test "a trap is an error", %{prepared: prepared} do
        assert {{:error, {:trap, message}}, _stats, nil} = call(prepared, "trap")
        assert message =~ "unreachable"
      end

      test "the next call after a trap and a time-out runs", %{prepared: prepared} do
        call(prepared, "trap")
        call(prepared, "loop", %{@limits | timeout_ms: 50})
        {{:ok, reply}, _stats, nil} = call(prepared, "return again")
        assert {:returned, {:raw, "again"}, nil, %{}} = Frame.decode_reply(reply)
      end

      test "a module without the exports is refused" do
        # The smallest module: the magic number and version, nothing else.
        assert {:error, message} = @runtime.prepare(<<0, "asm", 1, 0, 0, 0>>)
        assert message =~ "alternera_"
      end

      test "a file that is no module does not compile" do
        assert {:error, "the module does not compile"} = @runtime.prepare("not wasm")
      end
    end
  end
end
