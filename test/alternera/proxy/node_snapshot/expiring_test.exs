defmodule Alternera.Proxy.NodeSnapshot.ExpiringTest do
  @moduledoc "Which certificates are told of in an outage, and that they are known without the database."
  # async: false — what a node keeps, and whether the database is away, are the node's.
  use Alternera.DataCase, async: false

  import Alternera.ReverseProxyTestHelpers, only: [create_server_certificate!: 2]
  import Alternera.TestHelpers
  import Ecto.Query

  alias Alternera.KeptReads
  alias Alternera.Proxy.DatabaseHealth.OutageMail
  alias Alternera.Proxy.DatabaseHealth.OutageMail.Rules
  alias Alternera.Proxy.NodeSnapshot.Expiring
  alias Alternera.Repo

  @now ~U[2027-03-01 12:00:00Z]

  setup do
    KeptReads.keep(true)

    on_exit(fn ->
      Repo.wait_for_connection(true)
      KeptReads.keep(false)
    end)

    %{tenant: create_tenant()}
  end

  defp certificate(tenant, name, days) do
    {certificate, _files} = create_server_certificate!(tenant, name: name)
    id = Ecto.UUID.dump!(certificate.id)
    ends_at = DateTime.add(@now, days, :day)

    Repo.update_all(from(c in "server_certificates", where: c.id == ^id),
      set: [not_after: ends_at]
    )
  end

  defp soon(tenant), do: for(c <- Expiring.soon(@now), c.tenant == tenant.name, do: c.name)

  test "those that end within 14 days or ended in the last 30, the first to end first", %{
    tenant: tenant
  } do
    for {name, days} <- [
          {"in 13", 13},
          {"in 15", 15},
          {"ended", -2},
          {"in 3", 3},
          {"long ago", -31}
        ],
        do: certificate(tenant, name, days)

    assert soon(tenant) == ["ended", "in 3", "in 13"]
  end

  test "they are known without the database", %{tenant: tenant} do
    certificate(tenant, "in 3", 3)
    :ok = Expiring.keep()
    Repo.wait_for_connection(false)
    Repo.update_all("server_certificates", set: [not_after: DateTime.add(@now, 100, :day)])
    assert soon(tenant) == ["in 3"]
  end

  test "a mail of an outage names the first ten, and says how many more" do
    ending =
      for n <- 1..12,
          do: %{kind: "server_cert", name: "cert #{n}", tenant: "Acme", ends_at: @now}

    mail = %{kind: :offline, held_back: 0, away_since: @now}
    {_subject, text} = OutageMail.written(mail, Rules.new(@now), [], ending)
    assert text =~ "No certificate can be renewed until the database is back."
    assert text =~ "- cert 10 (Acme): 2027-03-01 12:00 UTC\n- and 2 more"
    refute text =~ "cert 11"

    {_subject, text} = OutageMail.written(mail, Rules.new(@now), [])
    refute text =~ "certificate"
  end
end
