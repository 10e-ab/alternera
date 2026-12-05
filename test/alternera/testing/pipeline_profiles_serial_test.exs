defmodule Alternera.Testing.PipelineProfilesSerialTest do
  @moduledoc """
  `Testing.PipelineProfiles`: every load-harness profile installs and
  removes cleanly in compiled mode, and a `@wasmex` profile in both modes; a
  guest profile picks the WebAssembly runtime and puts it back. The
  interpreted installs are in `pipeline_profiles_test.exs`, which runs
  async.
  """
  # async: false — compiling a tenant runs off the test process (the sandbox
  # must be shared) and loads a module into the one global code server; a
  # `@wasmex` profile sets the WebAssembly framework's global `:runtime` env.
  use Alternera.DataCase, async: false

  import Alternera.PipelineProfilesHelpers
  import Alternera.TestHelpers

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
  # pipelines and the compiled module scale with the count, and compiling
  # and formatting that module is most of a compiled install. The default
  # count is checked by the tests that install without the option.
  @few_neighbours 2

  # A guest profile as named runs on the port runtime, and its install
  # checks its source in the framework's host program (`mix
  # alternera.wasm_host`): without it those tests skip.
  @port_host? port_host?()

  for profile <- all_profiles(),
      mode <- ["interpreted", "compiled"],
      mode == "compiled" or String.ends_with?(profile, "@wasmex") do
    if profile in guest_profiles() and not @port_host?,
      do: @tag(skip: "the WebAssembly host program is not built (mix alternera.wasm_host)")

    test "#{profile} installs and removes cleanly #{mode}", %{tenant_id: tenant_id} do
      assert_installs_and_removes(tenant_id, unquote(profile), unquote(mode), @few_neighbours)
    end
  end

  test "installing another profile disables the previous one and accepts atoms",
       %{tenant_id: tenant_id} do
    assert {:ok, %{pipeline_ids: headers_ids}} =
             PipelineProfiles.install(tenant_id, "headers", :interpreted)

    assert length(headers_ids) == length(@routes) + @neighbours

    assert {:ok, %{pipeline_ids: ids}} =
             PipelineProfiles.install(tenant_id, "script:stream", :compiled)

    # The neighbours are the same pipelines; the headers ones are kept, off.
    neighbour_ids = Enum.take(ids, -@neighbours)
    assert neighbour_ids == Enum.take(headers_ids, -@neighbours)

    states = pipeline_states(tenant_id)
    assert map_size(states) == 2 * length(@routes) + @neighbours

    for {name, enabled} <- states do
      assert enabled == not String.contains?(name, "headers"), name
    end

    assert :ok = PipelineProfiles.remove_all(tenant_id)
  end

  # The guest profiles pick the WebAssembly runtime: the port runtime as
  # named, wasmex with `@wasmex`; anything else, and remove_all, put back
  # what the first one found.
  if not @port_host?,
    do: @tag(skip: "the WebAssembly host program is not built (mix alternera.wasm_host)")

  test "a guest profile sets the runtime and remove_all puts it back", %{tenant_id: tenant_id} do
    runtime = fn -> Application.get_env(:alternera_plugin_wasm_framework, :runtime) end
    found = runtime.()

    assert {:ok, _} =
             PipelineProfiles.install(tenant_id, "javascript:trivial@wasmex", "interpreted")

    assert runtime.() == :wasmex
    assert pipeline(tenant_id, "LOADTEST PROFILE javascript trivial wasmex /small").enabled

    assert {:ok, _} = PipelineProfiles.install(tenant_id, "javascript:trivial", "interpreted")
    assert runtime.() == :port
    refute pipeline(tenant_id, "LOADTEST PROFILE javascript trivial wasmex /small").enabled

    assert {:ok, _} = PipelineProfiles.install(tenant_id, "lua54:full@wasmex", "interpreted")
    assert runtime.() == :wasmex
    assert {:ok, _} = PipelineProfiles.install(tenant_id, "headers", "interpreted")
    assert runtime.() == found

    assert {:ok, _} = PipelineProfiles.install(tenant_id, "wasm:full", "interpreted")
    assert :ok = PipelineProfiles.remove_all(tenant_id)
    assert runtime.() == found
  end

  if not @port_host?,
    do: @tag(skip: "the WebAssembly host program is not built (mix alternera.wasm_host)")

  test "an install that fails leaves the runtime as it found it" do
    tenant = create_tenant()
    found = Application.get_env(:alternera_plugin_wasm_framework, :runtime)

    # No tenant admin: wasm:full cannot store its module.
    assert {:error, :no_tenant_admin} =
             PipelineProfiles.install(tenant.id, "wasm:full", "interpreted")

    assert Application.get_env(:alternera_plugin_wasm_framework, :runtime) == found
  end
end
