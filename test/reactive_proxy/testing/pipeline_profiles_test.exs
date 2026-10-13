defmodule ReactiveProxy.Testing.PipelineProfilesTest do
  @moduledoc """
  `Testing.PipelineProfiles`: every load-harness profile installs and
  removes cleanly in both evaluation modes, the install and removal are
  refused with test mode off, and an unknown profile is an error.
  """
  # async: false — compiling a tenant runs off the test process (the sandbox
  # must be shared) and loads a module into the one global code server.
  use ReactiveProxy.DataCase, async: false

  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Accounts.ProxyUser
  alias ReactiveProxy.Pipelines.Engine
  alias ReactiveProxy.Pipelines.Evaluator
  alias ReactiveProxy.Pipelines.Pipeline
  alias ReactiveProxy.Pipelines.Storage
  alias ReactiveProxy.ScopedEnv
  alias ReactiveProxy.SystemActor
  alias ReactiveProxy.Testing.PipelineProfiles
  alias ReactiveProxy.Testing.Variable

  setup do
    ScopedEnv.put_test_override(:test_mode_enabled, true)
    %{tenant_id: create_tenant().id}
  end

  defp pipelines(tenant_id) do
    Pipeline |> Ash.read!(actor: SystemActor.new(), tenant: tenant_id) |> Enum.map(& &1.name)
  end

  defp pipeline_states(tenant_id) do
    Pipeline
    |> Ash.read!(actor: SystemActor.new(), tenant: tenant_id)
    |> Map.new(&{&1.name, &1.enabled})
  end

  defp active_version(tenant_id) do
    case Storage.get_compilation_status(tenant_id) do
      {:ok, %{active_version: version}} -> version
      _none -> nil
    end
  end

  defp variable_keys(tenant_id) do
    Variable |> Ash.read!(actor: SystemActor.new(), tenant: tenant_id) |> Enum.map(& &1.key)
  end

  defp caller_names(tenant_id) do
    ProxyUser |> Ash.read!(authorize?: false, tenant: tenant_id) |> Enum.map(& &1.display_name)
  end

  test "profiles/0 lists the ten profiles" do
    assert PipelineProfiles.profiles() ==
             ~w(none headers json_transform script branching request_step secrets
                large_body:hold large_body:stream large_body:request)
  end

  for profile <- ~w(none headers json_transform script branching request_step secrets
                    large_body:hold large_body:stream large_body:request),
      mode <- ["interpreted", "compiled"] do
    test "#{profile} installs and removes cleanly #{mode}", %{tenant_id: tenant_id} do
      profile = unquote(profile)
      mode = unquote(mode)

      assert {:ok, %{pipeline_ids: ids, compiled_version: version}} =
               PipelineProfiles.install(tenant_id, profile, mode)

      names = pipelines(tenant_id)
      assert length(ids) == length(names)

      assert Enum.all?(
               names,
               &String.starts_with?(&1, "LOADTEST PROFILE #{String.replace(profile, ":", " ")}")
             )

      assert profile == "none" == (ids == [])
      assert profile == "secrets" == "LOADTEST_KEY" in variable_keys(tenant_id)

      assert profile in ["request_step", "large_body:request"] ==
               "LOADTEST PROFILE caller" in caller_names(tenant_id)

      # Body steps run only with the tenant's body transformations on.
      assert Ash.get!(ReactiveProxy.Accounts.Tenant, tenant_id, authorize?: false).body_transformations_enabled ==
               profile in ~w(json_transform script large_body:hold large_body:stream large_body:request)

      if mode == "compiled" do
        assert is_integer(version)
        assert active_version(tenant_id) == version
      else
        assert version == nil
      end

      assert :ok = PipelineProfiles.remove_all(tenant_id)

      # Kept, disabled: recorded executions still resolve the pipeline.
      assert length(pipelines(tenant_id)) == length(ids)
      assert Enum.all?(Map.values(pipeline_states(tenant_id)), &(&1 == false))

      assert Engine.tenant_pipelines(tenant_id) == []
      assert variable_keys(tenant_id) == []
      assert caller_names(tenant_id) == []
      assert active_version(tenant_id) == nil
    end
  end

  test "installing again replaces the previous profile and accepts atoms", %{tenant_id: tenant_id} do
    assert {:ok, %{pipeline_ids: [_]}} =
             PipelineProfiles.install(tenant_id, "headers", :interpreted)

    assert {:ok, %{pipeline_ids: [_, _, _]}} =
             PipelineProfiles.install(tenant_id, "script", :compiled)

    assert Enum.all?(pipelines(tenant_id), &String.starts_with?(&1, "LOADTEST PROFILE script"))
    assert length(pipelines(tenant_id)) == 3
    assert Enum.all?(Map.values(pipeline_states(tenant_id)), & &1)
    assert :ok = PipelineProfiles.remove_all(tenant_id)
  end

  test "the script profile runs a script on a GET too: the body variant reads the response",
       %{tenant_id: tenant_id} do
    assert {:ok, _} = PipelineProfiles.install(tenant_id, "script", "interpreted")

    matched = fn method, headers ->
      request = %{
        method: method,
        url: "http://localhost:9000/x",
        path: "/x",
        query_string: "",
        host: "localhost",
        headers: headers,
        tenant_id: tenant_id
      }

      {:ok, _request, applied} =
        Evaluator.evaluate(request, tenant_id, nil, evaluation_mode: :interpreted)

      Enum.map(applied, & &1.name)
    end

    body = %{"x-loadtest-variant" => "body"}
    assert matched.("GET", body) == ["LOADTEST PROFILE script body response"]
    assert matched.("POST", body) == ["LOADTEST PROFILE script body request"]
    assert matched.("GET", %{}) == ["LOADTEST PROFILE script header"]

    assert :ok = PipelineProfiles.remove_all(tenant_id)
  end

  test "remove_all disables the profile pipelines and the next install deletes them",
       %{tenant_id: tenant_id} do
    assert {:ok, _} = PipelineProfiles.install(tenant_id, "script", "interpreted")
    assert :ok = PipelineProfiles.remove_all(tenant_id)
    assert :ok = PipelineProfiles.remove_all(tenant_id)

    assert [
             {"LOADTEST PROFILE script body request", false},
             {"LOADTEST PROFILE script body response", false},
             {"LOADTEST PROFILE script header", false}
           ] = tenant_id |> pipeline_states() |> Enum.sort()

    assert {:ok, %{pipeline_ids: [_]}} =
             PipelineProfiles.install(tenant_id, "headers", "interpreted")

    assert pipeline_states(tenant_id) == %{"LOADTEST PROFILE headers" => true}
  end

  test "an unknown profile and an unknown mode are errors", %{tenant_id: tenant_id} do
    assert {:error, {:unknown_profile, "nope"}} =
             PipelineProfiles.install(tenant_id, "nope", "interpreted")

    assert {:error, {:unknown_mode, "turbo"}} =
             PipelineProfiles.install(tenant_id, "headers", "turbo")

    assert pipelines(tenant_id) == []
  end

  test "both calls are refused with test mode off", %{tenant_id: tenant_id} do
    ScopedEnv.put_test_override(:test_mode_enabled, false)

    assert {:error, :test_mode_disabled} =
             PipelineProfiles.install(tenant_id, "headers", "interpreted")

    assert {:error, :test_mode_disabled} = PipelineProfiles.remove_all(tenant_id)
    assert pipelines(tenant_id) == []
  end

  # The call goes out through the forward side of the same tenant: matched
  # by its own pipeline it would call again until the depth limit.
  test "request_step does not match its own service call", %{tenant_id: tenant_id} do
    assert {:ok, %{pipeline_ids: [id]}} =
             PipelineProfiles.install(tenant_id, "request_step", "interpreted",
               service_url: "http://localhost:9999/health"
             )

    pipeline = Ash.get!(Pipeline, id, actor: SystemActor.new(), tenant: tenant_id)

    # Stored conditions are plain maps; read them whatever their key type.
    fields =
      Enum.map(pipeline.conditions, fn condition ->
        Map.new(condition, fn {key, value} -> {to_string(key), value} end)
        |> Map.take(["type", "operator", "pattern", "negate"])
      end)

    assert fields == [
             %{
               "type" => "path",
               "operator" => "starts_with",
               "pattern" => "/health",
               "negate" => true
             }
           ]

    assert :ok = PipelineProfiles.remove_all(tenant_id)
  end
end
