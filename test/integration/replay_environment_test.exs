defmodule Alternera.Integration.ReplayEnvironmentTest do
  @moduledoc """
  A replay through the forward door runs in the environment its sender
  chose: the choice rides the single-use internal token, the authenticator
  puts it on `auth_info` as `chosen_environment`, the door's `auth_info`
  whitelist keeps it, and `RequestEnvironment.put/2` takes it over the
  sign-in's. The recorded exchange says which environment it ran in.
  """

  # async: false — starts the forward listener (its port is global) and
  # overrides the licence for the whole node.
  use Alternera.DataCase, async: false

  import Alternera.PipelineFactory, only: [insert_pipeline: 1]
  import Alternera.SecureIngressTestHelpers, only: [start_forward_proxy!: 0]
  import Alternera.TestHelpers, only: [assert_eventually: 1, create_tenant: 0]

  alias Alternera.Licensing
  alias Alternera.Proxy.ReplayExecutor
  alias Alternera.Testing.Environment
  alias Alternera.TrafficRepo

  @moduletag :integration
  @moduletag :use_traffic_repo
  @moduletag timeout: 60_000

  @host "replay-environment.test"

  setup do
    Licensing.put_test_override(
      :features,
      Map.merge(Map.new(Licensing.configured_features()), %{environments: true})
    )

    on_exit(fn -> Licensing.delete_test_override(:features) end)

    %{port: _port} = start_forward_proxy!()
    tenant = create_tenant()

    insert_pipeline(%{
      tenant_id: tenant.id,
      name: "replay: respond",
      host_pattern: @host,
      enabled: true,
      priority: 10,
      on_receive: [
        %{
          "id" => "answer",
          "plugin" => "respond",
          "settings" => %{"status" => 200, "body" => "answered", "content_type" => "text/plain"}
        }
      ]
    })

    qa =
      Environment
      |> Ash.Changeset.for_create(:create, %{name: "QA", source: :saves}, tenant: tenant.id)
      |> Ash.create!(authorize?: false)

    %{tenant: tenant, qa: qa}
  end

  defp replay(ctx, environment) do
    trace_id = Uniq.UUID.uuid7()

    result =
      ReplayExecutor.replay(
        %{
          method: "GET",
          url: "http://#{@host}/parts/1",
          headers: [{"Host", @host}],
          body: nil,
          client_protocol: "HTTP/1.1",
          mode: :proxy,
          tenant_id: ctx.tenant.id,
          direction: :forward,
          trace_id: trace_id,
          environment: environment
        },
        timeout: 10_000
      )

    {result, trace_id}
  end

  defp recorded_environment(trace_id) do
    {:ok, trace} = Ecto.UUID.dump(trace_id)

    case TrafficRepo.query!(
           "SELECT environment_id FROM http_exchanges WHERE trace_id = $1",
           [trace]
         ).rows do
      [[nil]] -> {:recorded, nil}
      [[raw]] -> {:recorded, Ecto.UUID.cast!(raw)}
      _none -> :not_yet
    end
  end

  test "runs and is recorded in the environment chosen", ctx do
    {result, trace_id} = replay(ctx, {:chosen, ctx.qa.id})

    assert {:ok, %{status: 200, body: "answered"}} = result
    qa_id = ctx.qa.id
    assert_eventually(fn -> assert recorded_environment(trace_id) == {:recorded, qa_id} end)
  end

  test "None runs in no environment", ctx do
    {result, trace_id} = replay(ctx, {:chosen, nil})

    assert {:ok, %{status: 200}} = result
    assert_eventually(fn -> assert recorded_environment(trace_id) == {:recorded, nil} end)
  end
end
