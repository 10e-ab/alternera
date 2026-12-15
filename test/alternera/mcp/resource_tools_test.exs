defmodule Alternera.Mcp.ResourceToolsTest do
  @moduledoc """
  The eight generic resource MCP tools (spec 069, T043): every row of the MCP
  table in `contracts/surfaces.md`, the exposure refusal, roles, the session
  tenant and the licence gate.
  """
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Licensing
  alias Alternera.Mcp.ResourceTools
  alias Alternera.Resources.Records
  alias Alternera.Resources.Registry
  alias AlterneraWeb.Plugs.McpNormalizeInput

  setup do
    tenant = create_tenant()

    %{
      tenant: tenant,
      admin: member_with_key(tenant, :tenant_admin),
      viewer: member_with_key(tenant, :log_viewer)
    }
  end

  defp run(action, args, actor, tenant) do
    ResourceTools
    |> Ash.ActionInput.for_action(action, args, actor: actor, tenant: tenant.id)
    |> Ash.run_action()
  end

  defp error_text({:error, error}) when is_binary(error), do: error
  defp error_text({:error, error}), do: Exception.message(error)

  defp currency(admin, tenant, code, name, decimals \\ 2) do
    {:ok, record} =
      run(
        :create_resource_record,
        %{
          resource: "finance.currency",
          fields: %{"code" => code, "name" => name, "decimals" => decimals}
        },
        admin,
        tenant
      )

    record
  end

  test "list_resources describes every registered resource", %{viewer: viewer, tenant: t} do
    assert {:ok, resources} = run(:list_resources, %{}, viewer, t)
    assert Enum.map(resources, & &1.name) == Enum.map(Registry.all(), & &1.name)

    currency = Enum.find(resources, &(&1.name == "finance.currency"))
    assert currency.label == "Currencies"
    assert currency.lookup_key == "code"
    assert currency.mcp_actions == ["read", "create", "update"]
    assert currency.calculations == []

    rates = Enum.find(resources, &(&1.name == "finance.exchange_rate"))
    assert ~w(convert rate history) == Enum.map(rates.calculations, & &1.name)
    convert = Enum.find(rates.calculations, &(&1.name == "convert"))
    assert Enum.map(convert.arguments, & &1.name) == ~w(amount from to date)
    assert %{type: "decimal", required: true} = hd(convert.arguments)

    code = Enum.find(currency.fields, &(&1.name == "code"))
    assert %{type: "string", required: true} = code
    decimals = Enum.find(currency.fields, &(&1.name == "decimals"))
    assert %{type: "integer", required: false} = decimals
  end

  describe "query_resource_records" do
    setup %{admin: admin, tenant: t} do
      for {code, name, decimals} <- [
            {"SEK", "Krona", 2},
            {"EUR", "Euro", 2},
            {"JPY", "Yen", 0},
            {"NOK", "Krone", 2}
          ],
          do: currency(admin, t, code, name, decimals)

      :ok
    end

    test "filters, sorts, pages and counts", %{viewer: viewer, tenant: t} do
      args = %{resource: "finance.currency"}

      assert {:ok, %{count: 4, records: records}} = run(:query_resource_records, args, viewer, t)
      assert Enum.map(records, & &1.code) == ~w(EUR JPY NOK SEK)
      assert Enum.all?(records, &is_binary(&1.id))

      assert {:ok, %{count: 1, records: [%{code: "JPY"}]}} =
               run(:query_resource_records, Map.put(args, :filter, %{"decimals" => 0}), viewer, t)

      assert {:ok, %{count: 3}} =
               run(
                 :query_resource_records,
                 Map.put(args, :filter, %{"decimals" => %{"op" => "gt", "value" => 1}}),
                 viewer,
                 t
               )

      assert {:ok, %{count: 4, records: [%{code: "NOK"}, %{code: "JPY"}]}} =
               run(
                 :query_resource_records,
                 Map.merge(args, %{sort: ["-code"], limit: 2, offset: 1}),
                 viewer,
                 t
               )
    end

    test "an advanced query: and, or, not and nested groups", %{viewer: viewer, tenant: t} do
      query = fn tree ->
        {:ok, %{records: records, count: count}} =
          run(:query_resource_records, %{resource: "finance.currency", query: tree}, viewer, t)

        {Enum.map(records, & &1.code), count}
      end

      # decimals = 2 AND name starts with "kr"
      assert {~w(NOK SEK), 2} =
               query.(%{
                 "combinator" => "and",
                 "conditions" => [
                   %{"field" => "decimals", "operator" => "eq", "value" => "2"},
                   %{"field" => "name", "operator" => "starts_with", "value" => "kr"}
                 ]
               })

      # code = JPY OR code = EUR, atom keys as an Elixir caller writes them
      assert {~w(EUR JPY), 2} =
               query.(%{
                 combinator: "or",
                 conditions: [
                   %{field: "code", operator: "eq", value: "JPY"},
                   %{field: "code", operator: "eq", value: "EUR"}
                 ]
               })

      # NOT (name contains "kron"), and a nested OR group
      assert {~w(EUR JPY), 2} =
               query.(%{
                 "combinator" => "and",
                 "not" => true,
                 "conditions" => [
                   %{"field" => "name", "operator" => "contains", "value" => "kron"}
                 ]
               })

      assert {~w(JPY SEK), 2} =
               query.(%{
                 "combinator" => "and",
                 "conditions" => [%{"field" => "decimals", "operator" => "lte", "value" => 2}],
                 "groups" => [
                   %{
                     "combinator" => "or",
                     "conditions" => [
                       %{"field" => "decimals", "operator" => "eq", "value" => 0},
                       %{"field" => "code", "operator" => "eq", "value" => "SEK"}
                     ]
                   }
                 ]
               })

      # A disabled condition and an empty value are skipped, as on the page.
      assert {_all, 4} =
               query.(%{
                 "combinator" => "and",
                 "conditions" => [
                   %{"field" => "code", "operator" => "eq", "value" => "SEK", "enabled" => false},
                   %{"field" => "name", "operator" => "contains", "value" => ""}
                 ]
               })
    end

    test "the filter applies on top of a query", %{viewer: viewer, tenant: t} do
      assert {:ok, %{count: 1, records: [%{code: "SEK"}]}} =
               run(
                 :query_resource_records,
                 %{
                   resource: "finance.currency",
                   filter: %{"code" => "SEK"},
                   query: %{
                     "combinator" => "and",
                     "conditions" => [%{"field" => "decimals", "operator" => "eq", "value" => 2}]
                   }
                 },
                 viewer,
                 t
               )
    end

    test "an advanced query names each condition it cannot use", %{viewer: viewer, tenant: t} do
      result =
        run(
          :query_resource_records,
          %{
            resource: "finance.currency",
            query: %{
              "combinator" => "and",
              "conditions" => [
                %{"field" => "colour", "operator" => "eq", "value" => "red"},
                %{"field" => "decimals", "operator" => "contains", "value" => "2"},
                %{"field" => "decimals", "operator" => "gt", "value" => "two"}
              ]
            }
          },
          viewer,
          t
        )

      text = error_text(result)
      assert text =~ "invalid: "
      assert text =~ ~s("colour" is not a field of this resource)
      assert text =~ ~s(Decimals cannot be searched with "contains")
      assert text =~ ~s(Decimals: "two" is not a whole number)
    end

    test "a simple search looks in the search_in fields", %{viewer: viewer, tenant: t} do
      args = %{resource: "finance.currency"}

      # By default the lookup key and the text list fields: code and name.
      assert {:ok, %{count: 2, records: records}} =
               run(:query_resource_records, Map.put(args, :search, "kron"), viewer, t)

      assert Enum.map(records, & &1.code) == ~w(NOK SEK)

      assert {:ok, %{count: 1, records: [%{code: "SEK"}]}} =
               run(:query_resource_records, Map.put(args, :search, "sek"), viewer, t)

      assert {:ok, %{count: 0}} =
               run(
                 :query_resource_records,
                 Map.merge(args, %{search: "sek", search_in: ["name"]}),
                 viewer,
                 t
               )

      # A number column matches the text read as a number.
      assert {:ok, %{count: 1, records: [%{code: "JPY"}]}} =
               run(
                 :query_resource_records,
                 Map.merge(args, %{search: "0", search_in: ["decimals"]}),
                 viewer,
                 t
               )
    end

    test "search_in is checked: unknown fields and no search are refused, [] is the default",
         %{viewer: viewer, tenant: t} do
      args = %{resource: "finance.currency"}

      text =
        error_text(
          run(
            :query_resource_records,
            Map.merge(args, %{search: "kron", search_in: ["nmae", "code"]}),
            viewer,
            t
          )
        )

      assert text =~ "invalid: search_in names nmae, not fields of finance.currency"
      assert text =~ "fields: code, decimals"

      assert error_text(
               run(:query_resource_records, Map.put(args, :search_in, ["name"]), viewer, t)
             ) =~ "give the `search` too"

      assert {:ok, %{count: 2}} =
               run(
                 :query_resource_records,
                 Map.merge(args, %{search: "kron", search_in: []}),
                 viewer,
                 t
               )
    end

    test "a query and a search together are refused", %{viewer: viewer, tenant: t} do
      result =
        run(
          :query_resource_records,
          %{resource: "finance.currency", search: "sek", query: %{"combinator" => "and"}},
          viewer,
          t
        )

      assert error_text(result) =~ "not both"
    end

    test "a limit over 200 is capped, not refused", %{viewer: viewer, tenant: t} do
      assert {:ok, %{count: 4, records: records}} =
               run(
                 :query_resource_records,
                 %{resource: "finance.currency", limit: 5000},
                 viewer,
                 t
               )

      assert length(records) == 4
    end

    test "sees only the session tenant's records", %{viewer: viewer, tenant: t} do
      other = create_tenant()
      other_admin = member_with_key(other, :tenant_admin)
      currency(other_admin, other, "DKK", "Danish krone")

      assert {:ok, %{count: 4}} =
               run(:query_resource_records, %{resource: "finance.currency"}, viewer, t)

      other_viewer = member_with_key(other, :log_viewer)

      assert {:ok, %{count: 1, records: [%{code: "DKK"}]}} =
               run(:query_resource_records, %{resource: "finance.currency"}, other_viewer, other)
    end
  end

  describe "get_resource_record" do
    test "finds a record by id and by key, else not_found", %{admin: admin, viewer: v, tenant: t} do
      created = currency(admin, t, "SEK", "Krona")
      args = %{resource: "finance.currency"}

      assert {:ok, %{code: "SEK", name: "Krona"}} =
               run(:get_resource_record, Map.put(args, :id, created.id), v, t)

      assert {:ok, %{id: id}} = run(:get_resource_record, Map.put(args, :key, "SEK"), v, t)
      assert id == created.id

      assert error_text(run(:get_resource_record, Map.put(args, :key, "XXX"), v, t)) =~
               "not_found"

      assert error_text(run(:get_resource_record, Map.put(args, :id, Ecto.UUID.generate()), v, t)) =~
               "not_found"

      assert error_text(run(:get_resource_record, args, v, t)) =~ "id"
    end

    test "an unknown resource is named in the error", %{viewer: viewer, tenant: t} do
      text =
        error_text(run(:get_resource_record, %{resource: "finance.nope", key: "x"}, viewer, t))

      assert text =~ "unknown_resource"
      assert text =~ "finance.nope"
    end
  end

  describe "create and update" do
    test "create returns the record, and field errors for a bad one", %{admin: admin, tenant: t} do
      assert %{code: "SEK", decimals: 2} = currency(admin, t, "SEK", "Krona")

      text =
        error_text(
          run(
            :create_resource_record,
            %{resource: "finance.currency", fields: %{"code" => "sek", "name" => "Krona"}},
            admin,
            t
          )
        )

      assert text =~ "invalid"
      # The format is said in words, from the attribute's description.
      assert text =~ "code: is not in the expected format: ISO 4217 alphabetic code"
      refute text =~ "~r/"
    end

    test "a reference to another tenant's record is refused on the field", %{
      admin: admin,
      tenant: t
    } do
      other = create_tenant()

      {:ok, theirs} =
        Records.create(
          Registry.get("finance.unit_of_measure"),
          %{tenant_id: other.id, actor: %{system: true}},
          %{code: "KG", name: "Theirs"}
        )

      text =
        error_text(
          run(
            :create_resource_record,
            %{
              resource: "finance.unit_of_measure",
              fields: %{"code" => "G", "name" => "Gram", "base_unit_id" => theirs.id}
            },
            admin,
            t
          )
        )

      assert text =~ "invalid"
      assert text =~ "base_unit_id"
    end

    test "decimals come back as strings", %{admin: admin, tenant: t} do
      assert {:ok, %{factor: "1000"}} =
               run(
                 :create_resource_record,
                 %{
                   resource: "finance.unit_of_measure",
                   fields: %{"code" => "G", "name" => "Gram", "factor" => "1000"}
                 },
                 admin,
                 t
               )
    end

    test "update changes the named fields of a record found by key", %{admin: admin, tenant: t} do
      currency(admin, t, "SEK", "Krona")

      assert {:ok, %{code: "SEK", name: "Swedish krona", decimals: 2}} =
               run(
                 :update_resource_record,
                 %{
                   resource: "finance.currency",
                   key: "SEK",
                   fields: %{"name" => "Swedish krona"}
                 },
                 admin,
                 t
               )

      assert error_text(
               run(
                 :update_resource_record,
                 %{resource: "finance.currency", key: "SEK", fields: %{"decimals" => 9}},
                 admin,
                 t
               )
             ) =~ "decimals"

      assert error_text(
               run(
                 :update_resource_record,
                 %{resource: "finance.currency", key: "ZZZ", fields: %{"name" => "x"}},
                 admin,
                 t
               )
             ) =~ "not_found"
    end

    test "a log_viewer key is refused writes", %{admin: admin, viewer: viewer, tenant: t} do
      currency(admin, t, "SEK", "Krona")

      assert {:error, %Ash.Error.Forbidden{}} =
               run(
                 :create_resource_record,
                 %{resource: "finance.currency", fields: %{"code" => "EUR", "name" => "Euro"}},
                 viewer,
                 t
               )

      assert {:error, %Ash.Error.Forbidden{}} =
               run(
                 :update_resource_record,
                 %{resource: "finance.currency", key: "SEK", fields: %{"name" => "x"}},
                 viewer,
                 t
               )

      assert {:error, %Ash.Error.Forbidden{}} =
               run(
                 :delete_resource_record,
                 %{resource: "finance.currency", key: "SEK"},
                 viewer,
                 t
               )
    end
  end

  describe "delete_resource_record" do
    test "is refused not_exposed where expose mcp: has no destroy", %{admin: admin, tenant: t} do
      currency(admin, t, "SEK", "Krona")

      text =
        error_text(
          run(:delete_resource_record, %{resource: "finance.currency", key: "SEK"}, admin, t)
        )

      assert text =~ "not_exposed"
      assert text =~ "finance.currency"
      assert text =~ "read, create, update"

      assert {:ok, %{count: 1}} =
               run(:query_resource_records, %{resource: "finance.currency"}, admin, t)
    end

    # No registered resource exposes destroy, so the part after the
    # exposure check runs on an entry that does.
    test "deletes a record, and names the records that still reference it", %{
      admin: admin,
      tenant: t
    } do
      base_entry = Registry.get("finance.unit_of_measure")

      entry = %{
        base_entry
        | expose: %{base_entry.expose | mcp: [:destroy | base_entry.expose.mcp]}
      }

      ctx = %{tenant_id: t.id, actor: admin}

      {:ok, base} = Records.create(entry, ctx, %{"code" => "KG", "name" => "Kilogram"})

      {:ok, _} =
        Records.create(entry, ctx, %{
          "code" => "G",
          "name" => "Gram",
          "base_unit_id" => base.id,
          "factor" => "0.001"
        })

      text = error_text(ResourceTools.delete(entry, ctx, {:key, "KG"}))
      assert text =~ "restricted"
      assert text =~ "G"

      assert {:ok, %{deleted: true}} = ResourceTools.delete(entry, ctx, {:key, "G"})
      assert {:ok, %{deleted: true}} = ResourceTools.delete(entry, ctx, {:key, "KG"})
      assert error_text(ResourceTools.delete(entry, ctx, {:key, "KG"})) =~ "not_found"
    end
  end

  describe "run_resource_calculation" do
    setup %{admin: admin, tenant: t} do
      for code <- ~w(EUR SEK USD), do: currency(admin, t, code, code)

      {:ok, _} =
        Records.run_action(
          Registry.get("finance.exchange_rate"),
          %{tenant_id: t.id, actor: admin},
          :record_rates,
          %{
            "base" => "EUR",
            "date" => "2026-11-24",
            "rates" => %{"SEK" => "11.5", "USD" => "1.15"}
          }
        )

      :ok
    end

    test "converts between currencies for any role, reading only", %{viewer: viewer, tenant: t} do
      assert {:ok, %{result: result}} =
               run(
                 :run_resource_calculation,
                 %{
                   resource: "finance.exchange_rate",
                   calculation: "convert",
                   input: %{"amount" => "100", "from" => "SEK", "to" => "USD"}
                 },
                 viewer,
                 t
               )

      assert %{result: "10.00", rate_date: "2026-11-24", via: "EUR", from: "SEK"} = result
    end

    test "answers a historic rate and a period's rates", %{viewer: viewer, tenant: t} do
      calc = fn calculation, input ->
        run(
          :run_resource_calculation,
          %{resource: "finance.exchange_rate", calculation: calculation, input: input},
          viewer,
          t
        )
      end

      assert {:ok, %{result: %{rate: "11.5", rate_date: "2026-11-24", via: nil}}} =
               calc.("rate", %{"from" => "EUR", "to" => "SEK", "date" => "2026-11-25"})

      assert {:ok, %{result: %{rates: [%{rate_date: "2026-11-24", rate: "0.1", via: "EUR"}]}}} =
               calc.("history", %{
                 "from" => "SEK",
                 "to" => "USD",
                 "since" => "2026-11-01",
                 "until" => "2026-11-30"
               })
    end

    test "names what is wrong", %{viewer: viewer, tenant: t} do
      calc = fn resource, calculation, input ->
        error_text(
          run(
            :run_resource_calculation,
            %{resource: resource, calculation: calculation, input: input},
            viewer,
            t
          )
        )
      end

      assert calc.("finance.exchange_rate", "convert", %{
               "amount" => "1",
               "from" => "SEK",
               "to" => "GBP"
             }) =~
               "there is no currency GBP"

      assert calc.("finance.exchange_rate", "convert", %{"from" => "SEK", "to" => "USD"}) =~
               "amount"

      assert calc.("finance.exchange_rate", "record_rates", %{}) =~
               "not_exposed: finance.exchange_rate has no calculation \"record_rates\" open to MCP (calculations: convert, rate, history)"

      assert calc.("finance.currency", "convert", %{}) =~
               "not_exposed: finance.currency has no calculation \"convert\" open to MCP (calculations: none)"

      assert calc.("finance.nope", "convert", %{}) =~ "unknown_resource"
    end
  end

  describe "the licence" do
    test "reads and writes are refused, and the tools hidden, without :resources", %{
      admin: admin,
      tenant: t
    } do
      Licensing.put_test_override(
        :features,
        Map.put(Map.new(Licensing.configured_features()), :resources, false)
      )

      assert {:error, %Ash.Error.Forbidden{}} = run(:list_resources, %{}, admin, t)

      assert {:error, %Ash.Error.Forbidden{}} =
               run(
                 :create_resource_record,
                 %{resource: "finance.currency", fields: %{"code" => "SEK", "name" => "Krona"}},
                 admin,
                 t
               )

      tools = [:list_tests | ResourceTools.tools()]
      assert McpNormalizeInput.available_tools(tools) == [:list_tests]
    end

    test "the tools are listed while it is on" do
      tools = [:list_tests | ResourceTools.tools()]
      assert McpNormalizeInput.available_tools(tools) == tools
    end
  end

  describe "references by code" do
    test "a rate is described, written, queried and listed with currency codes", %{
      admin: admin,
      viewer: viewer,
      tenant: t
    } do
      for code <- ~w(EUR SEK USD), do: currency(admin, t, code, code)

      {:ok, resources} = run(:list_resources, %{}, viewer, t)
      rates = Enum.find(resources, &(&1.name == "finance.exchange_rate"))
      names = Enum.map(rates.fields, & &1.name)
      assert "base_currency_code" in names
      refute "base_currency_id" in names

      assert %{type: "string", required: true} =
               Enum.find(rates.fields, &(&1.name == "quote_currency_code"))

      fields = %{
        "base_currency_code" => "EUR",
        "quote_currency_code" => "SEK",
        "rate" => "11.4",
        "rate_date" => "2026-11-24"
      }

      assert {:ok, %{id: id, base_currency_code: "EUR", quote_currency_code: "SEK"} = created} =
               run(
                 :create_resource_record,
                 %{resource: "finance.exchange_rate", fields: fields},
                 admin,
                 t
               )

      refute Map.has_key?(created, :base_currency_id)

      assert {:ok, %{quote_currency_code: "USD"}} =
               run(
                 :update_resource_record,
                 %{
                   resource: "finance.exchange_rate",
                   id: id,
                   fields: %{"quote_currency_code" => "USD"}
                 },
                 admin,
                 t
               )

      assert {:ok, %{records: [%{id: ^id}], count: 1}} =
               run(
                 :query_resource_records,
                 %{resource: "finance.exchange_rate", filter: %{"quote_currency_code" => "USD"}},
                 viewer,
                 t
               )

      assert {:ok, %{changes: [update | _]}} =
               run(
                 :list_resource_changes,
                 %{resource: "finance.exchange_rate", id: id},
                 viewer,
                 t
               )

      assert update.changes == %{"quote_currency_code" => %{from: "SEK", to: "USD"}}
    end

    test "sorts by a reference's code, and refuses a sort that is not a field", %{
      admin: admin,
      viewer: viewer,
      tenant: t
    } do
      for code <- ~w(EUR SEK USD AUD), do: currency(admin, t, code, code)

      for quote <- ~w(SEK USD AUD) do
        {:ok, _} =
          run(
            :create_resource_record,
            %{
              resource: "finance.exchange_rate",
              fields: %{
                "base_currency_code" => "EUR",
                "quote_currency_code" => quote,
                "rate" => "1.5",
                "rate_date" => "2026-11-24"
              }
            },
            admin,
            t
          )
      end

      sorted = fn sort ->
        {:ok, %{records: records}} =
          run(
            :query_resource_records,
            %{resource: "finance.exchange_rate", sort: sort},
            viewer,
            t
          )

        Enum.map(records, & &1.quote_currency_code)
      end

      # By the code of the currency each names, not by its id.
      assert sorted.(["quote_currency_code"]) == ~w(AUD SEK USD)
      assert sorted.(["-quote_currency_code"]) == ~w(USD SEK AUD)

      result =
        run(
          :query_resource_records,
          %{resource: "finance.exchange_rate", sort: ["rate", "-nope"]},
          viewer,
          t
        )

      assert error_text(result) =~ "sort names nope, not fields of finance.exchange_rate"
    end
  end

  describe "list_resource_changes" do
    test "lists who changed what, newest first, for one record or all", %{
      admin: admin,
      viewer: viewer,
      tenant: t
    } do
      sek = currency(admin, t, "SEK", "Krona")
      _eur = currency(admin, t, "EUR", "Euro")

      {:ok, _} =
        run(
          :update_resource_record,
          %{resource: "finance.currency", key: "SEK", fields: %{"name" => "Swedish krona"}},
          admin,
          t
        )

      assert {:ok, %{changes: changes, count: 3}} =
               run(:list_resource_changes, %{resource: "finance.currency"}, viewer, t)

      assert [
               %{
                 action: "update",
                 key: "SEK",
                 changes: %{"name" => %{from: "Krona", to: "Swedish krona"}}
               } = newest
               | _
             ] =
               changes

      assert newest.record_id == sek.id
      assert {:ok, _at, _} = DateTime.from_iso8601(newest.at)
      assert is_binary(newest.by)

      assert %{action: "create", changes: %{"code" => %{from: nil, to: "SEK"}}} =
               Enum.find(changes, &(&1.key == "SEK" and &1.action == "create"))

      # One record, by its key.
      assert {:ok, %{changes: one, count: 2}} =
               run(:list_resource_changes, %{resource: "finance.currency", key: "SEK"}, viewer, t)

      assert Enum.map(one, & &1.action) == ["update", "create"]

      # Nothing since tomorrow; a limit pages but keeps the count.
      tomorrow = Date.utc_today() |> Date.add(1) |> Date.to_iso8601()

      assert {:ok, %{changes: [], count: 0}} =
               run(
                 :list_resource_changes,
                 %{resource: "finance.currency", since: tomorrow},
                 viewer,
                 t
               )

      assert {:ok, %{changes: [_], count: 3}} =
               run(:list_resource_changes, %{resource: "finance.currency", limit: 1}, viewer, t)

      assert error_text(
               run(
                 :list_resource_changes,
                 %{resource: "finance.currency", since: "soon"},
                 viewer,
                 t
               )
             ) =~
               "invalid: since"

      # A time without a zone is UTC; an id that is not one is refused in words.
      assert {:ok, %{count: 0}} =
               run(
                 :list_resource_changes,
                 %{resource: "finance.currency", since: tomorrow <> "T00:00:00"},
                 viewer,
                 t
               )

      assert error_text(
               run(:list_resource_changes, %{resource: "finance.currency", id: "SEK"}, viewer, t)
             ) =~
               "invalid: id \"SEK\" is not a record id"

      # Each change is set against the record's version before it, even when
      # that one is not on the page.
      {:ok, _} =
        run(
          :update_resource_record,
          %{resource: "finance.currency", key: "SEK", fields: %{"name" => "Krona again"}},
          admin,
          t
        )

      assert {:ok, %{changes: [latest]}} =
               run(:list_resource_changes, %{resource: "finance.currency", limit: 1}, viewer, t)

      assert latest.changes == %{"name" => %{from: "Swedish krona", to: "Krona again"}}
    end
  end
end
