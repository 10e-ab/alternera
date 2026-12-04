defmodule Alternera.Resource.Checks.Available do
  @moduledoc """
  Whether the host serves resources now
  (`c:Alternera.Resource.Host.available?/0`). Every resource's policies
  forbid create, read, update and generic actions while it does not;
  destroy is not refused, so records can always be removed. What makes the
  host answer `false` is the host's business, not the package's.
  """

  use Ash.Policy.SimpleCheck

  alias Alternera.Resource.Host

  @impl Ash.Policy.Check
  def describe(_opts), do: "the host serves resources"

  @impl Ash.Policy.SimpleCheck
  def match?(_actor, _context, _opts), do: Host.impl().available?()
end
