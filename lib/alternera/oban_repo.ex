defmodule Alternera.ObanRepo do
  @moduledoc """
  Dedicated repository for Oban background jobs.

  Using a separate repo keeps Oban's frequent queries (queue polling, job counts)
  out of the main application's database metrics and telemetry.
  """

  use Ecto.Repo,
    otp_app: :alternera,
    adapter: Ecto.Adapters.Postgres

  @wait {__MODULE__, :wait_for_connection}

  @doc """
  Whether a query waits for a connection when none is free. Turned off only when
  the node stops without its database (`Application.WithoutDatabase.stopping/0`),
  and not for the length of an outage as for `Alternera.Repo`: a queue whose
  question has failed five times is started again, and one that fails at once
  would be so every few seconds, which its supervisor does not put up with.
  """
  @spec wait_for_connection(boolean()) :: :ok
  def wait_for_connection(wait?) when is_boolean(wait?), do: :persistent_term.put(@wait, wait?)

  @impl true
  def default_options(_operation),
    do: if(:persistent_term.get(@wait, true), do: [], else: [queue: false])
end
