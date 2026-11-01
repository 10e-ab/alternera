defmodule AlterneraProxy.Plugin.Test.Host do
  @moduledoc """
  A `AlterneraProxy.Plugin.Host` for a plugin's own project, where there is no
  proxy to ask. It is the SDK's default, so a plugin's tests need no setup; the
  proxy names its own host in its config, which replaces it.

  Tenant variables are a plain map of name to value in the template data's
  `:tenant_vars`. A plain reference resolves to its value and raises
  `AlterneraProxy.Plugin.UnresolvedVariableError` when the map does not hold it.
  A secret reference stays as it was written, which is what a step sees in the
  proxy too, and raises under `allow_secret?: false`. No method is allowed, and
  the in-memory limit is the proxy's default.
  """

  @behaviour AlterneraProxy.Plugin.Host

  alias AlterneraProxy.Plugin.UnresolvedVariableError

  @ref ~r/\{\{(secret\.)?([A-Z0-9_]+)\}\}/

  @impl true
  def tenant_var_references?(text), do: Regex.match?(@ref, text)

  @impl true
  def resolve_tenant_vars!(text, scope, opts, literal) do
    @ref
    |> Regex.split(text, include_captures: true)
    |> Enum.map_join(fn part ->
      case Regex.run(@ref, part) do
        [^part, "", name] -> plain(name, scope)
        [^part, _secret, name] -> secret(part, name, opts)
        _text -> literal.(part)
      end
    end)
  end

  @impl true
  def allowed_methods(_request), do: ""

  @impl true
  def in_memory_hold_max_bytes, do: 16_777_216

  defp plain(name, scope) do
    case scope do
      %{^name => value} -> value
      _none -> raise UnresolvedVariableError, message: "variable {{#{name}}} is not defined"
    end
  end

  defp secret(reference, name, opts) do
    if Keyword.get(opts, :allow_secret?, true) do
      reference
    else
      raise UnresolvedVariableError,
        message: "a secret reference ({{secret.#{name}}}) cannot be used here"
    end
  end
end
