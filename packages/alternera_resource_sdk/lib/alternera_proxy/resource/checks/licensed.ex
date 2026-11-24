defmodule AlterneraProxy.Resource.Checks.Licensed do
  @moduledoc """
  Whether the installation's licence includes resources
  (`c:AlterneraProxy.Resource.Host.licensed?/0`). Every resource's policies
  forbid create, read, update and generic actions without it; destroy is not
  gated, as for the proxy's other gated resources, so records can always be
  removed.
  """

  use Ash.Policy.SimpleCheck

  alias AlterneraProxy.Resource.Host

  @impl Ash.Policy.Check
  def describe(_opts), do: "the licence includes resources"

  @impl Ash.Policy.SimpleCheck
  def match?(_actor, _context, _opts), do: Host.impl().licensed?()
end
