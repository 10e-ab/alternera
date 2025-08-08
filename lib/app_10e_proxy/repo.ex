defmodule App10eProxy.Repo do
  use Ecto.Repo,
    otp_app: :app_10e_proxy,
    adapter: Ecto.Adapters.Postgres
end
