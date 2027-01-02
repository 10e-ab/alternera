defmodule Alternera.Proxy.NodeSnapshot.Expiring do
  @moduledoc """
  The certificates that end soon, for a time when none can be renewed: the
  database is where a new one would be stored. Their names and dates are kept
  with the other rows a node holds (`Alternera.KeptReads`), so they are known
  without the database and after a start without it.

  They are the ones `Workers.CertificateExpiryChecker` notifies of while the
  database is there.
  """

  require Logger

  alias Alternera.KeptReads
  alias Alternera.Proxy.SecureIngress
  alias Alternera.Repo

  @scope {:certificate_dates}
  @days 14
  @ended_days 30

  @dates """
  SELECT 'tenant_cert', c.name, t.name, c.valid_until
    FROM tenant_certificates c JOIN tenants t ON t.id = c.tenant_id WHERE c.active
  UNION ALL
  SELECT 'upstream_ca_cert', c.name, t.name, c.valid_until
    FROM upstream_ca_certificates c JOIN tenants t ON t.id = c.tenant_id
  UNION ALL
  SELECT 'upstream_client_cert', c.name, t.name, c.valid_until
    FROM upstream_client_certificates c JOIN tenants t ON t.id = c.tenant_id WHERE c.active
  UNION ALL
  SELECT 'proxy_client_cert', c.name, t.name, c.valid_until
    FROM proxy_client_certificates c JOIN tenants t ON t.id = c.tenant_id WHERE c.active
  UNION ALL
  SELECT 'server_cert', c.name, t.name, c.not_after
    FROM server_certificates c JOIN tenants t ON t.id = c.tenant_id
  UNION ALL
  SELECT 'endpoint_cert', array_to_string(c.hostnames, ', '), NULL, c.valid_until
    FROM endpoint_certificates c WHERE c.active
  """

  @type certificate :: %{
          kind: String.t(),
          name: String.t(),
          tenant: String.t() | nil,
          ends_at: DateTime.t()
        }

  @doc "How many days ahead `soon/1` looks."
  @spec days() :: pos_integer()
  def days, do: @days

  @doc "How many days ago one that `soon/1` still names may have ended."
  @spec ended_days() :: pos_integer()
  def ended_days, do: @ended_days

  @doc "Has the dates read and kept. For `SignInCopy.Loader`, with what else a node keeps."
  @spec keep() :: :ok
  def keep do
    _read = dates()
    :ok
  end

  @doc """
  Those that end within 14 days of `now`, or ended in the 30 before it, the first
  to end first. One that ended long ago is no matter of this outage, and would
  take the place of those that are.
  """
  @spec soon(DateTime.t()) :: [certificate()]
  def soon(now \\ DateTime.utc_now()) do
    from = DateTime.add(now, -@ended_days, :day)
    to = DateTime.add(now, @days, :day)

    (dates() ++ configured())
    |> Enum.filter(
      &(DateTime.compare(&1.ends_at, from) != :lt and DateTime.compare(&1.ends_at, to) != :gt)
    )
    |> Enum.sort_by(& &1.ends_at, DateTime)
  end

  # The installation's own is the one in the operator's files when they are set,
  # and then the stored one is not served.
  defp dates do
    case KeptReads.read(@scope, fn -> Repo.read_sql(@dates, []) end) do
      {:ok, %{rows: rows}} ->
        for [kind, name, tenant, ends_at] when ends_at != nil <- rows,
            kind != "endpoint_cert" or SecureIngress.configured_cert_paths() == nil,
            do: %{kind: kind, name: name || "", tenant: tenant, ends_at: utc(ends_at)}

      {:error, error} ->
        Logger.error("[NodeSnapshot] when certificates end could not be read: #{inspect(error)}")
        []
    end
  end

  defp configured do
    with %{certfile: file} <- SecureIngress.configured_cert_paths(),
         {:ok, ends_at} <- SecureIngress.certificate_expiry(file) do
      [%{kind: "endpoint_cert", name: file, tenant: nil, ends_at: ends_at}]
    else
      nil ->
        []

      {:error, reason} ->
        Logger.error("[NodeSnapshot] the endpoint certificate has no end: #{inspect(reason)}")
        []
    end
  end

  defp utc(%NaiveDateTime{} = at), do: DateTime.from_naive!(at, "Etc/UTC")
  defp utc(%DateTime{} = at), do: at
end
