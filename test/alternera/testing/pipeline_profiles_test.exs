defmodule Alternera.Testing.PipelineProfilesTest do
  @moduledoc """
  `Testing.PipelineProfiles`: every load-harness profile installs and
  removes cleanly in interpreted mode, the body profiles rewrite a JSON
  array as the load harness expects (the stream ones streaming, the full
  ones holding), the install and removal are refused with test mode off,
  and an unknown profile is an error.
  """
  # Async: every install here is interpreted, which compiles nothing, and
  # picks no runtime but the port runtime, the default. The compiled installs are in
  # `pipeline_profiles_compiled_test.exs` and
  # `pipeline_profiles_compiled_more_test.exs`, the `@wasmex` ones, which switch
  # the global runtime to wasmex, in
  # `pipeline_profiles_serial_test.exs`.
  use Alternera.DataCase, async: true

  import Alternera.PipelineProfilesHelpers
  import Alternera.TestHelpers

  alias Alternera.Pipelines.Engine
  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.PluginRegistry
  alias Alternera.Plugin
  alias Alternera.Plugin.CallAdapter
  alias Alternera.Plugin.Location
  alias Alternera.Plugin.Test, as: PluginTest
  alias Alternera.ScopedEnv
  alias Alternera.Testing.PipelineProfiles

  setup do
    ScopedEnv.put_test_override(:test_mode_enabled, true)
    tenant = create_tenant()
    # wasm:full stores its module as the tenant's admin.
    create_membership(create_user(), tenant)
    %{tenant_id: tenant.id}
  end

  @routes routes()
  @neighbours 24

  # The per-profile tests install two neighbours (`neighbours:`), one on the
  # run's host and one off it, instead of the default 24: the generated
  # pipelines scale with the count. The default count is checked by the
  # tests that install without the option.
  @few_neighbours 2

  @all all_profiles()

  test "profiles/0 lists the thirty-three profiles" do
    assert PipelineProfiles.profiles() == @all
    assert length(@all) == 33
  end

  # A guest profile as named runs on the port runtime, and its install
  # checks its source in the framework's host program (`mix
  # alternera.wasm_host`): without it those tests skip.
  @port_host? port_host?()

  for profile <- @all, not String.ends_with?(profile, "@wasmex") do
    if profile in guest_profiles() and not @port_host?,
      do: @tag(skip: "the WebAssembly host program is not built (mix alternera.wasm_host)")

    test "#{profile} installs and removes cleanly interpreted", %{tenant_id: tenant_id} do
      assert_installs_and_removes(tenant_id, unquote(profile), "interpreted", @few_neighbours)
    end
  end

  # Body transformations go off only once the engine stores the new list:
  # a list served from before the switch would run the previous profile's
  # body steps with them off, failing `body_unavailable`.
  test "switching to a profile without body steps stores its list before body transformations go off",
       %{tenant_id: tenant_id} do
    transformations? = fn ->
      Ash.get!(Alternera.Accounts.Tenant, tenant_id, authorize?: false).body_transformations_enabled
    end

    assert {:ok, _} = PipelineProfiles.install(tenant_id, "json_index:always", :interpreted)
    assert transformations?.()

    assert {:ok, _} = PipelineProfiles.install(tenant_id, "none", :interpreted)
    refute transformations?.()

    assert served = Engine.cached_pipelines(tenant_id)
    assert is_list(served)
    refute Enum.any?(served, &String.starts_with?(&1.name, "LOADTEST PROFILE json_index"))

    assert :ok = PipelineProfiles.remove_all(tenant_id)
  end

  # One id per pipeline across runs: the executions and the per-pipeline
  # metrics of every run of a profile land on the same pipelines.
  test "installing a profile again reuses its pipelines, as they were defined",
       %{tenant_id: tenant_id} do
    assert {:ok, %{pipeline_ids: first}} =
             PipelineProfiles.install(tenant_id, "script:full", :interpreted)

    assert :ok = PipelineProfiles.remove_all(tenant_id)

    # A pipeline an earlier run changed by hand is put back to its definition.
    [changed | _] =
      Ash.read!(Alternera.Pipelines.Pipeline, authorize?: false, tenant: tenant_id)

    Ash.update!(
      changed,
      %{
        on_error: [],
        before: [],
        implementation: [%{"id" => "continue", "type" => "continue"}],
        after: [],
        deadline_ms: 5
      },
      authorize?: false,
      tenant: tenant_id
    )

    assert {:ok, %{pipeline_ids: second}} =
             PipelineProfiles.install(tenant_id, "script:full", :interpreted)

    assert Enum.sort(second) == Enum.sort(first)
    assert Enum.all?(Map.values(pipeline_states(tenant_id)), & &1)

    restored =
      Ash.get!(Alternera.Pipelines.Pipeline, changed.id,
        authorize?: false,
        tenant: tenant_id
      )

    # Its sections again: the profile's steps around an Upstream pivot.
    assert Flow.pivot_kind(restored) == :upstream
    assert restored.before != []
    # The definition's budget: every profile pipeline's 120 s.
    assert restored.deadline_ms == 120_000

    assert :ok = PipelineProfiles.remove_all(tenant_id)
  end

  @step_context %{
    tenant_id: "00000000-0000-0000-0000-000000000000",
    pipeline_id: "00000000-0000-0000-0000-000000000001",
    pipeline_name: "profile",
    step: 0,
    content_type: "application/json"
  }

  # A step as stored, run on `body` the way the body phase runs it: whole
  # (held), and when it streams also in pieces, which must give the same
  # bytes. Returns the output and whether the step streams.
  defp run_step(step, direction, body, tenant_id) do
    step = Map.new(step, fn {key, value} -> {to_string(key), value} end)
    {:ok, module} = PluginRegistry.fetch(step["plugin"])
    settings = Map.put(step["settings"], "direction", direction)
    prepared = PluginTest.step!(module, settings)
    opts = prepared.opts
    phase = :"#{direction}_body"
    context = Map.put(@step_context, :phase, phase)
    # A WebAssembly module step runs a module its tenant stores.
    context = Map.put(context, :tenant_id, tenant_id)

    # The step held, as the runner runs it.
    held =
      case PluginTest.run_step(prepared, phase, body, PluginTest.context(context)) do
        {:ok, out, _summary} -> out
        {:ok, out, _summary, extra} -> own_body_written(out, extra, phase)
      end

    streams? = Plugin.streams(module, opts) == true

    if streams? do
      context =
        context
        |> Map.put(:adapter, prepared.adapter)
        |> Map.put_new(:view, Location.empty_view())

      {:ok, first, state} = CallAdapter.stream_init(module, opts, context)
      half = div(byte_size(body), 2)
      <<a::binary-size(^half), b::binary>> = body

      {out, state} =
        Enum.reduce([a, b], {[first], state}, fn piece, {out, state} ->
          {:ok, more, state} = CallAdapter.stream_chunk(piece, state)
          {[out, more], state}
        end)

      {:ok, last, _summary} = CallAdapter.stream_finish(state)
      assert IO.iodata_to_binary([out, last]) == held
    end

    {held, streams?}
  end

  # A call/3 step that holds its body (a Full body Script) hands the new
  # body back as a write of its own whole body, which the runner applies.
  defp own_body_written(body, extra, phase) do
    Enum.reduce(Map.get(extra, :writes, []), body, fn
      {%{in: ^phase, path: nil}, value}, _body -> value
      _write, body -> body
    end)
  end

  @records ~s([{"id":1,"name":"a"},{"id":2,"name":"b"}])

  for {profile, streams?} <- [
        {"transform:stream", true},
        {"transform:full", false},
        {"script:stream", true},
        {"script:full", false},
        {"javascript:full", false},
        {"lua54:full", false},
        {"wasm:full", false}
      ] do
    test "#{profile} rewrites a JSON array on both sides, streams? #{streams?}",
         %{tenant_id: tenant_id} do
      assert {:ok, _ids} =
               PipelineProfiles.install(tenant_id, unquote(profile), "interpreted", neighbours: 0)

      pipeline =
        pipeline(
          tenant_id,
          "LOADTEST PROFILE #{String.replace(unquote(profile), ":", " ")} /small"
        )

      # The full ones hold the body with no limit, so a large one is spooled.
      assert pipeline.body_max_bytes == if(unquote(streams?), do: nil, else: 0)

      %{request: request, response: response} = Flow.split(pipeline)

      for {[step], direction, mark} <- [
            {request, "request", "req"},
            {response, "response", "res"}
          ] do
        {out, streams?} = run_step(step, direction, @records, tenant_id)
        assert streams? == unquote(streams?)

        expected =
          case unquote(profile) do
            "transform:" <> _ ->
              [%{"lt" => mark}, [%{"id" => 1, "name" => "a"}, %{"id" => 2, "name" => "b"}]]

            _each_record ->
              [
                %{"id" => 1, "name" => "a", "lt" => mark},
                %{"id" => 2, "name" => "b", "lt" => mark}
              ]
          end

        assert Jason.decode!(out) == expected
        # The large-file client and the mock count this, not the JSON.
        assert out =~ ~s("lt":"#{mark}")
      end

      assert :ok = PipelineProfiles.remove_all(tenant_id)
    end
  end

  # The trivial profiles measure the call: a constant into a variable, on
  # the head, holding no body.
  for profile <- ~w(script:trivial javascript:trivial lua54:trivial) do
    test "#{profile} returns 1 into a variable on both sides, reading no body",
         %{tenant_id: tenant_id} do
      assert {:ok, _ids} =
               PipelineProfiles.install(tenant_id, unquote(profile), "interpreted", neighbours: 0)

      pipeline = pipeline(tenant_id, "LOADTEST PROFILE #{profile_name(unquote(profile))} /small")
      assert pipeline.body_max_bytes == nil

      refute Ash.get!(Alternera.Accounts.Tenant, tenant_id, authorize?: false).body_transformations_enabled

      %{request: [request], response: [response]} = Flow.split(pipeline)

      for {step, side} <- [{request, "req"}, {response, "res"}] do
        assert step["settings"]["source"] == "return 1"
        assert step["settings"]["target"] == %{"in" => "vars", "name" => "loadtest_#{side}"}

        assert step["settings"]["reads_body"] ==
                 if(unquote(profile) == "script:trivial", do: nil, else: false)
      end

      assert :ok = PipelineProfiles.remove_all(tenant_id)
    end
  end

  test "remove_all disables the profile pipelines and the next install keeps them, off",
       %{tenant_id: tenant_id} do
    assert {:ok, _} = PipelineProfiles.install(tenant_id, "script:full", "interpreted")
    assert :ok = PipelineProfiles.remove_all(tenant_id)
    assert :ok = PipelineProfiles.remove_all(tenant_id)

    states = pipeline_states(tenant_id)
    assert map_size(states) == length(@routes) + @neighbours
    assert Enum.all?(states, fn {_name, enabled} -> enabled == false end)
    assert states["LOADTEST PROFILE script full /small"] == false

    assert {:ok, _} = PipelineProfiles.install(tenant_id, "headers", "interpreted")

    states = pipeline_states(tenant_id)
    assert map_size(states) == 2 * length(@routes) + @neighbours
    assert states["LOADTEST PROFILE headers /small"]
    assert states["LOADTEST PROFILE neighbour 1"]
    assert states["LOADTEST PROFILE script full /small"] == false
  end

  # A large payload mapped whole takes more than the default 10 s under load:
  # every profile step may take 60 s, and its pipeline's budget holds both
  # sides, the same for every profile so none times out where another is
  # only slow.
  for {profile, plugin} <- [
        {"script:stream", "script"},
        {"script:full", "script"},
        {"javascript:full", "javascript"},
        {"lua54:full", "lua54"},
        {"javascript:trivial", "javascript"},
        {"lua54:trivial", "lua54"},
        {"script:trivial", "script"},
        {"wasm:full", "wasm_module"},
        {"transform:stream", "transform"},
        {"transform:full", "transform"},
        {"json_index:auto", "set"},
        {"validate:split", "validate"},
        {"script_json:json", "script"}
      ] do
    test "#{profile}'s #{plugin} steps may take 60 s, within a 120 s budget",
         %{tenant_id: tenant_id} do
      assert {:ok, %{pipeline_ids: ids}} =
               PipelineProfiles.install(tenant_id, unquote(profile), "interpreted", neighbours: 0)

      own =
        for id <- ids,
            pipeline =
              Ash.get!(Alternera.Pipelines.Pipeline, id,
                authorize?: false,
                tenant: tenant_id
              ),
            not String.contains?(pipeline.name, "neighbour"),
            do: pipeline

      assert own != []

      for pipeline <- own do
        assert pipeline.deadline_ms == 120_000
        %{request: request, response: response} = Flow.split(pipeline)
        steps = request ++ response

        assert Enum.all?(
                 steps,
                 &(&1["plugin"] == unquote(plugin) and &1["timeout_ms"] == 60_000)
               )
      end

      assert :ok = PipelineProfiles.remove_all(tenant_id)
    end
  end

  # The 60 s reaches every plugin step: inside a choice or a try, and in a
  # definition written in sections; a container takes none.
  test "steps inside containers and in sections get the 60 s timeout",
       %{tenant_id: tenant_id} do
    for profile <- ~w(branching request_step) do
      assert {:ok, _ids} = PipelineProfiles.install(tenant_id, profile, "interpreted")

      pipeline =
        pipeline(tenant_id, "LOADTEST PROFILE #{profile} /small")

      steps = plugin_steps(pipeline.before ++ pipeline.implementation ++ pipeline.after)
      assert steps != [], profile
      assert Enum.all?(steps, &(&1["timeout_ms"] == 60_000)), profile
    end

    assert :ok = PipelineProfiles.remove_all(tenant_id)
  end

  defp plugin_steps(nodes) do
    Enum.flat_map(nodes, fn
      %{"plugin" => _plugin} = step when not is_map_key(step, "type") ->
        [step]

      node ->
        refute Map.has_key?(node, "timeout_ms")

        ~w(steps otherwise branches catches)
        |> Enum.flat_map(&Map.get(node, &1, []))
        |> plugin_steps()
    end)
  end

  test "wasm:full stores its module only as an admin whose account is enabled" do
    tenant = create_tenant()
    user = create_user()
    create_membership(user, tenant)

    Ash.update!(user, %{disabled: true}, action: :update_admin_status, authorize?: false)

    assert {:error, :no_tenant_admin} =
             PipelineProfiles.install(tenant.id, "wasm:full", "interpreted")
  end

  test "an unknown profile and an unknown mode are errors", %{tenant_id: tenant_id} do
    assert {:error, {:unknown_profile, "nope"}} =
             PipelineProfiles.install(tenant_id, "nope", "interpreted")

    assert {:error, {:unknown_mode, "turbo"}} =
             PipelineProfiles.install(tenant_id, "headers", "turbo")

    assert pipelines(tenant_id) == []
  end

  # Interpreted evaluation always records, so the run would get rows it
  # asked not to; refused before any pipeline is created.
  test "execution recording off is refused in interpreted mode, installing nothing",
       %{tenant_id: tenant_id} do
    assert {:error, :interpreted_always_records} =
             PipelineProfiles.install(tenant_id, "headers", "interpreted",
               record_execution: false
             )

    assert pipelines(tenant_id) == []
  end

  test "both calls are refused with test mode off", %{tenant_id: tenant_id} do
    ScopedEnv.put_test_override(:test_mode_enabled, false)

    assert {:error, :test_mode_disabled} =
             PipelineProfiles.install(tenant_id, "headers", "interpreted")

    assert {:error, :test_mode_disabled} = PipelineProfiles.remove_all(tenant_id)
    assert pipelines(tenant_id) == []
  end

  # The pair differs only in the cache, also when one pipeline from an
  # earlier run is updated to the other's definition.
  test "upstream and response_cache differ only in the cache around the Upstream",
       %{tenant_id: tenant_id} do
    implementation = fn profile ->
      tenant_id
      |> all_pipelines()
      |> Enum.find(&(&1.name == "LOADTEST PROFILE #{profile} /fast"))
      |> then(&{&1.before, &1.implementation, &1.after})
    end

    assert {:ok, _} = PipelineProfiles.install(tenant_id, "response_cache", "interpreted")
    assert {:ok, _} = PipelineProfiles.install(tenant_id, "upstream", "interpreted")
    assert {:ok, _} = PipelineProfiles.install(tenant_id, "response_cache", "interpreted")

    assert {[], [%{"id" => "upstream", "type" => "upstream"}], []} =
             implementation.("upstream")

    assert {[],
            [
              %{
                "type" => "around",
                "plugin" => "response_cache",
                "settings" => %{"ttl" => 300},
                "steps" => [%{"id" => "upstream", "type" => "upstream"}]
              }
            ], []} = implementation.("response_cache")

    assert :ok = PipelineProfiles.remove_all(tenant_id)
  end

  # A profile is shaped like a real tenant's: each load request matches the
  # pipeline of its route on the run's host, after the neighbours were
  # tried; other hosts and other paths match nothing.
  test "a request matches its route's pipeline on the run's host, never a neighbour",
       %{tenant_id: tenant_id} do
    assert {:ok, _ids} =
             PipelineProfiles.install(tenant_id, "headers", "interpreted", host: "load.test")

    assert matched(tenant_id, "GET", "load.test", "/fast") == ["LOADTEST PROFILE headers /fast"]

    assert matched(tenant_id, "PUT", "load.test", "/small/7") == [
             "LOADTEST PROFILE headers /small"
           ]

    assert matched(tenant_id, "GET", "load.test", "/payload/10") == [
             "LOADTEST PROFILE headers /payload"
           ]

    # The neighbours sort first, so the matcher checks them on every request.
    priorities = tenant_id |> all_pipelines() |> Map.new(&{&1.name, &1.priority})
    assert priorities["LOADTEST PROFILE headers /fast"] == 100
    assert priorities["LOADTEST PROFILE neighbour 1"] == 50
    assert priorities["LOADTEST PROFILE neighbour 2"] == 50

    assert matched(tenant_id, "GET", "localhost", "/fast") == []
    assert matched(tenant_id, "GET", "load.test", "/other") == []

    # The neighbours match their own traffic, which the load never sends.
    assert matched(tenant_id, "GET", "load.test", "/api/v1/orders/1") == [
             "LOADTEST PROFILE neighbour 1"
           ]

    assert matched(tenant_id, "GET", "svc-2.example.com", "/customers") == [
             "LOADTEST PROFILE neighbour 2"
           ]

    assert :ok = PipelineProfiles.remove_all(tenant_id)
  end

  # The call goes out through the forward side of the same tenant: matched
  # by the profile it would call again until the depth limit. `/health` is
  # no route of the profile.
  test "request_step does not match its own service call", %{tenant_id: tenant_id} do
    assert {:ok, _ids} =
             PipelineProfiles.install(tenant_id, "request_step", "interpreted",
               service_url: "http://localhost:9999/health"
             )

    assert matched(tenant_id, "GET", "localhost", "/health") == []

    assert matched(tenant_id, "GET", "localhost", "/json") == [
             "LOADTEST PROFILE request_step /json"
           ]

    assert :ok = PipelineProfiles.remove_all(tenant_id)
  end

  # The profile measures the Request step alone: it answers the client
  # itself, so the load request never goes upstream.
  test "request_step answers with the call's status instead of going upstream",
       %{tenant_id: tenant_id} do
    assert {:ok, _ids} = PipelineProfiles.install(tenant_id, "request_step", "interpreted")

    pipeline =
      tenant_id
      |> all_pipelines()
      |> Enum.find(&(&1.name == "LOADTEST PROFILE request_step /fast"))

    steps = pipeline.before ++ pipeline.implementation

    assert Enum.map(steps, &(&1["plugin"] || &1["type"])) == ["request", "respond"]
    assert List.last(steps)["settings"]["status"] == "${var.svc_status}"

    assert :ok = PipelineProfiles.remove_all(tenant_id)
  end
end
