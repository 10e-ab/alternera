defmodule Alternera.RaisingPipelineHook do
  @moduledoc """
  The pipelines as the doors reach them (`Pipelines.ProxyHook`), with an
  engine that raises for a request whose path holds `raise-inline` (the
  decision made without steps) or `raise-decision` (the decision itself).
  For a test that registers it with `Proxy.Interceptors.PipelineHook.register/1`.
  """

  use Boundary, top_level?: true, check: [in: false, out: false]

  alias Alternera.Pipelines.ProxyHook

  for {name, arity} <- ProxyHook.__info__(:functions),
      name not in [:decide, :decide_without_steps, :module_info] do
    args = Macro.generate_arguments(arity, __MODULE__)
    defdelegate unquote(name)(unquote_splicing(args)), to: ProxyHook
  end

  def decide(request, tenant_id, body?, opts) do
    raise_for(request, "raise-decision")
    ProxyHook.decide(request, tenant_id, body?, opts)
  end

  def decide_without_steps(request, tenant_id, body?, opts) do
    raise_for(request, "raise-inline")
    ProxyHook.decide_without_steps(request, tenant_id, body?, opts)
  end

  defp raise_for(request, word),
    do: if(to_string(request[:url]) =~ word, do: raise("the engine failed"))
end
