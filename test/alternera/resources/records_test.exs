defmodule Alternera.Resources.RecordsTest do
  @moduledoc "`Resources.Records` on the finance package (spec 069, T029)."

  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Resources.Records
  alias Alternera.Resources.Registry

  setup do
    tenant = create_tenant()
    admin = create_user(%{})
    create_membership(admin, tenant, "tenant_admin")

    %{
      ctx: %{tenant_id: tenant.id, actor: admin},
      currency: Registry.get("finance.currency"),
      unit: Registry.get("finance.unit_of_measure"),
      vat: Registry.get("finance.vat_code")
    }
  end

  describe "subscribe/2" do
    test "hears every write to the resource in the tenant, and nothing that failed", %{
      ctx: ctx,
      currency: currency,
      unit: unit
    } do
      :ok = Records.subscribe(currency, ctx.tenant_id)

      {:ok, sek} = Records.create(currency, ctx, %{"code" => "SEK", "name" => "Krona"})
      assert_receive {:resource_records_changed, "finance.currency"}

      {:ok, sek} = Records.update(currency, ctx, sek, %{"name" => "Swedish krona"})
      assert_receive {:resource_records_changed, "finance.currency"}

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, _} = Records.create(currency, ctx, %{"code" => "", "name" => ""})
      end)

      refute_receive {:resource_records_changed, _}

      # Another resource's write is on its own topic.
      {:ok, _} = Records.create(unit, ctx, %{"code" => "PCS", "name" => "Pieces"})
      refute_receive {:resource_records_changed, _}

      :ok = Records.delete(currency, ctx, sek)
      assert_receive {:resource_records_changed, "finance.currency"}

      :ok = Records.unsubscribe(currency, ctx.tenant_id)
      {:ok, _} = Records.create(currency, ctx, %{"code" => "EUR", "name" => "Euro"})
      refute_receive {:resource_records_changed, _}
    end
  end

  describe "list/3" do
    setup %{ctx: ctx, currency: currency} do
      for {code, name, decimals} <- [
            {"SEK", "Krona", 2},
            {"EUR", "Euro", 2},
            {"JPY", "Yen", 0},
            {"NOK", "Krone", 2}
          ] do
        {:ok, _} =
          Records.create(currency, ctx, %{"code" => code, "name" => name, "decimals" => decimals})
      end

      :ok
    end

    test "sorts by the lookup key by default and counts the whole match", %{
      ctx: ctx,
      currency: currency
    } do
      assert {:ok, %{records: records, count: 4}} = Records.list(currency, ctx)
      assert Enum.map(records, & &1.code) == ~w(EUR JPY NOK SEK)
    end

    test "filters by equality, an operator and case-insensitive contains", %{
      ctx: ctx,
      currency: currency
    } do
      assert {:ok, %{records: [%{code: "JPY"}], count: 1}} =
               Records.list(currency, ctx, filter: %{"decimals" => "0"})

      assert {:ok, %{count: 3}} =
               Records.list(currency, ctx, filter: %{"decimals" => %{"op" => "gt", "value" => 1}})

      assert {:ok, %{records: records}} =
               Records.list(currency, ctx,
                 filter: %{"name" => %{"op" => "contains", "value" => "KRON"}}
               )

      assert records |> Enum.map(& &1.code) |> Enum.sort() == ~w(NOK SEK)
    end

    test "sorts and pages", %{ctx: ctx, currency: currency} do
      assert {:ok, %{records: [%{code: "NOK"}, %{code: "JPY"}], count: 4}} =
               Records.list(currency, ctx, sort: [{"code", :desc}], limit: 2, offset: 1)
    end

    test "sorts a reference by the key of the record it names", %{ctx: ctx, unit: unit} do
      # Created so that the ids' order is unlikely to be the keys' order:
      # the assertion holds either way only if the sort reads the key.
      bases =
        for code <- ~w(M KG L) do
          {:ok, base} = Records.create(unit, ctx, %{code: code, name: code})
          {code, base.id}
        end
        |> Map.new()

      for {code, base} <- [{"CM", "M"}, {"G", "KG"}, {"ML", "L"}] do
        {:ok, _} =
          Records.create(unit, ctx, %{code: code, name: code, base_unit_id: bases[base]})
      end

      for {dir, expected} <- [asc: ~w(G ML CM), desc: ~w(CM ML G)] do
        assert {:ok, %{records: records}} =
                 Records.list(unit, ctx, sort: [{"base_unit_id", dir}, {"code", :asc}])

        with_base = Enum.reject(records, &is_nil(&1.base_unit_id))
        assert Enum.map(with_base, & &1.code) == expected
      end
    end

    test "refuses a field that is not a public attribute", %{ctx: ctx, currency: currency} do
      assert {:error, {:unknown_field, "tenant_id"}} =
               Records.list(currency, ctx, filter: %{"tenant_id" => ctx.tenant_id})
    end

    test "sees only the tenant's records", %{currency: currency} do
      other = create_tenant()
      admin = create_user(%{})
      create_membership(admin, other, "tenant_admin")

      assert {:ok, %{records: [], count: 0}} =
               Records.list(currency, %{tenant_id: other.id, actor: admin})
    end
  end

  describe "get/3, create/3, update/4, delete/3" do
    test "gets by id or lookup key", %{ctx: ctx, currency: currency} do
      {:ok, sek} = Records.create(currency, ctx, %{code: "SEK", name: "Krona"})

      assert {:ok, %{code: "SEK"}} = Records.get(currency, ctx, {:id, sek.id})
      assert {:ok, %{id: id}} = Records.get(currency, ctx, {:key, "SEK"})
      assert id == sek.id
      assert {:error, :not_found} = Records.get(currency, ctx, {:key, "XXX"})
      # A malformed id names no record; it is not an error.
      assert {:error, :not_found} = Records.get(currency, ctx, {:id, "not-a-uuid"})

      assert {:ok, %{} = keys} = Records.keys(currency, ctx, [sek.id, Ecto.UUID.generate()])
      assert keys == %{sek.id => "SEK"}
      assert {:ok, %{}} = Records.keys(currency, ctx, [])
    end

    test "a refused create or update returns field errors and changes nothing", %{
      ctx: ctx,
      currency: currency
    } do
      {:ok, sek} = Records.create(currency, ctx, %{code: "SEK", name: "Krona"})

      assert {:error, error} = Records.create(currency, ctx, %{code: "sek", name: "Lower"})

      assert [%{field: "code", message: "is not in the expected format"} | _] =
               Records.field_errors(error)

      # Given the resource, the message says what the format is.
      assert [%{field: "code", message: "is not in the expected format: ISO 4217" <> _} | _] =
               Records.field_errors(error, currency.module)

      # Uniqueness: the identity on the lookup key, per tenant.
      assert {:error, error} = Records.create(currency, ctx, %{code: "SEK", name: "Again"})
      assert Enum.any?(Records.field_errors(error), &(&1.field == "code"))

      assert {:error, _} = Records.update(currency, ctx, sek, %{decimals: 9})
      assert {:ok, %{decimals: 2, name: "Krona"}} = Records.get(currency, ctx, {:id, sek.id})
      assert {:ok, %{count: 1}} = Records.list(currency, ctx)
    end

    test "a delete of a referenced record is refused, naming the references", %{
      ctx: ctx,
      unit: unit
    } do
      {:ok, kg} = Records.create(unit, ctx, %{code: "KG", name: "Kilogram"})

      {:ok, g} =
        Records.create(unit, ctx, %{code: "G", name: "Gram", base_unit_id: kg.id, factor: "0.001"})

      assert {:error, {:referenced, [%{name: "finance.unit_of_measure", keys: ["G"]}]} = reason} =
               Records.delete(unit, ctx, kg)

      assert [%{field: nil, message: "still referenced by Units of measure: G"}] =
               Records.field_errors(reason)

      assert :ok = Records.delete(unit, ctx, g)
      assert :ok = Records.delete(unit, ctx, kg)
    end

    test "a refusal over many references names twenty and shows five", %{ctx: ctx, unit: unit} do
      {:ok, kg} = Records.create(unit, ctx, %{code: "KG", name: "Kilogram"})

      for n <- 1..22 do
        code = "U" <> String.pad_leading("#{n}", 2, "0")

        {:ok, _} =
          Records.create(unit, ctx, %{code: code, name: code, base_unit_id: kg.id, factor: "2"})
      end

      assert {:error, {:referenced, [%{keys: keys, more?: true}]} = reason} =
               Records.delete(unit, ctx, kg)

      assert length(keys) == 20

      assert [%{message: "still referenced by Units of measure: " <> names}] =
               Records.field_errors(reason)

      # The first in key order, the same each time.
      assert names == "U01, U02, U03, U04, U05 and 15+ more"
    end

    test "a resource that refers to a record twice is named once, each record once", %{
      ctx: ctx,
      currency: currency
    } do
      rates = Registry.get("finance.exchange_rate")
      {:ok, eur} = Records.create(currency, ctx, %{code: "EUR", name: "Euro"})
      {:ok, sek} = Records.create(currency, ctx, %{code: "SEK", name: "Krona"})
      {:ok, usd} = Records.create(currency, ctx, %{code: "USD", name: "Dollar"})

      # EUR as the base of one rate and the quote of two.
      for {base, quote_currency} <- [{eur, sek}, {sek, eur}, {usd, eur}] do
        {:ok, _} =
          Records.create(rates, ctx, %{
            base_currency_id: base.id,
            quote_currency_id: quote_currency.id,
            rate_date: ~D[2026-11-30],
            rate: "1.5"
          })
      end

      assert {:error, {:referenced, [%{name: "finance.exchange_rate", keys: keys, more?: false}]}} =
               Records.delete(currency, ctx, eur)

      assert length(keys) == 3
      assert keys == Enum.uniq(keys)
    end

    test "a reference key that names no record is the one error, not its id too", %{
      ctx: ctx,
      currency: currency
    } do
      rates = Registry.get("finance.exchange_rate")
      {:ok, _eur} = Records.create(currency, ctx, %{code: "EUR", name: "Euro"})

      {:error, error} =
        Records.create(rates, ctx, %{
          base_currency_code: "EUR",
          quote_currency_code: "XXX",
          rate_date: ~D[2026-12-01],
          rate: "1"
        })

      assert [%{field: "quote_currency_code", message: message}] =
               Records.field_errors(error, rates.module)

      assert message =~ ~s(names no currency with code "XXX")

      # Without the resource, nothing is dropped (the record form's call).
      assert "quote_currency_id" in Enum.map(Records.field_errors(error), & &1.field)
    end

    test "a member below tenant_admin is refused writes", %{ctx: ctx, currency: currency} do
      viewer = create_user(%{})
      tenant = Alternera.Accounts.Tenant |> Ash.get!(ctx.tenant_id, authorize?: false)
      create_membership(viewer, tenant, "log_viewer")

      assert {:error, %Ash.Error.Forbidden{}} =
               Records.create(currency, %{ctx | actor: viewer}, %{code: "SEK", name: "Krona"})
    end
  end

  describe "a reference to another tenant" do
    setup %{unit: unit} do
      other = create_tenant()

      {:ok, theirs} =
        Records.create(unit, %{tenant_id: other.id, actor: %{system: true}}, %{
          code: "KGB",
          name: "Theirs"
        })

      %{theirs: theirs}
    end

    test "a create or an update naming it is refused on the field", %{
      ctx: ctx,
      unit: unit,
      theirs: theirs
    } do
      assert {:error, error} =
               Records.create(unit, ctx, %{code: "G", name: "Gram", base_unit_id: theirs.id})

      assert Enum.any?(Records.field_errors(error), &(&1.field == "base_unit_id"))

      {:ok, g} = Records.create(unit, ctx, %{code: "G", name: "Gram"})
      assert {:error, error} = Records.update(unit, ctx, g, %{base_unit_id: theirs.id})
      assert Enum.any?(Records.field_errors(error), &(&1.field == "base_unit_id"))
      assert {:ok, %{base_unit_id: nil}} = Records.get(unit, ctx, {:id, g.id})
    end

    test "a CSV row naming another tenant's key fails on the field", %{ctx: ctx, unit: unit} do
      csv = "code,name,factor,base_unit_id\nG,Gram,0.001,KGB\n"

      {:ok, report} = Records.import_csv(unit, ctx, csv)
      assert report.created == 0
      assert [%{line: 2, errors: [%{field: "base_unit_id"}]}] = report.failed
    end
  end

  describe "versions/3 and restore/3" do
    test "restores an earlier version as a new change", %{ctx: ctx, vat: vat} do
      {:ok, se} = Records.create(vat, ctx, %{code: "SE25", rate: "25", country_code: "SE"})
      {:ok, _} = Records.update(vat, ctx, se, %{rate: "12"})

      {:ok, [latest, first]} = Records.versions(vat, ctx, se.id)
      assert latest.version_action_type == :update

      assert {:ok, restored} = Records.restore(vat, ctx, first)
      assert Decimal.equal?(restored.rate, Decimal.new("25"))

      assert {:ok, [%{version_action_type: :update} | _] = versions} =
               Records.versions(vat, ctx, se.id)

      assert length(versions) == 3
    end

    test "restores a deleted record with its id", %{ctx: ctx, currency: currency} do
      {:ok, sek} = Records.create(currency, ctx, %{code: "SEK", name: "Krona"})
      :ok = Records.delete(currency, ctx, sek)

      {:ok, [deleted | _]} = Records.versions(currency, ctx, sek.id)
      assert deleted.version_action_type == :destroy
      assert {:ok, [%{version_source_id: id}]} = Records.deleted(currency, ctx)
      assert id == sek.id

      assert {:ok, %{id: id, code: "SEK"}} = Records.restore(currency, ctx, deleted)
      assert id == sek.id
      assert {:ok, []} = Records.deleted(currency, ctx)
    end

    test "a restore that would break uniqueness is refused with the field error", %{
      ctx: ctx,
      currency: currency
    } do
      {:ok, sek} = Records.create(currency, ctx, %{code: "SEK", name: "Krona"})
      :ok = Records.delete(currency, ctx, sek)
      {:ok, _} = Records.create(currency, ctx, %{code: "SEK", name: "New krona"})

      {:ok, [deleted | _]} = Records.versions(currency, ctx, sek.id)
      assert {:error, error} = Records.restore(currency, ctx, deleted)
      assert Enum.any?(Records.field_errors(error), &(&1.field == "code"))
    end
  end

  describe "CSV" do
    test "exports a header of the public attributes and references as lookup keys", %{
      ctx: ctx,
      unit: unit
    } do
      {:ok, kg} = Records.create(unit, ctx, %{code: "KG", name: "Kilogram"})

      {:ok, _} =
        Records.create(unit, ctx, %{code: "G", name: "Gram", base_unit_id: kg.id, factor: "0.001"})

      {:ok, csv} = Records.export_csv(unit, ctx)
      [header | rows] = csv |> IO.iodata_to_binary() |> String.split("\n", trim: true)

      assert header == "id,code,name,factor,base_unit_id"
      assert Enum.any?(rows, &String.ends_with?(&1, ",G,Gram,0.001,KG"))
    end

    test "writes a formula-like text as text, and an import gives back the same value", %{
      ctx: ctx,
      unit: unit
    } do
      names = ["=HYPERLINK(\"x\")", "+1", "@SUM(A1)", "'=already", "Plain", "it's"]

      for {name, n} <- Enum.with_index(names) do
        {:ok, _} = Records.create(unit, ctx, %{code: "U#{n}", name: name})
      end

      {:ok, csv} = Records.export_csv(unit, ctx)
      csv = IO.iodata_to_binary(csv)

      assert csv =~ ~s|U0,"'=HYPERLINK(""x"")",|
      assert csv =~ "U1,'+1,"
      assert csv =~ "U2,'@SUM(A1),"
      assert csv =~ "U3,''=already,"
      assert csv =~ "U4,Plain,"
      assert csv =~ "U5,it's,"

      # Import the file back over the same records: every name stays as it was.
      {:ok, report} = Records.import_csv(unit, ctx, csv)
      assert report.failed == []

      {:ok, %{records: records}} = Records.list(unit, ctx, sort: [{"code", :asc}])
      assert Enum.map(records, & &1.name) == names
    end

    test "imports 200 rows with 3 bad ones: saves 197, reports the 3 by line", %{
      ctx: ctx,
      currency: currency
    } do
      bad = %{50 => "s1x", 120 => "TOOLONG", 180 => ""}

      lines =
        for n <- 1..200 do
          code = Map.get(bad, n, three_letters(n))
          "#{code},Currency #{n},2"
        end

      csv = Enum.join(["code,name,decimals" | lines], "\n")

      {:ok, preview} = Records.preview_csv(currency, ctx, csv)
      assert length(preview.rows) == 200

      assert preview.rows |> Enum.filter(&(&1.errors != [])) |> Enum.map(& &1.line) == [
               51,
               121,
               181
             ]

      # A constraint's message carries no Ash placeholders, and a pattern's
      # no regex: the field's description says what the format is.
      messages = for row <- preview.rows, error <- row.errors, do: error.message

      assert "is not in the expected format: ISO 4217 alphabetic code, three upper-case letters (SEK)." in messages
      refute Enum.any?(messages, &(&1 =~ "%{" or &1 =~ "~r/"))

      assert {:ok, %{count: 0}} = Records.list(currency, ctx)

      {:ok, report} = Records.import_csv(currency, ctx, csv)
      assert report.created == 197
      assert report.updated == 0
      assert Enum.map(report.failed, & &1.line) == [51, 121, 181]
      assert Enum.all?(report.failed, &(&1.errors != []))

      saved = for row <- report.failed, error <- row.errors, do: error.message
      assert "attribute code is required" in saved
      refute Enum.any?(saved, &(&1 =~ "%{" or &1 =~ "Bread Crumbs"))

      assert {:ok, %{count: 197}} = Records.list(currency, ctx)

      # The same file again updates the rows that exist.
      {:ok, again} = Records.import_csv(currency, ctx, csv)
      assert again.created == 0
      assert again.updated == 197
    end

    test "a row may reference a record an earlier row creates; one that failed fails too", %{
      ctx: ctx,
      unit: unit
    } do
      csv = """
      code,name,factor,base_unit_id
      KG,Kilogram,,
      G,Gram,0.001,KG
      ,Broken,,
      X,Child of broken,1,Y
      """

      {:ok, preview} = Records.preview_csv(unit, ctx, csv)
      assert preview.rows |> Enum.filter(&(&1.errors != [])) |> Enum.map(& &1.line) == [4, 5]

      {:ok, report} = Records.import_csv(unit, ctx, csv)
      assert report.created == 2
      assert [%{line: 4}, %{line: 5, errors: [%{field: "base_unit_id"}]}] = report.failed
    end

    test "a row of a resource without a lookup key is named by its list fields", %{
      ctx: ctx,
      currency: currency,
      unit: unit
    } do
      rates = Registry.get("finance.exchange_rate")
      {:ok, eur} = Records.create(currency, ctx, %{code: "EUR", name: "Euro"})
      {:ok, sek} = Records.create(currency, ctx, %{code: "SEK", name: "Krona"})

      {:ok, _} =
        Records.create(rates, ctx, %{
          base_currency_id: eur.id,
          quote_currency_id: sek.id,
          rate_date: ~D[2026-11-30],
          rate: "11.5"
        })

      {:ok, csv} = Records.export_csv(rates, ctx)
      {:ok, %{rows: [row]}} = Records.preview_csv(rates, ctx, IO.iodata_to_binary(csv))

      assert row.key == nil
      # References by their key column, not by id.
      assert row.label == "2026-11-30 · EUR · SEK"
      refute row.label =~ eur.id

      # A resource with a lookup key keeps the key as the label.
      {:ok, %{rows: [unit_row]}} = Records.preview_csv(unit, ctx, "code,name\nKG,Kilogram\n")
      assert unit_row.label == "KG"
    end

    test "a file with an unknown column is refused", %{ctx: ctx, currency: currency} do
      assert {:error, {:unknown_columns, ["colour"]}} =
               Records.preview_csv(currency, ctx, "code,colour\nSEK,blue\n")
    end

    # nimble_csv before 1.3.1 appended each quoted field with `++`, so a line
    # of empty quoted fields cost the square of its length (80,000 of them,
    # 240 KB, took about 15 s), in the LiveView process of the Resources page.
    test "a line of many empty quoted fields is read in linear time", %{
      ctx: ctx,
      currency: currency
    } do
      csv = String.duplicate(~s("",), 200_000) <> "\nSEK\n"

      {us, result} = :timer.tc(fn -> Records.preview_csv(currency, ctx, csv) end)

      assert {:error, {:unknown_columns, _}} = result
      assert us < 2_000_000, "took #{div(us, 1000)} ms"
    end
  end

  # AAA, AAB, …: distinct three-letter codes.
  defp three_letters(n) do
    [div(n, 676), rem(div(n, 26), 26), rem(n, 26)]
    |> Enum.map(&(?A + &1))
    |> to_string()
  end
end
