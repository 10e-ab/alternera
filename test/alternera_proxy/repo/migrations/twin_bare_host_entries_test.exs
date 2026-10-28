defmodule AlterneraProxy.Repo.Migrations.TwinBareHostEntriesTest do
  @moduledoc """
  The migration that keeps the meaning of the tenant host lists when a
  bare entry stops matching the hosts below it
  (`priv/repo/migrations/20261009140000_twin_bare_host_entries.exs`):
  `up` normalises each entry and puts the `*.` twin beside every bare one,
  `down` removes the twins whose bare entry is there.

  The lists are written with raw SQL, as the migration found them: the
  tenant validation would refuse some of these entries today.
  """
  # async: false — the statements update every row of `tenants`.
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.ExportImport.Format
  alias AlterneraProxy.Repo

  Code.require_file("priv/repo/migrations/20261009140000_twin_bare_host_entries.exs")
  @migration AlterneraProxy.Repo.Migrations.TwinBareHostEntries

  defp run(direction), do: Enum.each(@migration.statements(direction), &Repo.query!/1)

  defp store(tenant_id, lists) do
    Repo.query!(
      """
      UPDATE tenants
         SET ignored_hosts = $1, recorded_hosts = $2,
             save_large_payload_to_file_domains = $3, ssl_skip_verification_hostnames = $4
       WHERE id = $5
      """,
      [
        lists.ignored,
        lists.recorded,
        lists.large,
        lists[:skip] || [],
        Ecto.UUID.dump!(tenant_id)
      ]
    )
  end

  defp lists(tenant_id) do
    %{rows: [[ignored, recorded, large, skip]]} =
      Repo.query!(
        """
        SELECT ignored_hosts, recorded_hosts, save_large_payload_to_file_domains,
               ssl_skip_verification_hostnames
          FROM tenants WHERE id = $1
        """,
        [Ecto.UUID.dump!(tenant_id)]
      )

    %{ignored: ignored, recorded: recorded, large: large, skip: skip}
  end

  test "up twins bare entries in the three lists, down removes only the twins" do
    tenant = create_tenant()

    store(tenant.id, %{
      ignored: ["ms.com", "*.old.com", "API.MS.COM."],
      recorded: ["a.b"],
      large: ["x.y"],
      skip: ["*.skip.example.com", "plain.example.com"]
    })

    run(:up)

    assert lists(tenant.id) == %{
             ignored: ["ms.com", "*.ms.com", "*.old.com", "api.ms.com", "*.api.ms.com"],
             recorded: ["a.b", "*.a.b"],
             large: ["x.y", "*.x.y"],
             # Not rewritten: its wildcards widen instead (logged).
             skip: ["*.skip.example.com", "plain.example.com"]
           }

    # Running it again changes nothing: every twin is there.
    run(:up)

    assert lists(tenant.id).ignored ==
             ["ms.com", "*.ms.com", "*.old.com", "api.ms.com", "*.api.ms.com"]

    run(:down)

    assert lists(tenant.id) == %{
             # `*.old.com` stays: its bare `old.com` is not in the list.
             ignored: ["ms.com", "*.old.com", "api.ms.com"],
             recorded: ["a.b"],
             large: ["x.y"],
             skip: ["*.skip.example.com", "plain.example.com"]
           }
  end

  test "up twins a single label, and leaves wildcards, IP literals and ported entries alone" do
    tenant = create_tenant()

    store(tenant.id, %{
      ignored: [
        "localhost",
        "localhost:9999",
        "api-*.ms.com",
        "10.0.0.1",
        "10.0.0.1:8443",
        "[::1]",
        "::1",
        " ",
        "Dup.com",
        "dup.com"
      ],
      recorded: [],
      large: ["ms.com:8443"]
    })

    run(:up)

    assert %{
             ignored: [
               "localhost",
               "*.localhost",
               # A port: the old matcher never matched it, a twin would widen it.
               "localhost:9999",
               "api-*.ms.com",
               "10.0.0.1",
               "10.0.0.1:8443",
               "[::1]",
               "::1",
               "dup.com",
               "*.dup.com"
             ],
             recorded: [],
             large: ["ms.com:8443"]
           } = lists(tenant.id)
  end

  test "up keeps a ^ entry exactly as written and gives it no twin" do
    tenant = create_tenant()
    regex = "^Api\\D+\\.example\\.com\\.$"
    store(tenant.id, %{ignored: [regex, "  ^Foo$ ", "MS.com"], recorded: [], large: [], skip: []})

    run(:up)

    # Surrounding blanks are trimmed off a regex entry; it still gets no twin.
    assert lists(tenant.id).ignored == [regex, "^Foo$", "ms.com", "*.ms.com"]
  end

  test "up applies the rule Format v4 applies to an imported document" do
    tenant = create_tenant()

    entries = [
      "MS.com.",
      "*.old.com",
      "localhost",
      "localhost:9999",
      "10.0.0.1",
      "x.y:8443",
      "x.y"
    ]

    store(tenant.id, %{ignored: entries, recorded: [], large: []})

    run(:up)

    assert lists(tenant.id).ignored == Format.twin_host_list(entries)
  end

  test "the widened-wildcards query names each tenant's *. skip entries" do
    tenant = create_tenant()

    store(tenant.id, %{
      ignored: [],
      recorded: [],
      large: [],
      skip: ["*.internal.example", "exact.example"]
    })

    %{rows: rows} = Repo.query!(@migration.widened_wildcards_query())

    assert [tenant.id, "ssl_skip_verification_hostnames", ["*.internal.example"]] in rows
  end
end
