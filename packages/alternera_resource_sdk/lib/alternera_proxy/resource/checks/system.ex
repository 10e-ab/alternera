defmodule AlterneraProxy.Resource.Checks.System do
  @moduledoc """
  The bypass every resource's policies start with: the system actor and a
  super admin, as the host decides (`c:AlterneraProxy.Resource.Host.system_actor?/1`).
  """

  use Ash.Policy.SimpleCheck

  alias AlterneraProxy.Resource.Host

  @impl Ash.Policy.Check
  def describe(_opts), do: "actor is the system or a super admin"

  @impl Ash.Policy.SimpleCheck
  def match?(nil, _context, _opts), do: false
  def match?(actor, _context, _opts), do: Host.impl().system_actor?(actor)
end
