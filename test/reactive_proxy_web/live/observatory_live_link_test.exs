defmodule ReactiveProxyWeb.ObservatoryLiveLinkTest do
  @moduledoc """
  Unit tests for the pure URL/time-window helpers in ObservatoryLive that
  build the "Filter HTTP exchanges by this run" deep link. Exercising them
  directly (not via a full LiveView mount) keeps the tests fast and pins
  the URL shape so it doesn't silently drift.
  """

  use ExUnit.Case, async: true

  alias ReactiveProxy.Search.QueryBuilder
  alias ReactiveProxy.Search.QueryEncoder
  alias ReactiveProxyWeb.ObservatoryLive.ExchangeLink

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

      assert [condition] = decoded_conditions(url)
      assert condition["field"] == "load_test_run_id"
      assert condition["operator"] == "eq"
      assert condition["value"] == @run.id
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
        [condition] = decoded_conditions(ExchangeLink.build(@run, "t", "UTC", header))

        assert {:ok, :valid} =
                 QueryBuilder.validate_query(%{
                   "combinator" => "and",
                   "conditions" => [condition]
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

  defp decoded_conditions(url) do
    encoded =
      url
      |> URI.parse()
      |> Map.fetch!(:query)
      |> URI.decode_query()
      |> Map.fetch!("advanced_query")

    {:ok, query} = QueryEncoder.decode(encoded)
    query["conditions"]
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
end
