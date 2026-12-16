defmodule Alternera.Proxy.ClientLimits.Supervisor do
  @moduledoc """
  The processes behind `Proxy.ClientLimits`: the rate table's owner, the
  refusal counts' owner (after its `:pg` scope), the usage plans' copy and
  the quota flusher; and `Proxy.ClientUse`'s tables and their flusher,
  which count every client whether or not it is on a plan. Each owns its
  table, so a restart starts that table
  empty: a rate back at a full burst, no refusals counted, plans reloaded,
  quotas counted from the database again after the next flush.
  """

  use Supervisor

  alias Alternera.Proxy.ClientLimits.Refusals

  @doc false
  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl Supervisor
  def init(_opts) do
    Supervisor.init(
      [
        Alternera.Proxy.ClientLimits.Rate,
        Refusals.pg_child_spec(),
        Refusals,
        Alternera.Proxy.ClientLimits.Plans,
        Alternera.Proxy.ClientLimits.Flusher,
        Alternera.Proxy.ClientUse.Flusher
      ],
      strategy: :one_for_one
    )
  end
end
