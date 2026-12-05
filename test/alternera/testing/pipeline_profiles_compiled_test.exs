defmodule Alternera.Testing.PipelineProfilesCompiledTest do
  @moduledoc """
  `Testing.PipelineProfiles`: the first half of the load-harness profiles
  but the `@wasmex` ones install and remove cleanly in compiled mode, and
  installing one profile after another disables the first. The second half
  is in `pipeline_profiles_compiled_more_test.exs`, a module of its own so
  that the two halves run side by side. The interpreted installs are in
  `pipeline_profiles_test.exs`; the `@wasmex` profiles, which set the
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
  # count is checked by the test that installs without the option.
  @few_neighbours 2

  for profile <- compiled_profiles(:first) do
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
end
