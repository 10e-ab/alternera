defmodule AlterneraProxy.Plugin.Test.Host do
  @moduledoc """
  A `AlterneraProxy.Plugin.Host` for a plugin's own project, where there is no
  proxy to ask. It is the SDK's default, so a plugin's tests need no setup; the
  proxy names its own host in its config, which replaces it.

  Tenant variables are a plain map of name to value in the template data's
  `:tenant_vars`. A plain reference resolves to its value and raises
  `AlterneraProxy.Plugin.UnresolvedVariableError` when the map does not hold it.
  A secret reference stays as it was written, which is what a step sees in the
  proxy too, and raises under `allow_secret?: false`. No method is allowed, the
  limits are the proxy's defaults, and an error's map is its own fields.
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
        [^part, "", name] -> value!(:plain, name, scope, opts)
        [^part, _secret, name] -> value!(:secret, name, scope, opts)
        _text -> literal.(part)
      end
    end)
  end

  @impl true
  def allowed_methods(_request), do: ""

  @impl true
  def in_memory_hold_max_bytes, do: 16_777_216

  @impl true
  def allowed_method_list(_request), do: []

  @impl true
  def tenant_var_value(:plain, name, scope, _opts) do
    case scope do
      %{^name => value} -> {:ok, value}
      _none -> {:error, "variable {{#{name}}} is not defined"}
    end
  end

  def tenant_var_value(:secret, name, _scope, opts) do
    if Keyword.get(opts, :allow_secret?, true),
      do: {:ok, "{{secret.#{name}}}"},
      else: {:error, "a secret reference ({{secret.#{name}}}) cannot be used here"}
  end

  @impl true
  def read_timeout_ms(_tenant_id), do: 60_000

  @impl true
  def script_cache_max_entries(_tenant_id), do: 256

  @impl true
  def error_map(%_{} = error), do: error |> Map.from_struct() |> error_map()
  def error_map(%{} = error), do: Map.new(error, fn {key, value} -> {to_string(key), value} end)

  defp value!(kind, name, scope, opts) do
    case tenant_var_value(kind, name, scope, opts) do
      {:ok, value} -> value
      {:error, message} -> raise UnresolvedVariableError, message: message
    end
  end
end
