defmodule Alternera.SimulatorFixtures do
  @moduledoc "What the simulator's tests share: a tenant with it on, saved requests, mocks, rows and runs."

  use Boundary, top_level?: true, check: [in: false, out: false]

  import ExUnit.Assertions

  alias Alternera.SettingsCache
  alias Alternera.SystemActor
  alias Alternera.TenantFeatures
  alias Alternera.TestHelpers
  alias Alternera.Testing.SavedRequest
  alias Alternera.Testing.Simulation
  alias Alternera.Testing.Simulator
  alias Alternera.Testing.Simulator.Registry, as: Runs
  alias Alternera.Testing.SimulatorHost
  alias Alternera.Testing.Test
  alias Alternera.TrafficRepo

  @doc "Turns the tenant's simulator on or off."
  def switch_simulator(tenant, on?) do
    {:ok, tenant} = TenantFeatures.put(tenant, :simulator, on?, SystemActor.new())
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    tenant
  end

  @doc "A tenant with the simulator on and a developer in it."
  def simulating(attrs \\ %{}) do
    tenant = attrs |> TestHelpers.create_tenant() |> switch_simulator(true)
    developer = TestHelpers.create_user()
    TestHelpers.create_membership(developer, tenant, "developer")
    %{tenant: tenant, developer: developer}
  end

  def saved_request(ctx, url, attrs \\ %{}) do
    {content, attrs} = Map.pop(attrs, :content, %{})
    n = System.unique_integer([:positive])

    SavedRequest.create!(
      Map.merge(
        %{
          tenant_id: ctx.tenant.id,
          name: "Request #{n}",
          method: "GET",
          content: Map.merge(%{url: url, headers: [], body: nil}, content)
        },
        attrs
      ),
      actor: ctx.developer,
      tenant: ctx.tenant.id
    )
  end

  @doc "A mock that is off: it answers no ordinary traffic."
  def mock(ctx, attrs \\ %{}) do
    Test
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: ctx.tenant.id,
          name: "mock #{System.unique_integer([:positive])}",
          type: :mock,
          enabled: false,
          status_code: 200,
          response_text_body: "from the mock",
          conditions: %{"any" => %{"type" => "path", "operator" => "starts_with", "value" => "/"}}
        },
        attrs
      )
    )
    |> Ash.create!(authorize?: false, tenant: ctx.tenant.id)
  end

  def allow_host(ctx, pattern, max_per_second \\ nil) do
    SimulatorHost.create!(
      %{tenant_id: ctx.tenant.id, host_pattern: pattern, max_per_second: max_per_second},
      actor: SystemActor.new(),
      tenant: ctx.tenant.id
    )
  end

  def send_row(saved, attrs \\ %{}) do
    Map.merge(
      %{
        "id" => "s-#{saved.id}",
        "saved_request_id" => saved.id,
        "rate" => 10,
        "per" => "second",
        "volume" => 1
      },
      attrs
    )
  end

  def rule(id, answer, attrs \\ %{}), do: Map.merge(%{"id" => id, "answer" => answer}, attrs)

  def simulation(ctx, attrs) do
    Simulation.create!(
      Map.merge(
        %{
          tenant_id: ctx.tenant.id,
          name: "Simulation #{System.unique_integer([:positive])}",
          duration_seconds: 1
        },
        attrs
      ),
      actor: ctx.developer,
      tenant: ctx.tenant.id
    )
  end

  @doc "Starts a run and ends it with the test."
  def start_run!(ctx, attrs) do
    {:ok, run} = ctx |> simulation(attrs) |> Simulator.start(ctx.developer)
    ExUnit.Callbacks.on_exit(fn -> Simulator.stop(run, "the test") end)
    run
  end

  @doc "Runs a simulation to its end and answers its last result."
  def run_to_end!(ctx, attrs) do
    run = start_run!(ctx, attrs)
    :ok = Simulator.subscribe(run.id)
    {run, await_end(run)}
  end

  def await_end(%{id: id} = run) do
    receive do
      {:simulation_run, ^id, %{status: :running}} -> await_end(run)
      {:simulation_run, ^id, result} -> result
    after
      15_000 -> flunk("the run did not end")
    end
  end

  @doc "A traceparent of the run, as a call one of its requests led to carries it."
  def traceparent(run) do
    trace_id = Ecto.UUID.generate()
    :ok = Runs.expect(run.id, %{trace_id: trace_id, row: "s", led_to?: true})
    "00-#{String.replace(trace_id, "-", "")}-00f067aa0ba902b7-01"
  end

  @doc "The recorded exchanges of the tenant once there are `count`: maps of the named columns."
  def exchanges(ctx, count, attempts \\ 250) do
    %{rows: rows, columns: columns} =
      TrafficRepo.query!(
        "SELECT url, method, status_code, simulation_run_id::text, environment_id::text, " <>
          "metadata, request_headers, trace_id::text FROM http_exchanges " <>
          "WHERE tenant_id = $1 AND status_code IS NOT NULL",
        [Ecto.UUID.dump!(ctx.tenant.id)]
      )

    cond do
      length(rows) >= count ->
        Enum.map(rows, &Map.new(Enum.zip(Enum.map(columns, fn c -> String.to_atom(c) end), &1)))

      attempts > 0 ->
        Process.sleep(20)
        exchanges(ctx, count, attempts - 1)

      true ->
        flunk("#{length(rows)} exchanges were recorded, not #{count}")
    end
  end
end
