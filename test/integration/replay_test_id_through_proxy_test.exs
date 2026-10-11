defmodule ReactiveProxy.Integration.ReplayTestIdThroughProxyTest do
  @moduledoc """
  A replay sent through the proxy carries its `REACTIVE-PROXY-TEST-ID`, and
  the proxy answers it with the mock that id names. `ReplayExecutor` used to
  drop every `reactive-proxy-*` header, so the replay reached the upstream
  and no mock ever saw it.

  The target is a port nothing listens on: if the proxy dials it instead of
  serving the mock, the replay fails.
  """

  # async: false — starts the forward listener (its bound port is a global
  # :persistent_term).
  use ReactiveProxy.DataCase, async: false

  import ReactiveProxy.SecureIngressTestHelpers
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Proxy.ReplayExecutor
  alias ReactiveProxy.Testing
  alias ReactiveProxy.Testing.TestMatcher

  @moduletag :integration
  @moduletag :use_traffic_repo
  @moduletag timeout: 60_000

  setup do
    tenant = create_tenant()
    %{port: _port} = start_forward_proxy!()

    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, dead_port} = :inet.port(listener)
    :ok = :gen_tcp.close(listener)

    %{tenant: tenant, dead_port: dead_port}
  end

  test "a replayed test id is answered by its mock", ctx do
    {:ok, _mock} =
      Testing.Test
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: ctx.tenant.id,
          name: "Replay test-id mock",
          type: :mock,
          enabled: true,
          priority: 100,
          # Matches only a request that carries this test id, the way the
          # tests editor addresses a new mock.
          conditions: %{
            "item_0" => %{
              "type" => "header",
              "field" => "REACTIVE-PROXY-TEST-ID",
              "operator" => "equals",
              "value" => "cart-42"
            }
          },
          status_code: 200,
          response_text_body: "REPLAY-MOCK-OK"
        },
        tenant: ctx.tenant.id,
        authorize?: false
      )
      |> Ash.create(authorize?: false)

    :ok = TestMatcher.invalidate_test_list_cache(ctx.tenant.id)

    assert {:ok, %{status: 200, body: "REPLAY-MOCK-OK"}} =
             ReplayExecutor.replay(
               %{
                 method: "GET",
                 url: "http://127.0.0.1:#{ctx.dead_port}/replayed",
                 headers: [{"REACTIVE-PROXY-TEST-ID", "cart-42"}],
                 body: nil,
                 client_protocol: "HTTP/1.1",
                 mode: :proxy,
                 tenant_id: ctx.tenant.id,
                 record_exchange: false
               },
               timeout: 10_000
             )
  end
end
