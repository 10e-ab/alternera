defmodule AlterneraProxyWeb.ResourcesJsonApiTest do
  @moduledoc """
  The JSON:API routes of resource packages (spec 069, T041): every row of
  the REST table in `contracts/surfaces.md`, on the finance package.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Resources.Records
  alias AlterneraProxy.Resources.Registry

  setup %{conn: conn} do
    tenant = create_tenant()
    admin = create_user(%{})
    create_membership(admin, tenant, "tenant_admin")

    %{
      tenant: tenant,
      admin: admin,
      ctx: %{tenant_id: tenant.id, actor: admin},
      conn: authed(conn, key_for(admin, tenant, :tenant_admin))
    }
  end

  defp key_for(user, tenant, role) do
    api_key = create_api_key(user, tenant, %{role: role})
    api_key.__metadata__[:plaintext_api_key]
  end

  defp authed(conn, key) do
    conn
    |> put_req_header("authorization", "Bearer #{key}")
    |> put_req_header("accept", "application/vnd.api+json")
    |> put_req_header("content-type", "application/vnd.api+json")
  end

  defp base(tenant, resource), do: "/api/json/tenants/#{tenant.id}/resources/finance/#{resource}"

  defp currency!(ctx, code, decimals \\ 2) do
    {:ok, record} =
      Records.create(Registry.get("finance.currency"), ctx, %{
        code: code,
        name: "Currency #{code}",
        decimals: decimals
      })

    record
  end

  describe "index" do
    setup %{ctx: ctx} do
      for {code, decimals} <- [{"SEK", 2}, {"EUR", 2}, {"JPY", 0}, {"NOK", 2}],
          do: currency!(ctx, code, decimals)

      :ok
    end

    test "lists the tenant's records with the type package.resource", %{
      conn: conn,
      tenant: tenant
    } do
      body = conn |> get(base(tenant, "currency")) |> json_response(200)

      assert length(body["data"]) == 4
      assert Enum.all?(body["data"], &(&1["type"] == "finance.currency"))
      refute Enum.any?(body["data"], &Map.has_key?(&1["attributes"], "tenant_id"))
    end

    test "filters, sorts and pages", %{conn: conn, tenant: tenant} do
      body = conn |> get(base(tenant, "currency") <> "?filter[code]=SEK") |> json_response(200)
      assert [%{"attributes" => %{"code" => "SEK"}}] = body["data"]

      body = conn |> get(base(tenant, "currency") <> "?sort=-code") |> json_response(200)
      assert Enum.map(body["data"], & &1["attributes"]["code"]) == ~w(SEK NOK JPY EUR)

      body =
        conn
        |> get(base(tenant, "currency") <> "?sort=code&page[limit]=2&page[offset]=1")
        |> json_response(200)

      assert Enum.map(body["data"], & &1["attributes"]["code"]) == ~w(JPY NOK)
    end

    test "another tenant's records are not listed", %{conn: conn} do
      other = create_tenant()
      admin = create_user(%{})
      create_membership(admin, other, "tenant_admin")
      currency!(%{tenant_id: other.id, actor: admin}, "DKK")

      conn = conn |> recycle() |> authed(key_for(admin, other, :tenant_admin))
      body = conn |> get(base(other, "currency")) |> json_response(200)
      assert Enum.map(body["data"], & &1["attributes"]["code"]) == ["DKK"]
    end
  end

  describe "get, post, patch, delete" do
    test "get answers the record, or 404", %{conn: conn, tenant: tenant, ctx: ctx} do
      sek = currency!(ctx, "SEK")

      body = conn |> get(base(tenant, "currency") <> "/#{sek.id}") |> json_response(200)
      assert body["data"]["attributes"]["code"] == "SEK"

      assert conn
             |> get(base(tenant, "currency") <> "/#{Ecto.UUID.generate()}")
             |> json_response(404)
    end

    # Validation errors answer 400, as on every other route of the proxy's
    # JSON:API (AshJsonApi's mapping of an invalid input).
    test "post creates (201), or answers 400 pointing at the field", %{conn: conn, tenant: tenant} do
      payload = fn attrs ->
        %{"data" => %{"type" => "finance.currency", "attributes" => attrs}}
      end

      body =
        conn
        |> post(base(tenant, "currency"), payload.(%{"code" => "SEK", "name" => "Krona"}))
        |> json_response(201)

      assert body["data"]["attributes"]["code"] == "SEK"

      body =
        conn
        |> post(base(tenant, "currency"), payload.(%{"code" => "sek", "name" => "Lower"}))
        |> json_response(400)

      assert Enum.any?(
               body["errors"],
               &(get_in(&1, ["source", "pointer"]) == "/data/attributes/code")
             )
    end

    test "patch updates (200), or 404, or 400", %{conn: conn, tenant: tenant, ctx: ctx} do
      sek = currency!(ctx, "SEK")

      payload = fn id, attrs ->
        %{"data" => %{"type" => "finance.currency", "id" => id, "attributes" => attrs}}
      end

      body =
        conn
        |> patch(
          base(tenant, "currency") <> "/#{sek.id}",
          payload.(sek.id, %{"name" => "Swedish krona"})
        )
        |> json_response(200)

      assert body["data"]["attributes"]["name"] == "Swedish krona"

      assert conn
             |> patch(
               base(tenant, "currency") <> "/#{sek.id}",
               payload.(sek.id, %{"decimals" => 9})
             )
             |> json_response(400)

      missing = Ecto.UUID.generate()

      assert conn
             |> patch(
               base(tenant, "currency") <> "/#{missing}",
               payload.(missing, %{"name" => "x"})
             )
             |> json_response(404)
    end

    # A delete answers 200 with the deleted record, as AshJsonApi does on every
    # route of the proxy.
    test "delete answers 200, or 409 while other records reference it", %{
      conn: conn,
      tenant: tenant,
      ctx: ctx
    } do
      unit = Registry.get("finance.unit_of_measure")
      {:ok, kg} = Records.create(unit, ctx, %{code: "KG", name: "Kilogram"})
      {:ok, g} = Records.create(unit, ctx, %{code: "G", name: "Gram", base_unit_id: kg.id})

      body = conn |> delete(base(tenant, "unit_of_measure") <> "/#{kg.id}") |> json_response(409)
      assert [%{"status" => "409", "code" => "referenced"} | _] = body["errors"]

      assert conn |> delete(base(tenant, "unit_of_measure") <> "/#{g.id}") |> json_response(200)
      assert conn |> delete(base(tenant, "unit_of_measure") <> "/#{kg.id}") |> json_response(200)
    end
  end

  describe "a reference to another tenant" do
    test "post naming another tenant's record answers 400 on the field", %{
      conn: conn,
      tenant: tenant
    } do
      other = create_tenant()

      {:ok, theirs} =
        Records.create(
          Registry.get("finance.unit_of_measure"),
          %{tenant_id: other.id, actor: %{system: true}},
          %{code: "KG", name: "Theirs"}
        )

      body =
        conn
        |> post(base(tenant, "unit_of_measure"), %{
          "data" => %{
            "type" => "finance.unit_of_measure",
            "attributes" => %{"code" => "G", "name" => "Gram", "base_unit_id" => theirs.id}
          }
        })
        |> json_response(400)

      assert Enum.any?(
               body["errors"],
               &(get_in(&1, ["source", "pointer"]) == "/data/attributes/base_unit_id")
             )
    end
  end

  describe "the API browser" do
    test "fills in the tenant of the page that opened it", %{tenant: tenant} do
      tenant_example = fn referer ->
        spec =
          build_conn()
          |> put_req_header("referer", referer)
          |> get("/api/json/open_api")
          |> json_response(200)

        get_in(spec, [
          "paths",
          "/tenants/{tenant_id}/resources/finance/currency",
          "get",
          "parameters",
          Access.filter(&(&1["name"] == "tenant_id")),
          "example"
        ])
      end

      assert tenant_example.("http://localhost/api/json/swaggerui?tenant_id=#{tenant.id}") == [
               tenant.id
             ]

      assert tenant_example.("http://localhost/api/json/swaggerui?tenant_id=x'") == [nil]
      assert tenant_example.("http://localhost/api/json/swaggerui") == [nil]
    end
  end

  describe "references by code" do
    setup %{ctx: ctx} do
      for code <- ~w(EUR SEK), do: currency!(ctx, code)
      :ok
    end

    test "a rate is written and read with its currencies' codes, never their ids", %{
      conn: conn,
      tenant: tenant
    } do
      post_rate = fn attributes ->
        post(conn, base(tenant, "exchange_rate"), %{
          "data" => %{"type" => "finance.exchange_rate", "attributes" => attributes}
        })
      end

      attributes = %{
        "base_currency_code" => "EUR",
        "quote_currency_code" => "SEK",
        "rate" => "11.4",
        "rate_date" => "2026-11-24"
      }

      %{"data" => %{"id" => id, "attributes" => created}} =
        attributes |> post_rate.() |> json_response(201)

      assert %{"base_currency_code" => "EUR", "quote_currency_code" => "SEK"} = created
      refute Map.has_key?(created, "base_currency_id")

      %{"data" => [%{"id" => ^id, "attributes" => listed} | _], "meta" => _} =
        conn
        |> get(base(tenant, "exchange_rate") <> "?filter[quote_currency_code]=SEK")
        |> json_response(200)

      assert listed["base_currency_code"] == "EUR"
      refute Map.has_key?(listed, "quote_currency_id")

      body =
        attributes |> Map.put("quote_currency_code", "GBP") |> post_rate.() |> json_response(400)

      assert Enum.any?(
               body["errors"],
               &(get_in(&1, ["source", "pointer"]) == "/data/attributes/quote_currency_code")
             )

      %{"paths" => _, "components" => %{"schemas" => schemas}} =
        conn |> get("/api/json/open_api") |> json_response(200)

      refute schemas |> Jason.encode!() |> String.contains?("base_currency_id")
    end
  end

  describe "access" do
    test "a key of another tenant gets 403", %{conn: conn, tenant: tenant} do
      other = create_tenant()
      stranger = create_user(%{})
      create_membership(stranger, other, "tenant_admin")

      conn = conn |> recycle() |> authed(key_for(stranger, other, :tenant_admin))
      assert conn |> get(base(tenant, "currency")) |> json_response(403)
    end

    test "a key below tenant_admin reads but cannot write", %{conn: conn, tenant: tenant} do
      viewer = create_user(%{})
      create_membership(viewer, tenant, "log_viewer")
      conn = conn |> recycle() |> authed(key_for(viewer, tenant, :log_viewer))

      assert conn |> get(base(tenant, "currency")) |> json_response(200)

      assert conn
             |> post(base(tenant, "currency"), %{
               "data" => %{
                 "type" => "finance.currency",
                 "attributes" => %{"code" => "SEK", "name" => "Krona"}
               }
             })
             |> json_response(403)
    end

    test "with the feature off the routes answer 404 and leave the OpenAPI document", %{
      conn: conn,
      tenant: tenant
    } do
      spec = build_conn() |> get("/api/json/open_api") |> json_response(200)
      assert Map.has_key?(spec["paths"], "/tenants/{tenant_id}/resources/finance/currency")

      features = Map.new(Licensing.configured_features())
      Licensing.put_test_override(:features, Map.put(features, :resources, false))

      assert conn |> get(base(tenant, "currency")) |> json_response(404)

      spec = build_conn() |> get("/api/json/open_api") |> json_response(200)
      refute Enum.any?(Map.keys(spec["paths"]), &String.contains?(&1, "/resources/"))
    end
  end

  describe "generic actions" do
    setup %{ctx: ctx} do
      for code <- ~w(EUR SEK USD), do: currency!(ctx, code)
      :ok
    end

    test "POST record_rates stores a day, GET convert, rate and history read it", %{
      conn: conn,
      tenant: tenant
    } do
      body =
        conn
        |> post(base(tenant, "exchange_rate") <> "/record_rates", %{
          "data" => %{
            "base" => "EUR",
            "date" => "2026-11-24",
            "rates" => %{"SEK" => "11.5", "USD" => "1.15"},
            "source" => "api test"
          }
        })
        |> json_response(201)

      assert %{"stored" => 2, "skipped" => [], "base" => "EUR"} = body

      body =
        conn
        |> get(base(tenant, "exchange_rate") <> "/convert?amount=100&from=SEK&to=USD")
        |> json_response(200)

      assert %{"result" => "10.00", "rate_date" => "2026-11-24", "via" => "EUR"} = body

      body =
        conn
        |> get(base(tenant, "exchange_rate") <> "/rate?from=EUR&to=SEK&date=2026-11-25")
        |> json_response(200)

      assert %{"rate" => "11.5", "rate_date" => "2026-11-24", "via" => nil} = body

      body =
        conn
        |> get(
          base(tenant, "exchange_rate") <>
            "/history?from=EUR&to=USD&since=2026-11-01&until=2026-11-30"
        )
        |> json_response(200)

      assert %{"rates" => [%{"rate_date" => "2026-11-24", "rate" => "1.15"}]} = body

      body =
        conn
        |> get(base(tenant, "unit_of_measure") <> "/convert?amount=1&from=KG&to=G")
        |> json_response(400)

      assert inspect(body["errors"]) =~ "There is no unit KG"
    end
  end
end
