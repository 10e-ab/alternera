defmodule AlterneraProxy.Repo.Migrations.BackfillTestHostPatternTest do
  @moduledoc """
  The data migration that sets `tests.host_pattern` on every row from the
  conditions, replacing any legacy value
  (`priv/repo/migrations/20261009150000_backfill_test_host_pattern.exs`):
  a `host` condition (`equals`, `wildcard`, `regex`) gives its pattern, else
  a `url` condition with a literal operator gives its host (with a port that
  is not the default), else the test is left as any host; disabled
  conditions are not read; `down` clears the column.

  Conditions are written with raw SQL, as the migration found them.
  """
  # async: false — the backfill reads every row of `tests`.
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Repo
  alias AlterneraProxy.Testing.Test

  Code.require_file("priv/repo/migrations/20261009150000_backfill_test_host_pattern.exs")
  @migration AlterneraProxy.Repo.Migrations.BackfillTestHostPattern

  setup do
    {:ok, tenant: create_tenant()}
  end

  defp test_with(tenant, conditions) do
    test =
      Test
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "backfill #{System.unique_integer([:positive])}",
          type: :mock,
          status_code: 200,
          conditions: %{"0" => %{"type" => "method", "value" => "GET"}}
        },
        authorize?: false
      )
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    Repo.query!("UPDATE tests SET conditions = $1, host_pattern = NULL WHERE id = $2", [
      conditions,
      Ecto.UUID.dump!(test.id)
    ])

    test.id
  end

  defp host_pattern(id) do
    %{rows: [[pattern]]} =
      Repo.query!("SELECT host_pattern FROM tests WHERE id = $1", [Ecto.UUID.dump!(id)])

    pattern
  end

  defp backfilled(tenant, conditions) do
    id = test_with(tenant, conditions)
    @migration.backfill(Repo)
    host_pattern(id)
  end

  defp host(operator, value), do: %{"type" => "host", "operator" => operator, "value" => value}

  defp url(operator, pattern),
    do: %{"type" => "url", "operator" => operator, "pattern" => pattern}

  describe "a host condition" do
    test "equals gives its host", %{tenant: tenant} do
      assert backfilled(tenant, %{"0" => host("equals", "API.Example.com")}) == "api.example.com"
    end

    test "wildcard gives the suffix or the glob", %{tenant: tenant} do
      assert backfilled(tenant, %{"0" => host("wildcard", "*.example.com")}) == "*.example.com"

      assert backfilled(tenant, %{"0" => host("matches", "api-*.example.com")}) ==
               "api-*.example.com"
    end

    test "regex gives a ^ expression and leaves an unanchored one alone", %{tenant: tenant} do
      assert backfilled(tenant, %{"0" => host("regex", "^api\\d+\\.example\\.com$")}) ==
               "^api\\d+\\.example\\.com$"

      # `example` would parse as the exact host `example`, but the regex
      # matches api.example.com: lifting it would narrow the test.
      assert backfilled(tenant, %{"0" => host("regex", "example")}) == nil
    end

    test "the editor's pattern key is read", %{tenant: tenant} do
      condition = %{"type" => "host", "operator" => "matches", "pattern" => "*.example.com"}
      assert backfilled(tenant, [condition]) == "*.example.com"
    end

    test "wins over a url condition", %{tenant: tenant} do
      conditions = [
        url("equals", "https://other.example.org/x"),
        host("equals", "api.example.com")
      ]

      assert backfilled(tenant, conditions) == "api.example.com"
    end
  end

  describe "a url condition" do
    test "equals, equals_without_query and starts_with give the host", %{tenant: tenant} do
      assert backfilled(tenant, [url("equals", "https://api.example.com/users?id=1")]) ==
               "api.example.com"

      # A port other than the scheme's default is kept: the condition pins it.
      assert backfilled(tenant, [url("equals_without_query", "http://API.example.com:8080/x")]) ==
               "api.example.com:8080"

      assert backfilled(tenant, [url("equals", "https://api.example.com:443/x")]) ==
               "api.example.com"

      assert backfilled(tenant, [url("starts_with", "https://api.example.com/v1/")]) ==
               "api.example.com"
    end

    test "starts_with without a path is a prefix of other hosts", %{tenant: tenant} do
      assert backfilled(tenant, [url("starts_with", "https://api.example.com")]) == nil
    end

    test "wildcard, regex and contains leave it as any host", %{tenant: tenant} do
      assert backfilled(tenant, [url("wildcard", "https://*.example.com/*")]) == nil
      assert backfilled(tenant, [url("regex", "^https://api\\.example\\.com/")]) == nil
      assert backfilled(tenant, [url("contains", "https://api.example.com/")]) == nil
    end
  end

  test "neither leaves any host, and says so", %{tenant: tenant} do
    id =
      test_with(tenant, %{"0" => %{"type" => "path", "operator" => "equals", "pattern" => "/x"}})

    Logger.put_module_level(@migration, :info)
    on_exit(fn -> Logger.delete_module_level(@migration) end)

    log = ExUnit.CaptureLog.capture_log([level: :info], fn -> @migration.backfill(Repo) end)

    assert host_pattern(id) == nil
    assert log =~ "test #{id} left as any host"
  end

  test "disabled, negated and variable conditions are not read", %{tenant: tenant} do
    conditions = %{
      "0" => Map.put(host("equals", "disabled.example.com"), "enabled", false),
      "1" => Map.put(host("equals", "negated.example.com"), "negate", true),
      "2" => host("equals", "{{HOST}}"),
      "3" => url("equals", "https://live.example.com/")
    }

    assert backfilled(tenant, conditions) == "live.example.com"
  end

  test "an index-keyed map is read in key order", %{tenant: tenant} do
    conditions = %{
      "10" => host("equals", "second.example.com"),
      "2" => host("equals", "first.example.com")
    }

    assert backfilled(tenant, conditions) == "first.example.com"
  end

  describe "a legacy value from the 2025 host-pattern column" do
    defp set_legacy(id, value) do
      Repo.query!("UPDATE tests SET host_pattern = $1 WHERE id = $2", [
        value,
        Ecto.UUID.dump!(id)
      ])
    end

    test "is cleared when the conditions name no host, and counted", %{tenant: tenant} do
      id = test_with(tenant, %{"0" => %{"type" => "method", "value" => "GET"}})
      set_legacy(id, "legacy.example.com")

      assert %{legacy_replaced: replaced} = @migration.backfill(Repo)
      assert replaced >= 1
      assert host_pattern(id) == nil
    end

    test "is replaced by what the conditions name", %{tenant: tenant} do
      id = test_with(tenant, [host("equals", "api.example.com")])
      set_legacy(id, "*.legacy.example.com")

      @migration.backfill(Repo)
      assert host_pattern(id) == "api.example.com"
    end
  end

  test "running it again changes nothing", %{tenant: tenant} do
    exact = test_with(tenant, [host("equals", "api.example.com")])
    from_url = test_with(tenant, [url("equals", "https://other.example.com/path")])
    any = test_with(tenant, %{"0" => %{"type" => "method", "value" => "GET"}})

    @migration.backfill(Repo)
    first = Enum.map([exact, from_url, any], &host_pattern/1)

    @migration.backfill(Repo)
    assert Enum.map([exact, from_url, any], &host_pattern/1) == first
    assert first == ["api.example.com", "other.example.com", nil]
  end

  test "down clears the column", %{tenant: tenant} do
    id = test_with(tenant, [host("equals", "api.example.com")])
    @migration.backfill(Repo)
    assert host_pattern(id) == "api.example.com"

    Enum.each(@migration.statements(:down), &Repo.query!/1)
    assert host_pattern(id) == nil
  end
end
