defmodule Alternera.Testing.PipelineProfilesCompiledMoreTest do
  @moduledoc """
  `Testing.PipelineProfiles`: the second half of the load-harness profiles
  but the `@wasmex` ones install and remove cleanly in compiled mode. The
  first half is in `pipeline_profiles_compiled_test.exs`, a module of its
  own so that the two halves run side by side. The interpreted installs
  are in `pipeline_profiles_test.exs`; the `@wasmex` profiles, which set the
  WebAssembly runtime for the whole node, in
  `pipeline_profiles_serial_test.exs`.
  """
  # Async: the compile runs in `Pipelines.CompilationSupervisor` on the
  # test's `$callers` chain (`Alternera.ScopedEnv`), so it reads through the
  # test's own sandbox; the module it loads is the tenant's own, named by
  # the tenant's id; a guest profile here picks the port runtime, the default.
  use Alternera.DataCase, async: true

  import Alternera.PipelineProfilesHelpers
  import Alternera.TestHelpers

  alias Alternera.ScopedEnv

  setup do
    ScopedEnv.put_test_override(:test_mode_enabled, true)
    tenant = create_tenant()
    # wasm:full stores its module as the tenant's admin.
    create_membership(create_user(), tenant)
    %{tenant_id: tenant.id}
  end

  # Two neighbours, as in `pipeline_profiles_compiled_test.exs`.
  @few_neighbours 2

  for profile <- compiled_profiles(:second) do
    # A guest profile as named runs on the port runtime, and its install
    # checks its source in the framework's host program (`mix
    # alternera.wasm_host`): without it the test skips. Asked per profile, as
    # a half may hold no guest profile at all.
    if profile in guest_profiles() and not port_host?(),
      do: @tag(skip: "the WebAssembly host program is not built (mix alternera.wasm_host)")

    test "#{profile} installs and removes cleanly compiled", %{tenant_id: tenant_id} do
      assert_installs_and_removes(tenant_id, unquote(profile), "compiled", @few_neighbours)
    end
  end
end
