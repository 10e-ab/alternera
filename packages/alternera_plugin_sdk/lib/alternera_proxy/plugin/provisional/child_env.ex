defmodule AlterneraProxy.Plugin.Provisional.ChildEnv do
  @moduledoc """
  The environment a plugin gives an OS process it starts.

  A port's child inherits the node's whole environment unless told
  otherwise, and the node's environment holds what the proxy itself runs
  on: the vault key, the database URL, the session secret, the release
  cookie. A host process runs code the proxy did not write (an operator's
  command, a JVM running routes, a WASM runtime running tenants' modules),
  and each has `/proc/self/environ`; a guard around that code that failed
  would hand over the installation, not the one tenant.

  Two answers, both in the shape `Port.open/2`'s `:env` takes (a name with
  `false` is unset in the child):

    * `without_proxy_secrets/1` unsets the proxy's own secrets and leaves
      everything else, for a process an operator configured and whose other
      variables (`JAVA_HOME`, a driver's own settings) are theirs to rely on;
    * `only/2` unsets everything outside an allowlist, for a process that
      needs nothing from the environment.
  """

  # The variables `config/runtime.exs` reads a secret from, the release
  # cookie, and anything a deployment names the same way.
  @proxy_secrets ~w(
    SECRET_KEY_BASE CLOAK_KEY RETIRED_CLOAK_KEY DATABASE_URL RESOURCE_DATABASE_URL
    DB_PASSWORD LIVE_VIEW_SIGNING_SALT TOKEN_SIGNING_SECRET HEALTH_CHECK_TOKEN
    MAILGUN_API_KEY RELEASE_COOKIE
  )
  @proxy_secret_prefixes ["ASSISTANT_"]

  @type port_env :: [{charlist(), charlist() | false}]

  @doc "Unsets the proxy's own secrets in the child; every other variable is inherited."
  @spec without_proxy_secrets(%{String.t() => String.t()}) :: port_env()
  def without_proxy_secrets(inherited \\ System.get_env()) do
    for {name, _value} <- inherited, proxy_secret?(name), do: {String.to_charlist(name), false}
  end

  @doc "Unsets every inherited variable whose name is not in `allowed`."
  @spec only([String.t()], %{String.t() => String.t()}) :: port_env()
  def only(allowed, inherited \\ System.get_env()) do
    for {name, _value} <- inherited, name not in allowed, do: {String.to_charlist(name), false}
  end

  defp proxy_secret?(name) do
    name in @proxy_secrets or Enum.any?(@proxy_secret_prefixes, &String.starts_with?(name, &1))
  end
end
