defmodule Alternera.Testing.PipelineProfilesSerialTest do
  @moduledoc """
  `Testing.PipelineProfiles`: a `@wasmex` profile installs and removes
  cleanly in both modes, and a guest profile picks the WebAssembly runtime
  and puts it back. The other profiles' installs run async, interpreted in
  `pipeline_profiles_test.exs` and compiled in
  `pipeline_profiles_compiled_test.exs`.
  """
  # async: false — a `@wasmex` profile sets the WebAssembly framework's global
  # `:runtime` env, which every guest step of every test reads.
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

  # The per-profile tests install two neighbours (`neighbours:`), one on the
  # run's host and one off it, instead of the default 24: the generated
  # pipelines and the compiled module scale with the count, and compiling
  # and formatting that module is most of a compiled install.
  @few_neighbours 2

  # A guest profile as named runs on the port runtime, and its install
  # checks its source in the framework's host program (`mix
  # alternera.wasm_host`): without it those tests skip.
  @port_host? port_host?()

  for profile <- all_profiles(),
      String.ends_with?(profile, "@wasmex"),
      mode <- ["interpreted", "compiled"] do
    if profile in guest_profiles() and not @port_host?,
      do: @tag(skip: "the WebAssembly host program is not built (mix alternera.wasm_host)")

    test "#{profile} installs and removes cleanly #{mode}", %{tenant_id: tenant_id} do
      assert_installs_and_removes(tenant_id, unquote(profile), unquote(mode), @few_neighbours)
    end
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
