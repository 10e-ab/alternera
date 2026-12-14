defmodule Alternera.Intakes.Checks.ViaApiKey do
  @moduledoc """
  `true` when the actor authenticated with an API key. An intake policy
  `forbid_if`s it before the session path that grants a tenant admin's
  membership, so a key is held to its own role (`Checks.ApiKeyRole`) and
  never acts with more than it carries.
  """

  use Ash.Policy.SimpleCheck

  alias Alternera.Checks.ActorRoles

  @impl true
  def describe(_opts), do: "actor authenticated with an API key"

  @impl true
  def match?(actor, _context, _opts), do: not is_nil(ActorRoles.api_key(actor))
end
