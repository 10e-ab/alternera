defmodule AlterneraProxy.Proxy.CallerLimits.Supervisor do
  @moduledoc """
  The processes behind `Proxy.CallerLimits`: the rate table's owner, the
  refusal counts' owner (after its `:pg` scope), the usage plans' copy and
  the quota flusher. Each owns its table, so a restart starts that table
  empty: a rate back at a full burst, no refusals counted, plans reloaded,
  quotas counted from the database again after the next flush.
  """

  use Supervisor

  alias AlterneraProxy.Proxy.CallerLimits.Refusals

  @doc false
  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl Supervisor
  def init(_opts) do
    Supervisor.init(
      [
        AlterneraProxy.Proxy.CallerLimits.Rate,
        Refusals.pg_child_spec(),
        Refusals,
        AlterneraProxy.Proxy.CallerLimits.Plans,
        AlterneraProxy.Proxy.CallerLimits.Flusher
      ],
      strategy: :one_for_one
    )
  end
end
