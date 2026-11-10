defmodule AlterneraProxy.Plugin.Provisional.Identity do
  @moduledoc """
  Provisional: added for Assert caller, and a change to it needs a changelog
  line but no new major (`docs/USER_PLUGINS_DESIGN.md`).

  The exchange's signed-in caller, as the application knows it, through
  `AlterneraProxy.Plugin.Host`:

    * `caller/3` answers the claims of an assertion naming the caller for
      `audience`, valid `lifetime_seconds` (string keys; `"sub"` is the
      caller), or `:anonymous` when no one signed in. The host reads the
      exchange's sign-in from the context;
    * `sign/2` signs those claims with the tenant's key: `{:ok, token}`, a
      JWT an upstream checks against the tenant's published key set, or
      `{:error, message}`.

  A preview signs nothing: the plugin reads `context.dry_run?` and writes
  what the header would hold instead.
  """

  alias AlterneraProxy.Plugin.Host

  @doc "The assertion's claims for the exchange's caller, or `:anonymous`."
  @spec caller(map(), String.t(), pos_integer()) :: {:ok, map()} | :anonymous
  def caller(context, audience, lifetime_seconds)
      when is_binary(audience) and is_integer(lifetime_seconds) and lifetime_seconds > 0,
      do: Host.impl().caller_claims(context, audience, lifetime_seconds)

  @doc "Signs `claims` with the tenant's key."
  @spec sign(map(), map()) :: {:ok, String.t()} | {:error, String.t()}
  def sign(context, claims) when is_map(claims), do: Host.impl().sign_caller(context, claims)
end
