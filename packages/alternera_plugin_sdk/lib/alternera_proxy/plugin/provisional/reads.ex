defmodule AlterneraProxy.Plugin.Provisional.Reads do
  @moduledoc """
  Provisional: added for Script, and a change to it needs a changelog line but
  no new major (`docs/USER_PLUGINS_DESIGN.md`). The namespace has nothing to do
  with the context's `:provisional?` key.

  What a plugin may read from the proxy beyond templates. Each read goes through
  `AlterneraProxy.Plugin.Host`.
  """

  alias AlterneraProxy.Plugin.Host

  @doc "The methods the tenant's pipelines allow for `request`, as a list."
  @spec allowed_methods(map() | nil) :: [String.t()]
  def allowed_methods(request), do: Host.impl().allowed_method_list(request)

  @doc """
  The tenant variable `name` in `scope`, as a reference of `kind` reads it. A
  secret reads as the reference, never its value.
  """
  @spec tenant_var(:plain | :secret, String.t(), map() | nil, keyword()) ::
          {:ok, String.t()} | {:error, String.t()}
  def tenant_var(kind, name, scope, opts \\ []),
    do: Host.impl().tenant_var_value(kind, name, scope, opts)

  @doc "How long a call may read an upstream's response, for `tenant_id` or by default for `nil`."
  @spec read_timeout_ms(String.t() | nil) :: pos_integer()
  def read_timeout_ms(tenant_id), do: Host.impl().read_timeout_ms(tenant_id)

  @doc "How many compiled scripts `tenant_id` may keep, or by default for `nil`."
  @spec script_cache_max_entries(String.t() | nil) :: pos_integer()
  def script_cache_max_entries(tenant_id), do: Host.impl().script_cache_max_entries(tenant_id)

  @doc "The error a catch or On error handles (the context's), as a map with string keys."
  @spec error_map(term()) :: %{String.t() => term()}
  def error_map(error), do: Host.impl().error_map(error)
end
