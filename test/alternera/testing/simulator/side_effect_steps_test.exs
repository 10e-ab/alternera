defmodule Alternera.Testing.Simulator.SideEffectStepsTest do
  @moduledoc """
  A step that reaches outside in a simulation's run: it fails unless the
  simulation lets that very step through, and nothing goes out.

  async: false: the forward side is stubbed through the application env, and
  the run is held by the node's one registry.
  """
  use Alternera.DataCase, async: false

  alias Alternera.Pipelines.Runner
  alias Alternera.Plugins.Request
  alias Alternera.Proxy.IntrospectionCache
  alias Alternera.Proxy.JwksCache
  alias Alternera.Proxy.Simulated
  alias Alternera.Testing.Simulator.Hosts
  alias Alternera.Testing.Simulator.ProxyHook
  alias Alternera.Testing.Simulator.Registry, as: Runs

  defmodule StubCall do
    @moduledoc false
    @behaviour Alternera.Proxy.ForwardCall

    @impl true
    def request(call, _opts) do
      [test | _] = Process.get(:"$callers")
      send(test, {:called, call})
      {:ok, %{status: 200, headers: [], body: ~s({"Messages":[]}), exchange_id: "call-1"}}
    end
  end

  setup do
    previous = Application.get_env(:alternera, :forward_call)
    Application.put_env(:alternera, :forward_call, StubCall)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:alternera, :forward_call, previous),
        else: Application.delete_env(:alternera, :forward_call)
    end)

    tenant = Alternera.TestHelpers.create_tenant()

    Alternera.TenantVarFixtures.create_variable(tenant.id, "AWS_SECRET_ACCESS_KEY", "example",
      secret: true
    )

    %{tenant: tenant}
  end

  defp pipeline(tenant) do
    step = %{
      "plugin" => "sqs",
      "id" => "tell",
      "settings" => %{
        "operation" => "receive",
        "queue_url" => "https://sqs.eu-north-1.amazonaws.com/123456789012/orders",
        "access_key_id" => "AKIDEXAMPLE",
        "secret_access_key" => "{{secret.AWS_SECRET_ACCESS_KEY}}",
        "as_client_id" => Ecto.UUID.generate(),
        "targets" => [%{"output" => "messages", "to" => %{"in" => "vars", "name" => "msgs"}}]
      }
    }

    identity = %{tenant_id: tenant.id, pipeline_id: "p", pipeline_name: "r"}

    Map.merge(
      %{id: "p", name: "r", tenant_id: tenant.id},
      Runner.prepare(%{on_receive: [step]}, identity)
    )
  end

  defp run_in(tenant, allowed, rules \\ []) do
    run_id = Ecto.UUID.generate()

    head = %{
      simulation_id: Ecto.UUID.generate(),
      tenant_id: tenant.id,
      environment_id: nil,
      started_ms: System.system_time(:millisecond),
      over_at: nil,
      owner: node()
    }

    parts = %{allowed_steps: MapSet.new(allowed), rules: rules}
    :ok = Runs.open(run_id, %{head: head, parts: parts})
    %{simulation: %Simulated{run_id: run_id, row: "s"}}
  end

  defp request(tenant, auth_info) do
    %{
      id: Ecto.UUID.generate(),
      method: "GET",
      url: "http://h/x",
      path: "/x",
      headers: %{},
      tenant_id: tenant.id,
      auth_info: auth_info
    }
  end

  test "fails in a run, and runs where the simulation lets it or outside one", %{tenant: tenant} do
    pipeline = pipeline(tenant)

    result = Runner.run_request(pipeline, request(tenant, run_in(tenant, [])))
    refute_received {:called, _call}
    assert inspect(result.outcomes) =~ "the simulation does not let it"

    # Another pipeline's step of the same name is not this one.
    Runner.run_request(pipeline, request(tenant, run_in(tenant, ["other/tell"])))
    refute_received {:called, _call}

    Runner.run_request(pipeline, request(tenant, run_in(tenant, ["p/tell"])))
    assert_received {:called, _call}

    Runner.run_request(pipeline, request(tenant, %{}))
    assert_received {:called, _call}
  end

  test "a step the simulation lets through is not run once the run is over", %{tenant: tenant} do
    %{simulation: %{run_id: run_id}} = auth_info = run_in(tenant, ["p/tell"])
    :ok = Runs.close(run_id)

    result = Runner.run_request(pipeline(tenant), request(tenant, auth_info))
    refute_received {:called, _call}
    assert inspect(result.outcomes) =~ "the simulation does not let it"
  end

  test "a dial is refused for the host only when the host is why", %{tenant: tenant} do
    %{simulation: simulated} = run_in(tenant, [], [%{id: "r", allow_writes: false}])
    real = %{simulated | answer: :real, rule: "r"}
    refused = fn simulated -> ProxyHook.dial(simulated, "GET", "a.example", 80, nil) end

    assert {:refuse, {:simulation_host, _message}} = refused.(real)
    assert {:refuse, {:simulation_over, _message}} = refused.(%{real | rule: "gone"})

    assert {:refuse, {:simulation_over, _message}} =
             refused.(%{real | run_id: Ecto.UUID.generate()})

    :ok = Runs.close(simulated.run_id)
    assert {:refuse, {:simulation_over, _message}} = refused.(real)
  end

  test "a host falls under its narrowest pattern, whose highest rate holds", %{tenant: tenant} do
    for pattern <- ["*.example.com", "*.pay.example.com", "eu.pay.example.com"],
        do:
          Alternera.SimulatorFixtures.allow_host(
            %{tenant: tenant},
            pattern,
            String.length(pattern)
          )

    hosts = Hosts.load(tenant.id)
    rate = fn host -> Hosts.find(hosts, host).max_per_second end
    assert rate.("eu.pay.example.com") == String.length("eu.pay.example.com")
    assert rate.("us.pay.example.com") == String.length("*.pay.example.com")
    assert rate.("api.example.com") == String.length("*.example.com")
    assert Hosts.find(hosts, "example.org") == nil
  end

  test "what a provider said to one run is known to that run alone, and dropped with it" do
    jwk = {:ec, "P-256"} |> JOSE.JWK.generate_key() |> JOSE.JWK.to_public()
    id = Ecto.UUID.generate()
    issuer = %{id: id, jwks_url: "https://127.0.0.1:1/keys", tenant_id: nil}
    run = Map.put(issuer, :simulation, %{run_id: Ecto.UUID.generate(), trace_id: nil})

    JwksCache.put_keys(run, [jwk])
    IntrospectionCache.put_answer(run, "opaque", {:active, %{}})
    assert {:ok, [^jwk]} = JwksCache.keys(run)
    assert IntrospectionCache.introspect(run, "opaque") == {:active, %{}}
    assert :ets.lookup(:proxy_jwks_cache, id) == []
    assert :ets.match(:proxy_introspection_cache, {{id, :"$1"}, :_, :_}) == []

    JwksCache.forget_run(run.simulation.run_id)
    IntrospectionCache.forget_run(run.simulation.run_id)
    assert :ets.match(:proxy_jwks_cache, {{:run, run.simulation.run_id, :"$1"}, :_}) == []
    kept = {{{:run, run.simulation.run_id, :_}, :"$1"}, :_, :_}
    assert :ets.match(:proxy_introspection_cache, kept) == []
  end

  test "a Request step's calls meet the rules at the door, so it runs" do
    assert Request.calls_through_proxy?()
  end
end
