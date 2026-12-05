defmodule Alternera.PipelineProfilesHelpers do
  @moduledoc """
  The checks and readers `Testing.PipelineProfiles`' tests share: the
  interpreted installs run async in `pipeline_profiles_test.exs`, the
  compiled ones async in `pipeline_profiles_compiled_test.exs` and
  `pipeline_profiles_compiled_more_test.exs`, and those that pick the
  wasmex runtime (`@wasmex`) serially in `pipeline_profiles_serial_test.exs`.
  """

  # Test support that reaches into the pipelines and `Testing`: a boundary
  # of its own that is not checked, like `Alternera.MaskingFixtures`.
  use Boundary, top_level?: true, check: [in: false, out: false]

  import ExUnit.Assertions

  alias Alternera.Accounts.ProxyUser
  alias Alternera.Pipelines.Engine
  alias Alternera.Pipelines.Evaluator
  alias Alternera.Pipelines.Pipeline
  alias Alternera.Pipelines.Storage
  alias Alternera.PluginWasmFramework.Runtime.Port.Binary
  alias Alternera.SystemActor
  alias Alternera.Testing.PipelineProfiles
  alias Alternera.Testing.Variable

  @routes ~w(/fast /json /list /medium /small /payload /upload)

  @guest ~w(javascript:trivial javascript:full lua54:trivial lua54:full wasm:full)
  @all ~w(none headers transform:stream transform:full script:stream script:full
          script:trivial javascript:trivial javascript:full lua54:trivial lua54:full
          wasm:full branching request_step secrets secrets:body large_body:request upstream
          response_cache json_index:auto json_index:off json_index:always json_write:auto
          json_write:off validate:split validate:whole script_json:decode
          script_json:json) ++ Enum.map(@guest, &(&1 <> "@wasmex"))

  @doc "The routes a profile installs one pipeline for."
  def routes, do: @routes

  @doc "Every profile, in `PipelineProfiles.profiles/0`'s order."
  def all_profiles, do: @all

  @doc """
  The guest profiles as named, which run on the port runtime: each has a
  `@wasmex` variant on wasmex.
  """
  def guest_profiles, do: @guest

  @doc """
  One half of the profiles but the `@wasmex` ones, for the two modules whose
  compiled installs run side by side.
  """
  def compiled_profiles(half) do
    profiles = Enum.reject(@all, &String.ends_with?(&1, "@wasmex"))
    {first, second} = Enum.split(profiles, div(length(profiles), 2))
    if half == :first, do: first, else: second
  end

  @doc """
  Whether the framework's host program is built (`mix alternera.wasm_host`):
  a guest profile as named runs on the port runtime, and its install checks
  its source in it.
  """
  def port_host?, do: Binary.available?()

  def pipelines(tenant_id) do
    Pipeline |> Ash.read!(actor: SystemActor.new(), tenant: tenant_id) |> Enum.map(& &1.name)
  end

  def all_pipelines(tenant_id),
    do: Ash.read!(Pipeline, actor: SystemActor.new(), tenant: tenant_id)

  def pipeline(tenant_id, name) do
    Pipeline
    |> Ash.read!(actor: SystemActor.new(), tenant: tenant_id)
    |> Enum.find(&(&1.name == name)) || flunk("no pipeline #{name}")
  end

  @doc "The names of the pipelines a request matches, in the order they ran."
  def matched(tenant_id, method, host, path) do
    request = %{
      method: method,
      url: "http://#{host}:9999#{path}",
      path: path,
      query_string: "",
      host: host,
      headers: %{},
      tenant_id: tenant_id
    }

    {:ok, _request, applied} =
      Evaluator.evaluate(request, tenant_id, nil, evaluation_mode: :interpreted)

    Enum.map(applied, & &1.name)
  end

  def pipeline_states(tenant_id) do
    Pipeline
    |> Ash.read!(actor: SystemActor.new(), tenant: tenant_id)
    |> Map.new(&{&1.name, &1.enabled})
  end

  def active_version(tenant_id) do
    case Storage.get_compilation_status(tenant_id) do
      {:ok, %{active_version: version}} -> version
      _none -> nil
    end
  end

  def variable_keys(tenant_id) do
    Variable |> Ash.read!(actor: SystemActor.new(), tenant: tenant_id) |> Enum.map(& &1.key)
  end

  def caller_names(tenant_id) do
    ProxyUser |> Ash.read!(authorize?: false, tenant: tenant_id) |> Enum.map(& &1.display_name)
  end

  @doc """
  A profile's pipelines are named by it: `javascript:full@wasmex` is
  `javascript full wasmex`.
  """
  def profile_name(profile),
    do: profile |> String.replace(":", " ") |> String.replace("@wasmex", " wasmex")

  @doc """
  Installs `profile` in `mode` with `neighbours` neighbours, checks what it
  made, removes it and checks that it is gone.
  """
  def assert_installs_and_removes(tenant_id, profile, mode, neighbours) do
    assert {:ok, %{pipeline_ids: ids, compiled_version: version}} =
             PipelineProfiles.install(tenant_id, profile, mode, neighbours: neighbours)

    names = pipelines(tenant_id)
    assert length(ids) == length(names)
    {found, own} = Enum.split_with(names, &(&1 =~ ~r/^LOADTEST PROFILE neighbour \d+$/))

    assert Enum.all?(
             own,
             &String.starts_with?(&1, "LOADTEST PROFILE #{profile_name(profile)} /")
           )

    # One pipeline per route, and the neighbours, but none for the baseline.
    if profile == "none" do
      assert ids == []
    else
      assert length(own) == length(@routes)
      assert length(found) == neighbours
    end

    assert profile in ["secrets", "secrets:body"] == "LOADTEST_KEY" in variable_keys(tenant_id)

    assert profile in ["request_step", "large_body:request"] ==
             "LOADTEST PROFILE caller" in caller_names(tenant_id)

    # Body steps run only with the tenant's body transformations on.
    assert Ash.get!(Alternera.Accounts.Tenant, tenant_id, authorize?: false).body_transformations_enabled ==
             profile in ~w(transform:stream transform:full script:stream script:full
                           javascript:full lua54:full wasm:full javascript:full@wasmex
                           lua54:full@wasmex wasm:full@wasmex large_body:request secrets:body
                           json_index:auto json_index:off json_index:always json_write:auto
                           json_write:off validate:split validate:whole script_json:decode
                           script_json:json)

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
