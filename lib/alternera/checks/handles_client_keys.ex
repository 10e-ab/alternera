defmodule Alternera.Checks.HandlesClientKeys do
  @moduledoc """
  Ash policy check: the actor handles the keys of the client a key belongs
  to (plan 072 phase 9). That is a person in People with the part
  `:handles_keys` in the client (`Landscape.ClientPart`), whose login is
  the actor and who has an enabled membership in the client's tenant (a
  guest's, with the role Guest, or any other).

  Used on `Accounts.ClientApiKey`. As a filter for reading and changing
  keys, so an actor sees and touches only the keys of the clients they
  handle; for making one, `HandlesClientKeys.Create` checks the
  changeset's client.

  The part must be in the key's own tenant: a part in one tenant never
  reaches a key of another, whatever client id the key names.

  The part lives in Landscape, which Accounts may not depend on, so the
  check reads its table in SQL rather than through its resource.
  """

  use Ash.Policy.FilterCheck

  @handles """
  EXISTS (SELECT 1 FROM client_parts cp
          JOIN people p ON p.id = cp.person_id AND p.tenant_id = cp.tenant_id
          JOIN user_tenant_memberships m ON m.user_id = p.user_id AND m.tenant_id = cp.tenant_id
          WHERE cp.client_id = ? AND cp.tenant_id = ? AND cp.part = 'handles_keys'
            AND p.user_id = ? AND m.disabled = false)
  """

  @doc """
  The SQL condition for a plain query: `$1` the client's id, `$2` the
  key's tenant, `$3` the user's id.
  """
  def sql do
    [first, second, third, rest] = String.split(@handles, "?", parts: 4)
    first <> "$1" <> second <> "$2" <> third <> "$3" <> rest
  end

  @impl true
  def describe(_opts), do: "actor handles the keys of the key's client"

  @impl true
  def filter(%{id: user_id}, _authorizer, _opts) when is_binary(user_id) do
    # The same text as @handles: Ash takes only a literal here.
    expr(
      fragment(
        """
        EXISTS (SELECT 1 FROM client_parts cp
                JOIN people p ON p.id = cp.person_id AND p.tenant_id = cp.tenant_id
                JOIN user_tenant_memberships m ON m.user_id = p.user_id AND m.tenant_id = cp.tenant_id
                WHERE cp.client_id = ? AND cp.tenant_id = ? AND cp.part = 'handles_keys'
                  AND p.user_id = ? AND m.disabled = false)
        """,
        client_id,
        tenant_id,
        type(^user_id, :uuid)
      )
    )
  end

  def filter(_actor, _authorizer, _opts), do: expr(false)
end
