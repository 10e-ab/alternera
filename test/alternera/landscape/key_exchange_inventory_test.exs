defmodule Alternera.Landscape.KeyExchangeInventoryTest do
  @moduledoc """
  The crypto inventory: connections counted by key exchange per direction
  and host, grouped under the systems that claim the hosts, the totals,
  the clients that offered no post-quantum group, and the export.
  """

  use Alternera.DataCase, async: true

  import Alternera.TestHelpers
  import Alternera.ListFixtures

  alias Alternera.Landscape.KeyExchangeInventory, as: Inventory
  alias Alternera.Landscape.Systems

  @pq "X25519MLKEM768"

  setup do
    tenant = create_tenant()
    admin = create_user(%{current_tenant_id: tenant.id})
    from = DateTime.add(DateTime.utc_now(), -7 * 86_400, :second)
    %{tenant: tenant, admin: admin, from: from}
  end

  defp read!(ctx) do
    {:ok, rows} = Inventory.read(ctx.tenant.id, ctx.from, DateTime.utc_now())
    rows
  end

  defp outbound(ctx, host, tls, key_exchange),
    do:
      create_outbound_connection(ctx.tenant, %{
        host: host,
        tls_version: tls,
        key_exchange: key_exchange
      })

  test "counts each host's connections by key exchange, TLS only", ctx do
    outbound(ctx, "api.erp.example", "TLSv1.3", @pq)
    outbound(ctx, "api.erp.example", "TLSv1.3", "x25519")
    outbound(ctx, "api.erp.example", "TLSv1.2", nil)
    outbound(ctx, "api.erp.example", "TLSv1.3", nil)
    outbound(ctx, "plain.example", nil, nil)

    create_inbound_connection(ctx.tenant, %{
      target_host: "shop.example",
      tls_version: "TLS 1.3",
      key_exchange: "secp256r1"
    })

    rows = read!(ctx)

    assert Enum.map(rows, &{&1.direction, &1.host}) ==
             [{:inbound, "shop.example"}, {:upstream, "api.erp.example"}]

    [shop, erp] = rows

    assert %{post_quantum: 1, classical: 1, tls12: 1, unrecorded: 1, ports: [443]} = erp
    assert erp.groups == [@pq, "x25519"]
    assert %DateTime{} = erp.last_classical_at
    assert Inventory.kind(erp) == :mixed
    assert Inventory.best_group(erp) == @pq

    assert Inventory.kind(shop) == :classical
  end

  test "a host spelled in two cases is one row, and matches its system", ctx do
    {:ok, erp} =
      Systems.create(ctx.tenant.id, ctx.admin, %{key: "erp", name: "ERP"}, [
        %{host_pattern: "api.erp.example"}
      ])

    outbound(ctx, "API.Erp.example", "TLSv1.3", @pq)
    outbound(ctx, "api.erp.example", "TLSv1.3", @pq)

    rows = read!(ctx)
    assert [%{host: "api.erp.example", post_quantum: 2}] = rows

    assert [%{system: %{name: "ERP"}, post_quantum: 2}] =
             Inventory.entries(rows, Systems.matcher_of([erp]), %{erp.id => "ERP"})
  end

  test "an inbound connection that named no host is left out", ctx do
    create_inbound_connection(ctx.tenant, %{
      # The fixture writes no SNI.
      target_host: nil,
      tls_version: "TLS 1.3",
      key_exchange: "x25519"
    })

    assert read!(ctx) == []
  end

  test "a passthrough tunnel counts upstream, by the host it reached", ctx do
    create_inbound_connection(ctx.tenant, %{
      connection_type: "passthrough",
      target_host: "bank.example",
      tls_version: "TLS 1.3",
      key_exchange: @pq
    })

    assert [%{direction: :upstream, host: "bank.example", post_quantum: 1}] = read!(ctx)
  end

  test "groups a system's hosts into one entry per direction, weakest first", ctx do
    {:ok, erp} =
      Systems.create(ctx.tenant.id, ctx.admin, %{key: "erp", name: "ERP"}, [
        %{host_pattern: "*.erp.example"}
      ])

    outbound(ctx, "api.erp.example", "TLSv1.3", @pq)
    outbound(ctx, "files.erp.example", "TLSv1.3", @pq)
    outbound(ctx, "old.example", "TLSv1.2", nil)

    entries = Inventory.entries(read!(ctx), Systems.matcher_of([erp]), %{erp.id => "ERP"})

    assert [
             %{kind: :tls12, system: nil, hosts: [%{host: "old.example"}]},
             %{kind: :post_quantum, system: %{name: "ERP"}, post_quantum: 2, hosts: hosts}
           ] = entries

    assert Enum.map(hosts, & &1.host) |> Enum.sort() == ["api.erp.example", "files.erp.example"]
  end

  test "sums one system's hosts over both directions for its own page", ctx do
    {:ok, erp} =
      Systems.create(ctx.tenant.id, ctx.admin, %{key: "erp", name: "ERP"}, [
        %{host_pattern: "*.erp.example"}
      ])

    outbound(ctx, "api.erp.example", "TLSv1.3", @pq)
    outbound(ctx, "files.erp.example", "TLSv1.3", "x25519")
    outbound(ctx, "old.erp.example", "TLSv1.2", nil)
    outbound(ctx, "other.example", "TLSv1.2", nil)

    create_inbound_connection(ctx.tenant, %{
      target_host: "api.erp.example",
      tls_version: "TLS 1.3",
      key_exchange: "x25519"
    })

    rows = read!(ctx)
    matcher = Systems.matcher_of([erp])

    assert %{
             kind: :mixed,
             connections: 4,
             hosts: 3,
             known_hosts: 3,
             classical_hosts: 3,
             tls12_hosts: 1
           } = Inventory.for_system(rows, matcher, erp.id)

    assert Inventory.for_system(rows, matcher, Ecto.UUID.generate()) == nil
    assert Inventory.for_system(rows, nil, erp.id) == nil
  end

  test "totals count the upstream hosts that were not post-quantum", ctx do
    outbound(ctx, "a.example", "TLSv1.3", @pq)
    outbound(ctx, "b.example", "TLSv1.3", "x25519")
    outbound(ctx, "c.example", "TLSv1.2", nil)
    outbound(ctx, "d.example", "TLSv1.3", nil)

    assert %{
             upstream_hosts: 4,
             upstream_classical: 2,
             upstream_tls12: 1,
             post_quantum: 1,
             classical: 1,
             tls12: 1,
             unrecorded: 1
           } = Inventory.totals(read!(ctx))
  end

  test "counts the clients whose hello offered no post-quantum group", ctx do
    client = fn ip, offered ->
      create_inbound_connection(ctx.tenant, %{
        client_ip: ip,
        tls_version: "TLS 1.3",
        client_offered_post_quantum: offered
      })
    end

    client.("10.0.0.1", false)
    client.("10.0.0.1", false)
    client.("10.0.0.2", false)
    client.("10.0.0.2", true)
    client.("10.0.0.3", nil)

    assert {:ok, %{classical_only: 1, known: 2}} =
             Inventory.clients(ctx.tenant.id, ctx.from, DateTime.utc_now())
  end

  test "exports one line per host as CSV and JSON", ctx do
    outbound(ctx, "api.erp.example", "TLSv1.3", "x25519")
    entries = Inventory.entries(read!(ctx), Systems.matcher_of([]), %{})

    [header, line] = entries |> Inventory.export(:csv) |> String.split("\r\n", trim: true)
    assert header =~ "system,host,ports,direction,key_exchange"
    assert line =~ ",api.erp.example,443,upstream,classical,0,1,0,0,x25519,TLSv1.3,"

    assert [%{"host" => "api.erp.example", "key_exchange" => "classical", "system" => nil}] =
             entries |> Inventory.export(:json) |> Jason.decode!()
  end

  describe "with_policy" do
    defp settings(overrides) do
      Map.merge(
        %{
          key_exchange_upstream: :require,
          key_exchange_upstream_report_only: true,
          key_exchange_client: :prefer,
          key_exchange_client_report_only: true,
          key_exchange_exceptions: [
            %{
              "pattern" => "*.legacy.example",
              "direction" => "upstream",
              "setting" => "allow_classical",
              "reason" => "Old appliance"
            }
          ]
        },
        overrides
      )
    end

    test "puts each host's mode and its exception; marks are its own rows", ctx do
      create_outbound_connection(ctx.tenant, %{
        host: "api.erp.example",
        tls_version: "TLSv1.2",
        key_exchange_would_refuse: true
      })

      outbound(ctx, "box.legacy.example", "TLSv1.2", nil)

      # A client mark never lands on an upstream host of the same name.
      create_inbound_connection(ctx.tenant, %{
        target_host: "box.legacy.example",
        tls_version: "TLS 1.3",
        key_exchange: "x25519",
        key_exchange_would_refuse: true
      })

      by_host =
        read!(ctx)
        |> Inventory.entries(Systems.matcher_of([]), %{})
        |> Inventory.with_policy(settings(%{}))
        |> Map.new(&{{&1.direction, hd(&1.hosts).host}, &1})

      assert %{policies: [%{mode: :report, exception: nil}], would_refuse: 1} =
               by_host[{:upstream, "api.erp.example"}]

      assert %{
               policies: [%{mode: :prefer, exception: "*.legacy.example"}],
               would_refuse: 0
             } = by_host[{:upstream, "box.legacy.example"}]

      assert %{would_refuse: 1} = by_host[{:inbound, "box.legacy.example"}]
    end

    test "an inbound host takes the client setting", ctx do
      create_inbound_connection(ctx.tenant, %{
        target_host: "shop.example",
        tls_version: "TLS 1.3",
        key_exchange: "x25519"
      })

      [entry] =
        read!(ctx)
        |> Inventory.entries(Systems.matcher_of([]), %{})
        |> Inventory.with_policy(
          settings(%{key_exchange_client: :require, key_exchange_client_report_only: false})
        )

      assert entry.direction == :inbound
      assert entry.policies == [%{mode: :require, exception: nil}]
    end

    test "an inbound host's policy is looked up by its SNI, as the recorder does", ctx do
      # Listed under the host the client asked for; the policy saw the SNI.
      create_inbound_connection(ctx.tenant, %{
        target_host: "shop.example",
        sni_hostname: "api.shop.example",
        tls_version: "TLS 1.3",
        key_exchange: "x25519",
        key_exchange_would_refuse: true
      })

      exception = %{
        "pattern" => "api.shop.example",
        "direction" => "client",
        "setting" => "allow_classical",
        "reason" => "Old till"
      }

      [entry] =
        read!(ctx)
        |> Inventory.entries(Systems.matcher_of([]), %{})
        |> Inventory.with_policy(
          settings(%{
            key_exchange_client: :require,
            key_exchange_exceptions: [exception]
          })
        )

      assert [%{host: "shop.example", policy_hosts: ["api.shop.example"]}] = entry.hosts
      assert entry.policies == [%{mode: :prefer, exception: "api.shop.example"}]
      assert entry.would_refuse == 1
    end

    test "a site's own setting covers its reverse-door connections, not the forward door's",
         ctx do
      for auth_method <- ["reverse_site", nil] do
        create_inbound_connection(ctx.tenant, %{
          target_host: "site.example",
          sni_hostname: "site.example",
          auth_method: auth_method,
          tls_version: "TLS 1.3",
          key_exchange: "x25519"
        })
      end

      site = %{key_exchange_client: :require, key_exchange_client_report_only: false}

      [entry] =
        read!(ctx)
        |> Inventory.entries(Systems.matcher_of([]), %{})
        |> Inventory.with_policy(settings(%{}), fn
          "site.example" -> site
          _ -> nil
        end)

      assert [%{policy_hosts: ["site.example"], site_hosts: ["site.example"]}] = entry.hosts

      assert Enum.sort_by(entry.policies, & &1.mode) == [
               %{mode: :prefer, exception: nil},
               %{mode: :require, exception: nil}
             ]
    end

    test "connections the policy does not cover say so", ctx do
      # Passthrough: the client's TLS is with the upstream.
      create_inbound_connection(ctx.tenant, %{
        connection_type: "passthrough",
        target_host: "tunnel.example",
        tls_version: "TLS 1.2"
      })

      # The secure ingress's outer handshake.
      create_inbound_connection(ctx.tenant, %{
        target_host: "ingress.example",
        tls_to_proxy: true,
        tls_version: "TLS 1.3",
        key_exchange: "x25519"
      })

      by_host =
        read!(ctx)
        |> Inventory.entries(Systems.matcher_of([]), %{})
        |> Inventory.with_policy(
          settings(%{key_exchange_client: :require, key_exchange_client_report_only: false})
        )
        |> Map.new(&{hd(&1.hosts).host, &1})

      assert by_host["tunnel.example"].policies == [%{mode: :not_covered, exception: nil}]
      assert by_host["ingress.example"].policies == [%{mode: :not_covered, exception: nil}]

      assert [%{"policy" => "not_covered"}, %{"policy" => "not_covered"}] =
               by_host |> Map.values() |> Inventory.export(:json) |> Jason.decode!()
    end

    test "the export carries the policy, the exception and the marks", ctx do
      for _ <- 1..2 do
        create_outbound_connection(ctx.tenant, %{
          host: "box.legacy.example",
          tls_version: "TLSv1.3",
          key_exchange: "x25519",
          key_exchange_would_refuse: true
        })
      end

      entries =
        read!(ctx)
        |> Inventory.entries(Systems.matcher_of([]), %{})
        |> Inventory.with_policy(settings(%{}))

      [header, line] = entries |> Inventory.export(:csv) |> String.split("\r\n", trim: true)
      assert header =~ ",policy,policy_exception,would_refuse_connections"
      assert line =~ ",prefer,*.legacy.example,2"

      assert [%{"policy" => "prefer", "would_refuse_connections" => 2}] =
               entries |> Inventory.export(:json) |> Jason.decode!()
    end
  end

  test "a CSV text cell a spreadsheet would run as a formula is written as text", ctx do
    {:ok, system} =
      Systems.create(ctx.tenant.id, ctx.admin, %{key: "erp", name: "ERP"}, [
        %{host_pattern: "api.erp.example"}
      ])

    # A host name is what a client sent; a system's name what a member wrote.
    outbound(ctx, "api.erp.example", "TLSv1.3", "x25519")
    outbound(ctx, "-1+1.example", "TLSv1.3", "x25519")
    names = %{system.id => "=HYPERLINK(1)"}
    entries = Inventory.entries(read!(ctx), Systems.matcher_of([system]), names)

    lines = entries |> Inventory.export(:csv) |> String.split("\r\n", trim: true)
    assert Enum.any?(lines, &String.starts_with?(&1, "'=HYPERLINK(1),api.erp.example,443,"))
    assert Enum.any?(lines, &String.starts_with?(&1, ",'-1+1.example,443,"))

    # JSON is no spreadsheet: its values stay as they are.
    json = entries |> Inventory.export(:json) |> Jason.decode!()
    assert %{"system" => "=HYPERLINK(1)"} = Enum.find(json, &(&1["host"] == "api.erp.example"))
    assert Enum.any?(json, &(&1["host"] == "-1+1.example"))
  end

  describe "site_summary/4" do
    defp reverse(ctx, sni, attrs) do
      create_inbound_connection(
        ctx.tenant,
        Map.merge(
          %{
            sni_hostname: sni,
            auth_method: "reverse_site",
            tls_version: "TLS 1.3",
            key_exchange: "x25519"
          },
          attrs
        )
      )
    end

    defp summary!(ctx, hostnames) do
      {:ok, summary} =
        Inventory.site_summary(ctx.tenant.id, hostnames, ctx.from, DateTime.utc_now())

      summary
    end

    test "counts a site's client connections by its exact and wildcard hostnames", ctx do
      d = "example"
      hostnames = ["shop.#{d}", "*.api.#{d}"]

      for {sni, group, marked, ip} <- [
            {"shop.#{d}", @pq, nil, "198.51.100.1"},
            {"eu.api.#{d}", "x25519", true, "198.51.100.2"},
            {"US.API.#{d}", "x25519", true, "198.51.100.2"},
            {"api.#{d}", "x25519", nil, "198.51.100.3"},
            {"shopX#{d}", "x25519", nil, "198.51.100.4"}
          ] do
        reverse(ctx, sni, %{client_ip: ip, key_exchange: group, key_exchange_would_refuse: marked})
      end

      # A passthrough is the client's TLS with the upstream: not counted.
      reverse(ctx, "shop.#{d}", %{connection_type: "passthrough"})

      # The forward door's own TLS with a client going to the same name is
      # under the tenant's setting, not the site's: not counted.
      create_inbound_connection(ctx.tenant, %{
        sni_hostname: "shop.#{d}",
        tls_version: "TLS 1.3",
        key_exchange: "x25519",
        key_exchange_would_refuse: true
      })

      # `*.api` covers names below api, not api itself, and `.` is not a
      # LIKE wildcard.
      assert summary!(ctx, hostnames) == %{
               connections: 3,
               post_quantum: 1,
               would_refuse: 2,
               refused_clients: 1
             }
    end
  end
end
