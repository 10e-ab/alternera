defmodule ReactiveProxy.Checks.ApiKeyInsufficientRole do
  @moduledoc """
  Policy check that returns true when an actor carries an API key whose role
  is NOT in the provided list. Use with `forbid_if` to block API-key actors
  that lack the required role while still allowing session-authenticated actors
  (no API key in metadata) through to subsequent policy checks.
  """

  use Ash.Policy.SimpleCheck

  alias ReactiveProxy.Accounts.ApiKey

  @impl Ash.Policy.Check
  def describe(opts) do
    roles = List.wrap(opts[:roles])
    "actor has API key with role not in #{inspect(roles)}"
  end

  @impl Ash.Policy.SimpleCheck
  def match?(nil, _context, _opts), do: false

  def match?(actor, _context, opts) do
    allowed_roles = List.wrap(opts[:roles])
    api_key = ApiKey.from_actor(actor)

    case api_key do
      # No API key (session user) — don't forbid
      nil -> false
      # Super admin always passes
      %{role: :super_admin} -> false
      # API key with an insufficient role — forbid
      %{role: role} -> role not in allowed_roles
    end
  end
end
