defmodule Alternera.Testing.Changes.AnnounceSimulatorHosts do
  @moduledoc """
  Tells every node that a tenant's allowed hosts changed, once the change is
  committed, so a run that is going stops calling a host that was taken away.
  """

  use Ash.Resource.Change

  alias Alternera.Testing.Simulator.Hosts

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_transaction(changeset, fn
      _changeset, {:ok, record} = result ->
        Hosts.announce(record.tenant_id)
        result

      _changeset, result ->
        result
    end)
  end
end
