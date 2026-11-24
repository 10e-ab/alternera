defmodule AlterneraProxy.Resources.QueryTest do
  @moduledoc "`Resources.Query`, the simple and the advanced search, on the finance package."

  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Resources.Query
  alias AlterneraProxy.Resources.Records
  alias AlterneraProxy.Resources.Registry

  setup do
    tenant = create_tenant()
    admin = create_user(%{})
    create_membership(admin, tenant, "tenant_admin")
    ctx = %{tenant_id: tenant.id, actor: admin}
    vat = Registry.get("finance.vat_code")

    for {code, description, rate, country, valid_from} <- [
          {"SE25", "Standard", "25", "SE", ~D[1990-07-01]},
          {"SE12", "Food", "12", "SE", ~D[1992-01-01]},
          {"SE6", nil, "6", "SE", nil},
          {"NO25", "Standard", "25", "NO", ~D[2005-01-01]}
        ] do
      {:ok, _} =
        Records.create(vat, ctx, %{
          code: code,
          description: description,
          rate: rate,
          country_code: country,
          valid_from: valid_from
        })
    end

    %{ctx: ctx, vat: vat}
  end

  defp codes(vat, ctx, where) do
    {:ok, %{records: records}} = Records.list(vat, ctx, where: where)
    Enum.map(records, & &1.code)
  end

  defp query(conditions, extra \\ %{}) do
    Map.merge(%{"combinator" => "and", "conditions" => conditions, "groups" => []}, extra)
  end

  defp condition(field, operator, value),
    do: %{"field" => field, "operator" => operator, "value" => value}

  test "each field's kind picks its operators and value widget", %{vat: vat} do
    fields = Query.fields(vat)

    assert %{type: :string, operators: ["contains" | _]} = fields["code"]
    assert %{type: :string, operators: ~w(eq not_eq gt gte lt lte)} = fields["rate"]
    assert %{operators: ~w(eq not_eq gt gte lt lte)} = fields["valid_from"]
    assert fields["code"].label == "Code"
    refute Map.has_key?(fields, "tenant_id")
    assert Query.search_type(vat) == "resource:finance.vat_code"
    assert Query.default_search_in(vat) == ~w(code country_code)
  end

  describe "compile/3" do
    test "compares a number and a date, and OR-s a group", %{vat: vat, ctx: ctx} do
      {:ok, where} = Query.compile(vat, ctx, query([condition("rate", "gte", "12")]))
      assert codes(vat, ctx, where) == ~w(NO25 SE12 SE25)

      {:ok, where} =
        Query.compile(
          vat,
          ctx,
          query([condition("valid_from", "lt", "1991-01-01"), condition("code", "eq", "SE6")], %{
            "combinator" => "or"
          })
        )

      assert codes(vat, ctx, where) == ~w(SE25 SE6)
    end

    test "nests groups and honours NOT", %{vat: vat, ctx: ctx} do
      structure =
        query([condition("country_code", "eq", "SE")], %{
          "groups" => [
            %{
              "combinator" => "or",
              "not" => true,
              "conditions" => [condition("rate", "eq", "25"), condition("rate", "eq", "6")],
              "groups" => []
            }
          ]
        })

      {:ok, where} = Query.compile(vat, ctx, structure)
      assert codes(vat, ctx, where) == ["SE12"]
    end

    test "text operators ignore case, and not_contains keeps the empty values", %{
      vat: vat,
      ctx: ctx
    } do
      {:ok, where} =
        Query.compile(vat, ctx, query([condition("description", "starts_with", "STAN")]))

      assert codes(vat, ctx, where) == ~w(NO25 SE25)

      {:ok, where} =
        Query.compile(vat, ctx, query([condition("description", "not_contains", "stan")]))

      assert codes(vat, ctx, where) == ~w(SE12 SE6)

      {:ok, where} = Query.compile(vat, ctx, query([condition("description", "not_eq", "Food")]))
      assert codes(vat, ctx, where) == ~w(NO25 SE25 SE6)
    end

    test "skips a disabled condition and one without a value", %{vat: vat, ctx: ctx} do
      structure =
        query([
          Map.put(condition("code", "eq", "SE6"), "enabled", false),
          condition("rate", "gt", "")
        ])

      assert {:ok, nil} = Query.compile(vat, ctx, structure)
    end

    test "names each condition it cannot use", %{vat: vat, ctx: ctx} do
      structure =
        query([
          condition("rate", "gt", "lots"),
          condition("valid_from", "contains", "2020"),
          condition("tenant_id", "eq", "x")
        ])

      assert {:error, [rate, valid_from, tenant]} = Query.compile(vat, ctx, structure)
      assert rate =~ "Rate"
      assert valid_from =~ "cannot be searched with"
      assert tenant =~ "not a field"
    end
  end

  describe "simple/4" do
    test "looks for the text in the chosen columns", %{vat: vat, ctx: ctx} do
      {:ok, where} = Query.simple(vat, ctx, "se", Query.default_search_in(vat))
      assert codes(vat, ctx, where) == ~w(SE12 SE25 SE6)

      {:ok, where} = Query.simple(vat, ctx, "25", ["rate", "description"])
      assert codes(vat, ctx, where) == ~w(NO25 SE25)
    end

    test "a text no column can read matches nothing, a blank text everything", %{
      vat: vat,
      ctx: ctx
    } do
      {:ok, where} = Query.simple(vat, ctx, "lots", ["rate", "valid_from"])
      assert codes(vat, ctx, where) == []

      assert {:ok, nil} = Query.simple(vat, ctx, "  ", ["code"])
    end
  end
end
