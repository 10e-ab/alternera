defmodule AlterneraProxy.ObanRepo do
  @moduledoc """
  Dedicated repository for Oban background jobs.

  Using a separate repo keeps Oban's frequent queries (queue polling, job counts)
  out of the main application's database metrics and telemetry.
  """

  use Ecto.Repo,
    otp_app: :alternera_proxy,
    adapter: Ecto.Adapters.Postgres
end
