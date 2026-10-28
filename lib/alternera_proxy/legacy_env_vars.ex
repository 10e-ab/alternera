defmodule AlterneraProxy.LegacyEnvVars do
  @moduledoc """
  The boot-time warning for environment variables still set under the name
  they had before the product was renamed (`docs/RENAME_TO_ALTERNERA.md`).

  `config/runtime.exs` reads an unset `ALTERNERA_PROXY_X` from its old name
  and lists every old name it finds in the environment in
  `:legacy_env_vars`. `AlterneraProxy.Application` passes that list to
  `warn/1` once at boot, after the log files are open: a release's config
  provider runs before logging is configured and before this module is
  loadable. The fallback and this module go together in a later release.
  """

  require Logger

  # rename:keep (the old prefix, which the rename script must not rewrite)
  @legacy_prefix "REACTIVE_PROXY_"
  @prefix "ALTERNERA_PROXY_"

  @doc """
  Logs one deprecation warning per old variable name in `names`, naming the
  variable that replaces it.
  """
  @spec warn([String.t()]) :: :ok
  def warn(names) do
    Enum.each(names, fn name ->
      Logger.warning(
        "Environment variable #{name} is deprecated: set #{replacement(name)} instead. " <>
          "The old name is read only while the new one is unset, and a later release stops reading it."
      )
    end)
  end

  @doc """
  The current name of an old variable name: `#{@legacy_prefix}PORT` becomes
  `#{@prefix}PORT`.
  """
  @spec replacement(String.t()) :: String.t()
  def replacement(name), do: String.replace_prefix(name, @legacy_prefix, @prefix)
end
