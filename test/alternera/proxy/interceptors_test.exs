defmodule Alternera.Proxy.InterceptorsTest do
  use ExUnit.Case, async: true

  alias Alternera.Pipelines.ProxyHook, as: PipelinesProxyHook
  alias Alternera.Proxy.Interceptors.PipelineHook
  alias Alternera.Proxy.Interceptors.SimulationHook
  alias Alternera.Proxy.Interceptors.TestHook
  alias Alternera.Testing.ProxyHook, as: TestingProxyHook
  alias Alternera.Testing.Simulator.ProxyHook, as: SimulatorProxyHook

  @proxy ~r/^Elixir\.Alternera\.(Proxy|ReverseProxy)(\.|$)/
  @interceptors ~r/^Elixir\.Alternera\.(Pipelines|Plugins?|Testing|Review)(\.|$)/
  # The SDK modules the proxy calls: the body handle it spools and streams;
  # `Plugin.Variables.client_ref/2`, the client key a usage plan counts
  # under and a template reads as `${client.ref}`; and
  # `Plugin.Provisional.Source.empty_receive?/3`, which tells the recording a
  # source trigger's empty receive. The SDK depends on nothing of the
  # proxy, so they call none of the above.
  @sdk [
    Alternera.Plugin.Body,
    Alternera.Plugin.Provisional.Source,
    Alternera.Plugin.Variables
  ]

  # The boundaries the proxy may reach. `Alternera` is the Kernel, whose
  # `dirty_xrefs` are its own exceptions; the rest may hold no exception to
  # either family.
  @proxy_side [
    Alternera.Proxy,
    Alternera.ReverseProxy,
    Alternera.SSL,
    Alternera.Telemetry
  ]
  @families ~r/^Elixir\.Alternera\.(Pipelines|Plugins|Testing|Review|Editing)(\.|$)/

  defp boundary_opts(module) do
    [definition] = Keyword.fetch!(module.__info__(:attributes), Boundary)
    definition.opts
  end

  defp beams do
    :alternera
    |> Application.app_dir("ebin")
    |> Path.join("*.beam")
    |> Path.wildcard()
  end

  defp imports(beam) do
    {:ok, {_module, [imports: imports]}} =
      :beam_lib.chunks(String.to_charlist(beam), [:imports])

    imports
  end

  test "the configured implementations are registered at start" do
    assert :persistent_term.get(PipelineHook) == PipelinesProxyHook
    assert :persistent_term.get(TestHook) == TestingProxyHook
    assert :persistent_term.get(SimulationHook) == SimulatorProxyHook
  end

  test "the proxy calls neither pipelines nor tests but through a hook" do
    calls =
      for beam <- beams(),
          Path.basename(beam, ".beam") =~ @proxy,
          {module, function, arity} <- imports(beam),
          Atom.to_string(module) =~ @interceptors,
          module not in @sdk do
        {Path.basename(beam, ".beam"), module, function, arity}
      end

    assert calls == []
  end

  test "no boundary on the proxy's side lets it past the compiler" do
    for boundary <- [Alternera | @proxy_side], dep <- boundary_opts(boundary)[:deps] do
      refute Atom.to_string(dep) =~ @families, "#{inspect(boundary)} depends on #{inspect(dep)}"
    end

    for boundary <- @proxy_side, xref <- Keyword.get(boundary_opts(boundary), :dirty_xrefs, []) do
      refute Atom.to_string(xref) =~ @families, "#{inspect(boundary)} skips #{inspect(xref)}"
    end
  end

  test "each hook function hands on to a callback of the same name and arity" do
    for {hook, plain} <- [
          {PipelineHook,
           [
             register: 1,
             stop: 1,
             clear_stop: 1,
             key: 1,
             exchange_outcome: 1,
             put_exchange_outcome: 2,
             put_ids: 3,
             secret_owner: 2
           ]},
          {TestHook,
           [register: 1, unavailable: 1, cap_bytes: 1, control_header_key?: 1, dispatch: 6]},
          {SimulationHook, [register: 1]}
        ] do
      functions = hook.__info__(:functions) -- plain
      callbacks = hook.behaviour_info(:callbacks)

      assert Enum.sort(functions -- [:__info__]) == Enum.sort(callbacks)
    end
  end

  describe "a request with no pipelines reaches no implementation" do
    test "an exchange without a stop reads nil" do
      assert PipelineHook.stop(nil) == nil
      assert PipelineHook.stop(%{stop: nil}) == nil
      assert PipelineHook.stop(%{stop: %{status: :error}}) == %{status: :error}
    end

    test "clearing a stop keeps the rest of the exchange" do
      assert PipelineHook.clear_stop(nil) == nil
      assert PipelineHook.clear_stop(%{stop: %{status: :error}, key: 1}) == %{stop: nil, key: 1}
    end

    test "a nil fill is answered by the hook" do
      assert PipelineHook.open_fill([], %{}) == nil
      assert PipelineHook.feed_fill(nil, "bytes") == nil
      assert PipelineHook.fill_trailers(nil, []) == nil
      assert PipelineHook.fill_keeping?(nil) == false
      assert PipelineHook.finalize_fill(nil) == :ok
      assert PipelineHook.discard_fill(nil, "aborted") == :ok
    end
  end

  test "a pipeline goes by its id, a compiled payload by its pipeline_id" do
    assert PipelineHook.key(%{id: "a", pipeline_id: "b"}) == "a"
    assert PipelineHook.key(%{pipeline_id: "b"}) == "b"
  end

  test "a control header is told by its prefix, in any case" do
    assert TestHook.control_header_key?("alternera-test-id")
    assert TestHook.control_header_key?("ALTERNERA-TEST-ID")
    refute TestHook.control_header_key?("content-type")
    refute TestHook.control_header_key?(:atom)
  end
end
