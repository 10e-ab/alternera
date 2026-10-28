defmodule AlterneraProxy.Checks.ApiKeyInsufficientRole do
  @moduledoc """
  Ash policy check that returns `true` (forbid) when an actor authenticated
  with an API key does NOT qualify for one of `:roles`. Use with `forbid_if`
  to block API-key actors below the bar while still letting
  session-authenticated actors (no key in metadata) through to whatever
  check follows.

  Qualification mirrors `AlterneraProxy.Checks.ApiKeyRole` exactly (the two
  are meant to be read together — one as a positive gate, this one as a
  floor ahead of a session actor's own policy clause): with a resolvable
  tenant, the actor's EFFECTIVE role there
  (`AlterneraProxy.Accounts.EffectiveRole`); with none, the key's own stored
  role (a `:super_admin` key still needs the licensed bypass).

  A session actor (no key) is never forbidden here — unchanged from before.
  This check's whole point is to add a role FLOOR on top of whatever a
  session actor's OWN policy clause already allows (typically
  `relates_to_actor_via(...)`, which does not itself look at role); folding
  effective-role judgment into this branch would newly forbid a session
  actor whose membership role doesn't meet the bar even where the resource's
  session-actor policy has never required one, changing session behaviour
  this fix must leave alone.
  """

  use Ash.Policy.SimpleCheck

  alias AlterneraProxy.Checks.ActorRoles
  alias AlterneraProxy.Checks.ApiKeyRole

  @impl Ash.Policy.Check
  def describe(opts) do
    roles = List.wrap(opts[:roles])
    "actor has API key with effective role not in #{inspect(roles)}"
  end

  @impl Ash.Policy.SimpleCheck
  def match?(nil, _context, _opts), do: false

  def match?(actor, context, opts) do
    case ActorRoles.api_key(actor) do
      # No API key (session user) — don't forbid.
      nil -> false
      _key -> not ApiKeyRole.match?(actor, context, opts)
    end
  end
end
