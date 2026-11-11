defmodule AlterneraProxy.Plugin.ProvisionalOutboundTest do
  @moduledoc """
  The SDK side of a plugin's outbound call (`Plugin.Provisional.Outbound`)
  and what it reaches in the proxy (`Pipelines.OutboundCall`), with the
  forward call stubbed, and the stand-in host's answers.

  async: false: points the VM-wide `:forward_call` at a stub.
  """
  use ExUnit.Case, async: false

  alias AlterneraProxy.Pipelines.Guards
  alias AlterneraProxy.Pipelines.OutboundCall
  alias AlterneraProxy.Plugin.Provisional.Outbound
  alias AlterneraProxy.Plugin.Test, as: PluginTest
  alias AlterneraProxy.Plugin.Test.Host, as: TestHost
  alias AlterneraProxy.Plugins.CircuitBreaker
  alias AlterneraProxy.Plugins.Throttle
  alias AlterneraProxy.Proxy.ForwardCall
  alias AlterneraProxy.ReservedUpstreamTestPlugin, as: TestPlugin

  defmodule FailingCall do
    def request(_call, _opts), do: {:error, "connection", "refused"}
  end

  defmodule RaisingCall do
    def request(_call, _opts), do: raise("forward call crashed")
  end

  defmodule StubCall do
    def request(call, opts) do
      send(self(), {:forward_call, call, opts})
      {:ok, %{status: 204, headers: [], body: "", exchange_id: "child"}}
    end
  end

  setup do
    previous = Application.get_env(:alternera_proxy, :forward_call)
    Application.put_env(:alternera_proxy, :forward_call, StubCall)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:alternera_proxy, :forward_call, previous),
        else: Application.delete_env(:alternera_proxy, :forward_call)
    end)
  end

  defp context do
    %{
      tenant_id: "tenant",
      call_depth: 1,
      time_left_ms: 1_234,
      directives: %{pipeline_calls_send_traceparent: false},
      view: %{request: %{id: "parent", trace_id: "trace", secret_token: "tok"}}
    }
  end

  defp request, do: %{method: "GET", url: "http://m1.sdktest.internal/x", headers: [{"a", "b"}]}

  test "a step without the view gives the call the exchange's parts from the runner" do
    context =
      context()
      |> Map.delete(:view)
      |> Map.put(:exchange_request, %{id: "parent", trace_id: "trace", secret_token: "tok"})

    assert {:ok, _response} = Outbound.call(context, request(), as: {:proxy_user, "user"})
    assert_received {:forward_call, call, _opts}
    assert %{parent_exchange_id: "parent", trace_id: "trace", secret_token: "tok"} = call
  end

  test "a call as a proxy user carries the exchange's parts and the step's time left" do
    assert {:ok, %{status: 204, exchange_id: "child"}} =
             Outbound.call(context(), request(), as: {:proxy_user, "user"})

    assert_received {:forward_call, call, [cap: cap]}
    assert cap == ForwardCall.max_response_bytes()

    assert %{
             proxy_user_id: "user",
             tenant_id: "tenant",
             parent_exchange_id: "parent",
             trace_id: "trace",
             secret_token: "tok",
             depth: 2,
             timeout_ms: 1_234,
             send_traceparent?: false,
             headers: [{"a", "b"}]
           } = call

    refute Map.has_key?(call, :upstream)
  end

  test "a call to the plugin's own name names the plugin by its id" do
    upstream = %{plugin: TestPlugin, protocol: :http2, headers: [{"Member-Token", "t"}]}

    context = Map.put(context(), :plugin, TestPlugin)

    assert {:ok, _response} =
             Outbound.call(context, request(), upstream: upstream, timeout_ms: 50, cap: 10)

    assert_received {:forward_call, call, [cap: 10]}

    assert %{
             upstream: %{
               plugin: "sdk_test_upstream",
               protocol: :http2,
               headers: [{"Member-Token", "t"}]
             },
             timeout_ms: 50
           } = call

    refute Map.has_key?(call, :proxy_user_id)
  end

  test "a step's call to another plugin's upstream is refused before it leaves" do
    upstream = %{plugin: TestPlugin, protocol: :http1}

    for context <- [Map.put(context(), :plugin, AlterneraProxy.Plugins.Fail), context()] do
      assert {:error, "invalid_request", "a plugin's call goes only to its own upstream"} =
               Outbound.call(context, request(), upstream: upstream)
    end

    refute_received {:forward_call, _call, _opts}
  end

  test "the host refuses a call that names neither or both of as: and upstream:" do
    upstream = %{plugin: "sdk_test_upstream", protocol: :http1, headers: []}

    for opts <- [[], [as: {:proxy_user, "u"}, upstream: upstream], [as: :me]] do
      assert {:error, "invalid_request", _message} =
               OutboundCall.request(request(), context(), opts)
    end

    refute_received {:forward_call, _call, _opts}
  end

  test "an upstream: naming a module that is not a plugin raises ArgumentError" do
    assert_raise ArgumentError, ~r/not a plugin/, fn ->
      Outbound.call(context(), request(), upstream: %{plugin: String, protocol: :http1})
    end
  end

  test "a call names exactly one of as: and upstream:" do
    upstream = %{plugin: TestPlugin, protocol: :http1}

    for opts <- [
          [],
          [as: {:proxy_user, "u"}, upstream: upstream],
          [upstream: %{upstream | protocol: :h3}],
          [as: :me]
        ] do
      assert_raise ArgumentError, fn -> Outbound.call(context(), request(), opts) end
    end

    refute_received {:forward_call, _call, _opts}
  end

  test "the stand-in host answers a call with the test's stub, else unavailable" do
    assert {:error, "unavailable", _message} = TestHost.outbound_call(request(), %{}, [])

    PluginTest.stub_outbound(fn req, _context, _opts ->
      {:ok, %{status: 200, headers: [], body: req.url, exchange_id: nil}}
    end)

    assert {:ok, %{body: "http://m1.sdktest.internal/x"}} =
             TestHost.outbound_call(request(), %{}, [])
  end

  test "the stand-in host reads a recorded body off the exchange map" do
    assert TestHost.recorded_body(%{response_body: "kept"}, :response) == {:ok, "kept"}
    assert TestHost.recorded_body(%{}, :request) == {:error, :none}
  end

  test "a recorded body: none reads as empty, a reason passes through" do
    assert Outbound.recorded_body(%{id: Uniq.UUID.uuid7()}, :request) == {:ok, ""}
  end

  describe "inside Throttle and Circuit breaker containers" do
    defp guard(kind, settings) do
      %{
        kind: kind,
        # The call's tenant (`context/0`): a container's gate is its pipeline's tenant's.
        tenant_id: "tenant",
        name: "#{kind}-#{System.unique_integer([:positive])}",
        settings: Guards.settings(kind, settings)
      }
    end

    # A container hands its steps its around plugin with the opts its
    # `init/1` prepared (`Runner.Prepare`), the gate's guard less the tenant.
    defp guarded(guards) do
      plugins = %{throttle: Throttle, circuit_breaker: CircuitBreaker}
      wrappers = Enum.map(guards, &{Map.fetch!(plugins, &1.kind), Map.delete(&1, :tenant_id)})
      Map.put(context(), :guards, wrappers)
    end

    test "an open breaker refuses the call circuit_open and nothing is sent" do
      open = guard(:circuit_breaker, %{"failures" => 1, "open_ms" => 10_000})
      {:ok, passes} = Guards.enter([open], 100)
      Guards.leave(passes, {:response, 500, []})

      assert {:error, "circuit_open", _message, %{sent: false, status: 503}} =
               Outbound.call(guarded([open]), request(), as: {:proxy_user, "user"})

      refute_received {:forward_call, _call, _opts}
    end

    test "a call's outcome counts towards the breaker around it" do
      breaker = guard(:circuit_breaker, %{"failures" => 1, "open_ms" => 10_000})
      Application.put_env(:alternera_proxy, :forward_call, FailingCall)

      assert {:error, "connection", _message, %{waited_us: _}} =
               Outbound.call(guarded([breaker]), request(), as: {:proxy_user, "user"})

      assert {:error, "circuit_open", _message, _retry_in_ms} = Guards.enter([breaker], 100)
    end

    test "a full throttle refuses the call throttled, and a free one lets it through" do
      full = guard(:throttle, %{"max_concurrent" => 1, "max_wait_ms" => 50})
      {:ok, holding} = Guards.enter([full], 100)

      assert {:error, "throttled", _message, %{sent: false, status: 429}} =
               Outbound.call(guarded([full]), request(), as: {:proxy_user, "user"})

      refute_received {:forward_call, _call, _opts}
      Guards.leave(holding, {:response, 200, []})

      assert {:ok, %{status: 204}} =
               Outbound.call(guarded([full]), request(), as: {:proxy_user, "user"})

      assert_received {:forward_call, call, _opts}
      assert call.timeout_ms in 1..1_234
      # The call gave its turn back.
      assert {:ok, passes} = Guards.enter([full], 100)
      Guards.leave(passes, {:response, 200, []})
    end

    test "a call that raises gives its turn back and the raise goes on" do
      full = guard(:throttle, %{"max_concurrent" => 1, "max_wait_ms" => 50})
      Application.put_env(:alternera_proxy, :forward_call, RaisingCall)

      assert_raise RuntimeError, "forward call crashed", fn ->
        Outbound.call(guarded([full]), request(), as: {:proxy_user, "user"})
      end

      assert {:ok, passes} = Guards.enter([full], 100)
      Guards.leave(passes, {:response, 200, []})
    end
  end
end
