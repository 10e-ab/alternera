defmodule AlterneraProxyWeb.ObservatoryLiveLinkTest do
  @moduledoc """
  Unit tests for the pure URL/time-window helpers in ObservatoryLive that
  build the "Filter HTTP exchanges by this run" deep link. Exercising them
  directly (not via a full LiveView mount) keeps the tests fast and pins
  the URL shape so it doesn't silently drift.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.Search.QueryBuilder
  alias AlterneraProxy.Search.QueryEncoder
  alias AlterneraProxyWeb.ObservatoryLive.ExchangeLink

  @run %{
    id: "1234abcd-0000-0000-0000-000000000000",
    started_at: ~U[2026-04-18 09:00:00Z],
    finished_at: ~U[2026-04-18 09:05:30Z]
  }

  describe "exchange_filter_path/4" do
    test "produces a /search URL with advanced search + tenant + time range" do
      url =
        ExchangeLink.build(
          @run,
          "tenant-uuid",
          "UTC",
          "x-load-test-run-id"
        )

      assert String.starts_with?(url, "/search?")
      query = url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

      assert query["tenant_id"] == "tenant-uuid"
      assert query["search_tab"] == "advanced"
      assert query["row_limit"] == "1000"
      assert query["time_range"] == "custom"
      assert query["date_from"] == "2026-04-18T08:59:55"
      assert query["date_to"] == "2026-04-18T09:05:35"
      assert query["advanced_query"] != nil
    end

    test "a load-test run links through the dedicated Load Test Run ID field" do
      url =
        ExchangeLink.build(
          @run,
          "tenant-uuid",
          "UTC",
          "x-load-test-run-id"
        )

      assert [condition, warmup] = decoded_conditions(url)
      assert condition["field"] == "load_test_run_id"
      assert condition["operator"] == "eq"
      assert condition["value"] == @run.id

      # The warmup carries the run's id too; its cold starts are left out,
      # in a row of its own the Search page can switch off.
      assert %{
               "field" => "load_test_scenario",
               "operator" => "not_contains",
               "value" => "warmup",
               "enabled" => true
             } = warmup
    end

    test "a header with no dedicated field keeps the generic headers eq {key, value} form" do
      url = ExchangeLink.build(@run, "tenant-uuid", "UTC", "x-test-run-id")

      assert [condition] = decoded_conditions(url)
      assert condition["field"] == "headers"
      assert condition["operator"] == "eq"
      assert condition["value"]["key"] == "x-test-run-id"
      assert condition["value"]["value"] == @run.id
    end

    test "both forms are conditions the search page actually accepts" do
      for header <- ["x-load-test-run-id", "x-test-run-id"] do
        conditions = decoded_conditions(ExchangeLink.build(@run, "t", "UTC", header))

        assert {:ok, :valid} =
                 QueryBuilder.validate_query(%{
                   "combinator" => "and",
                   "conditions" => conditions
                 })
      end
    end

    test "omits tenant_id when caller passes nil (link is rendered disabled instead)" do
      url =
        ExchangeLink.build(
          @run,
          nil,
          "UTC",
          "x-test-run-id"
        )

      query = url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
      refute Map.has_key?(query, "tenant_id")
    end

    test "omits tenant_id when caller passes empty string" do
      url = ExchangeLink.build(@run, "", "UTC", "x-test-run-id")
      query = url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
      refute Map.has_key?(query, "tenant_id")
    end
  end

  describe "build/6 scenario and errors_only" do
    test "a scenario link matches the scenario name in place of the warmup row" do
      url = ExchangeLink.build(@run, "t", "UTC", "x-load-test-run-id", nil, scenario: "Overload")

      assert [%{"field" => "load_test_run_id"}, scenario] = decoded_conditions(url)

      assert %{"field" => "load_test_scenario", "operator" => "eq", "value" => "Overload"} =
               scenario

      assert decoded_query(url)["groups"] == []
    end

    test "errors_only adds an or-group of non-2xx status and an unfinished exchange" do
      url =
        ExchangeLink.build(@run, "t", "UTC", "x-load-test-run-id", nil,
          scenario: "Light load",
          errors_only: true
        )

      query = decoded_query(url)
      assert [%{"combinator" => "or", "conditions" => [status, termination]}] = query["groups"]
      assert %{"field" => "status_code", "operator" => "gte", "value" => "300"} = status

      assert %{"field" => "termination", "operator" => "not_eq", "value" => "completed"} =
               termination

      assert {:ok, :valid} = QueryBuilder.validate_query(query)
    end

    test "errors_only on the whole run keeps the warmup row" do
      url = ExchangeLink.build(@run, "t", "UTC", "x-load-test-run-id", nil, errors_only: true)

      assert [_run, %{"id" => "warmup-filter"}] = decoded_conditions(url)
      assert [_errors] = decoded_query(url)["groups"]
    end
  end

  defp decoded_conditions(url), do: decoded_query(url)["conditions"]

  defp decoded_query(url) do
    encoded =
      url
      |> URI.parse()
      |> Map.fetch!(:query)
      |> URI.decode_query()
      |> Map.fetch!("advanced_query")

    {:ok, query} = QueryEncoder.decode(encoded)
    query
  end

  describe "time_range_params/2" do
    test "brackets run.started_at/finished_at with 5s padding on each side" do
      params = ExchangeLink.time_range_params(@run, "UTC") |> Map.new()

      assert params["time_range"] == "custom"
      assert params["date_from"] == "2026-04-18T08:59:55"
      assert params["date_to"] == "2026-04-18T09:05:35"
    end

    test "uses 'now' as upper bound when run is in-flight (finished_at nil)" do
      run = %{@run | finished_at: nil}
      params = ExchangeLink.time_range_params(run, "UTC") |> Map.new()

      assert params["time_range"] == "custom"
      assert params["date_from"] == "2026-04-18T08:59:55"
      # date_to should be set (to "now" + 5s); we can't assert an exact value
      # but it must be present and syntactically correct.
      assert is_binary(params["date_to"])
      assert Regex.match?(~r/^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}$/, params["date_to"])
    end

    test "falls back to blank time_range when started_at is missing" do
      run = %{@run | started_at: nil, finished_at: nil}
      params = ExchangeLink.time_range_params(run, "UTC") |> Map.new()

      assert params == %{"time_range" => ""}
    end
  end

  # The link keeps the range the reader chose on the Observatory, and only
  # brackets the run when that range misses it.
  describe "the linking page's own range" do
    defp time_params(url) do
      url
      |> URI.parse()
      |> Map.fetch!(:query)
      |> URI.decode_query()
      |> Map.take(~w(time_range time_at date_from date_to))
    end

    test "is kept when it holds the run" do
      current = %{params: [{"time_range", "60"}], from: ~U[2026-04-18 08:30:00Z], to: nil}

      assert time_params(ExchangeLink.build(@run, "t", "UTC", "x-load-test-run-id", current)) ==
               %{"time_range" => "60"}
    end

    test "is kept with its anchor, and a custom range with its dates" do
      anchored = %{
        params: [{"time_range", "1d"}, {"time_at", "2026-04-18"}],
        from: ~U[2026-04-18 00:00:00Z],
        to: ~U[2026-04-19 00:00:00Z]
      }

      assert time_params(ExchangeLink.build(@run, "t", "UTC", "x-load-test-run-id", anchored)) ==
               %{"time_range" => "1d", "time_at" => "2026-04-18"}

      custom = %{
        params: [
          {"time_range", "custom"},
          {"date_from", "2026-04-18T08:00"},
          {"date_to", "2026-04-18T10:00"}
        ],
        from: ~U[2026-04-18 08:00:00Z],
        to: ~U[2026-04-18 10:00:00Z]
      }

      assert time_params(ExchangeLink.build(@run, "t", "UTC", "x-load-test-run-id", custom)) ==
               %{
                 "time_range" => "custom",
                 "date_from" => "2026-04-18T08:00",
                 "date_to" => "2026-04-18T10:00"
               }
    end

    test "is replaced by the run's window when it misses the start or the end" do
      bracket = %{
        "time_range" => "custom",
        "date_from" => "2026-04-18T08:59:55",
        "date_to" => "2026-04-18T09:05:35"
      }

      starts_late = %{params: [{"time_range", "1"}], from: ~U[2026-04-18 09:01:00Z], to: nil}
      ends_early = %{params: [{"time_range", "custom"}], from: nil, to: ~U[2026-04-18 09:04:00Z]}

      for current <- [starts_late, ends_early] do
        assert time_params(ExchangeLink.build(@run, "t", "UTC", "x-load-test-run-id", current)) ==
                 bracket
      end
    end

    test "is replaced when there is none" do
      none = %{params: [], from: nil, to: nil}

      assert %{"time_range" => "custom"} =
               time_params(ExchangeLink.build(@run, "t", "UTC", "x-load-test-run-id", none))
    end
  end
end
