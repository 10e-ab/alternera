defmodule Alternera.Search.QueryBuilderCallerTest do
  @moduledoc """
  Searching HTTP exchanges by who the client was (`Proxy.RecordedClient`):
  the advanced `client`, `usage_plan` and `usage_plan_id` fields, the
  simple form's Client filter for the results and the timeline, and the
  tree's client and plan levels.
  """

  use Alternera.DataCase, async: true

  import Ecto.Query
  import Alternera.TestHelpers

  alias Alternera.Accounts.UsagePlan
  alias Alternera.Proxy.HttpExchange
  alias Alternera.Proxy.TrafficQuery
  alias Alternera.Repo
  alias Alternera.Search.QueryBuilder
  alias AlterneraWeb.Search.Targets.HttpExchanges

  @user_a "0192f3a0-0000-7000-8000-000000000001"
  @user_b "0192f3a0-0000-7000-8000-000000000002"
  @user_c "0192f3a0-0000-7000-8000-000000000003"
  @issuer "0192f3a0-0000-7000-8000-0000000000aa"

  setup do
    tenant = create_tenant()
    gold = plan!(tenant, "Gold partners")
    free = plan!(tenant, "Free tier")

    seed(tenant, "partner-a", %{
      client_ref: "client:" <> @user_a,
      client_name: "Partner A",
      usage_plan_id: gold.id
    })

    seed(tenant, "partner-b", %{
      client_ref: "client:" <> @user_b,
      client_name: "Partner B",
      usage_plan_id: free.id
    })

    seed(tenant, "token", %{
      client_ref: "subject:#{@issuer}:svc-reports",
      client_name: "svc-reports"
    })

    # A client with no display name: a key and no name.
    seed(tenant, "nameless", %{client_ref: "client:" <> @user_c})

    seed(tenant, "anonymous", %{usage_plan_id: free.id})
    seed(tenant, "untracked", %{})

    %{tenant: tenant, gold: gold, free: free}
  end

  @all ~w(anonymous nameless partner-a partner-b token untracked)

  describe "the client field" do
    test "contains matches the name or the key", %{tenant: tenant} do
      assert matching(tenant, "client", "contains", "partner") == ~w(partner-a partner-b)
      assert matching(tenant, "client", "contains", @user_b) == ["partner-b"]
      assert matching(tenant, "client", "contains", "subject:#{@issuer}") == ["token"]
    end

    test "eq matches the whole name or the whole key", %{tenant: tenant} do
      assert matching(tenant, "client", "eq", "Partner A") == ["partner-a"]
      assert matching(tenant, "client", "eq", "client:" <> @user_a) == ["partner-a"]
      assert matching(tenant, "client", "eq", "Partner") == []
    end

    test "negated, it keeps the requests of no client", %{tenant: tenant} do
      assert matching(tenant, "client", "not_contains", "partner") ==
               ~w(anonymous nameless token untracked)

      assert matching(tenant, "client", "eq", "Partner A", true) ==
               ~w(anonymous nameless partner-b token untracked)

      # A client with a key and no name is matched by its key, and kept
      # by a negation that does not name it.
      assert matching(tenant, "client", "eq", "client:" <> @user_c) == ["nameless"]

      assert matching(tenant, "client", "not_eq", "client:" <> @user_c) ==
               ~w(anonymous partner-a partner-b token untracked)
    end
  end

  describe "the usage plan fields" do
    test "usage_plan matches the plan's current name", %{tenant: tenant, free: free} do
      assert matching(tenant, "usage_plan", "eq", "Free tier") == ~w(anonymous partner-b)
      assert matching(tenant, "usage_plan", "contains", "gold") == ["partner-a"]

      # A rename shows on every row the plan counted.
      free
      |> Ash.Changeset.for_update(:update, %{name: "Starter"}, tenant: tenant.id)
      |> Ash.update!(authorize?: false)

      assert matching(tenant, "usage_plan", "eq", "Starter") == ~w(anonymous partner-b)
    end

    test "negated, it keeps the requests counted against no plan", %{tenant: tenant} do
      assert matching(tenant, "usage_plan", "not_contains", "gold") ==
               ~w(anonymous nameless partner-b token untracked)
    end

    test "usage_plan_id matches the id, whole or in part", %{tenant: tenant, gold: gold} do
      assert matching(tenant, "usage_plan_id", "eq", gold.id) == ["partner-a"]

      # A value that is not a uuid matches nothing, and every row negated.
      assert matching(tenant, "usage_plan_id", "eq", "not-a-uuid") == []
      assert matching(tenant, "usage_plan_id", "not_eq", "not-a-uuid") == @all

      assert matching(tenant, "usage_plan_id", "contains", String.slice(gold.id, 0, 13)) ==
               ["partner-a"]
    end

    test "the fields are offered by name" do
      fields = Alternera.Search.Fields.HttpExchange.supported_fields()
      assert %{label: "Client"} = fields["client"]
      assert %{label: "Usage Plan"} = fields["usage_plan"]
      assert %{label: "Usage Plan ID"} = fields["usage_plan_id"]
    end
  end

  describe "the simple Client filter" do
    test "terms split by | match the name or the key", %{tenant: tenant} do
      assert HttpExchange
             |> Ash.Query.new()
             |> QueryBuilder.apply_client_filter("partner a|svc-")
             |> slugs(tenant) == ~w(partner-a token)

      assert HttpExchange
             |> Ash.Query.new()
             |> QueryBuilder.apply_client_filter("")
             |> slugs(tenant) == @all
    end

    # The timeline's Ecto filter mirrors QueryBuilder.apply_client_filter/2;
    # this keeps the two copies from drifting apart.
    test "the timeline counts the same rows as the results", %{tenant: tenant} do
      base = from(e in "http_exchanges", where: e.tenant_id == ^Ecto.UUID.dump!(tenant.id))

      for terms <- [
            "partner a|svc-",
            "partner",
            "Partner A",
            "client:" <> @user_c,
            "subject:#{@issuer}",
            " | ",
            "nobody"
          ] do
        results =
          HttpExchange
          |> Ash.Query.new()
          |> QueryBuilder.apply_client_filter(terms)
          |> slugs(tenant)

        {:ok, query} = HttpExchanges.simple_timeline_ecto(base, %{"client" => terms}, nil)

        timeline =
          query
          |> select([e], e.url)
          |> Repo.all()
          |> Enum.map(&(&1 |> String.split("/") |> List.last()))
          |> Enum.sort()

        assert timeline == results, "terms #{inspect(terms)}"
      end
    end
  end

  describe "the tree's client and plan levels" do
    test "group by the recorded name and the plan's current name", %{
      tenant: tenant,
      gold: gold
    } do
      rows =
        HttpExchange
        |> Ash.Query.new()
        |> TrafficQuery.all_history("test assertion: every seeded row")
        |> Ash.read!(authorize?: false, tenant: tenant.id)
        |> HttpExchanges.prepare_rows(tenant.id)
        |> Map.new(&{&1.url |> String.split("/") |> List.last(), &1})

      group = fn key, slug -> HttpExchanges.tree_group_value(key, rows[slug]) end

      assert group.("client", "partner-a") == "Partner A"
      assert group.("client", "token") == "svc-reports"
      assert group.("client", "anonymous") == "(not signed in)"
      assert group.("plan", "partner-a") == "Gold partners"
      assert group.("plan", "anonymous") == "Free tier"
      assert group.("plan", "token") == "(no plan)"

      # A plan deleted since still shows the rows it counted.
      Ash.destroy!(gold, authorize?: false, tenant: tenant.id)
      [row] = HttpExchanges.prepare_rows([rows["partner-a"]], tenant.id)
      assert HttpExchanges.tree_group_value("plan", row) == "(deleted plan)"

      assert "client" in HttpExchanges.tree_dimensions()
      assert "plan" in HttpExchanges.tree_dimensions()
    end

    test "a row recorded with only a key groups by its key" do
      assert HttpExchanges.tree_group_value("client", %{
               client_ref: "client:" <> @user_a,
               client_name: nil
             }) == "client:" <> @user_a
    end
  end

  defp plan!(tenant, name) do
    UsagePlan
    |> Ash.Changeset.for_create(
      :create,
      %{tenant_id: tenant.id, name: name, rate_requests: 10, rate_per_seconds: 1},
      tenant: tenant.id
    )
    |> Ash.create!(authorize?: false)
  end

  defp seed(tenant, slug, extra) do
    HttpExchange
    |> Ash.Changeset.for_create(
      :create,
      Map.merge(
        %{
          tenant_id: tenant.id,
          method: "GET",
          url: "https://example.com/#{slug}",
          status_code: 200,
          requested_at: DateTime.utc_now(),
          response_time_us: 1_000,
          client_ip: "127.0.0.1"
        },
        extra
      )
    )
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  defp slugs(query, tenant) do
    query
    |> TrafficQuery.all_history("test assertion: every seeded row")
    |> Ash.read!(authorize?: false, tenant: tenant.id)
    |> Enum.map(&(&1.url |> String.split("/") |> List.last()))
    |> Enum.sort()
  end

  defp matching(tenant, field, operator, value, not_flag \\ false) do
    query = %{
      "combinator" => "and",
      "conditions" => [
        %{
          "field" => field,
          "operator" => operator,
          "value" => value,
          "enabled" => true,
          "not" => not_flag
        }
      ]
    }

    {:ok, built} =
      QueryBuilder.build_query(QueryBuilder.search_stored_values(HttpExchange), query)

    slugs(built, tenant)
  end
end
