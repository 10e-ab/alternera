defmodule AlterneraProxy.Resources.ExchangeRatesTest do
  @moduledoc """
  Exchange rates: `ExchangeRate.record_rates` storing a day's rates, the
  calculations `convert`, `rate` and `history` finding a direct, inverted
  or cross rate on or before a day, the unit convert action run as Ash,
  the Convert button and the History view.
  """

  use ExUnit.Case, async: true
  use AlterneraProxy.Resource.UI.Test

  alias AlterneraProxy.Resource.Test, as: ResourceTest
  alias AlterneraProxy.Resource.Test.Host
  alias AlterneraProxy.Resource.UI
  alias AlterneraProxy.Resources.Finance.Currency
  alias AlterneraProxy.Resources.Finance.ExchangeRate
  alias AlterneraProxy.Resources.Finance.UI.RateHistoryView
  alias AlterneraProxy.Resources.Finance.UnitOfMeasure

  setup context do
    :ok = ResourceTest.checkout(context)
    tenant = ResourceTest.create_tenant!()
    actor = Host.actor([tenant])
    opts = [tenant: tenant, actor: actor]

    for {code, decimals} <- [{"EUR", 2}, {"SEK", 2}, {"USD", 2}, {"JPY", 0}] do
      Currency
      |> Ash.Changeset.for_create(:create, %{code: code, name: code, decimals: decimals}, opts)
      |> Ash.create!()
    end

    {:ok, tenant: tenant, actor: actor, opts: opts}
  end

  defp record(opts, base, date, rates) do
    ExchangeRate
    |> Ash.ActionInput.for_action(
      :record_rates,
      %{base: base, date: date, rates: rates, source: "test"},
      opts
    )
    |> Ash.run_action()
  end

  defp calculate(opts, action, input) do
    ExchangeRate |> Ash.ActionInput.for_action(action, input, opts) |> Ash.run_action()
  end

  defp convert(opts, input), do: calculate(opts, :convert, input)

  test "record_rates stores a day, updates it when sent again and skips unknown codes",
       %{opts: opts} do
    assert {:ok, %{stored: 2, skipped: ["XXX"], base: "EUR"}} =
             record(opts, "eur", ~D[2026-11-24], %{"SEK" => "11.40", "usd" => "1.05", "XXX" => "2"})

    assert {:ok, %{stored: 2}} =
             record(opts, "EUR", ~D[2026-11-24], %{"SEK" => "11.50", "USD" => "1.05"})

    rates = Ash.read!(ExchangeRate, opts)
    assert length(rates) == 2
    assert Enum.any?(rates, &Decimal.eq?(&1.rate, "11.50"))

    # A rate the resource refuses stores nothing of the day.
    assert {:error, _} = record(opts, "EUR", ~D[2026-11-25], %{"SEK" => "11.6", "USD" => "0"})
    assert length(Ash.read!(ExchangeRate, opts)) == 2

    assert {:error, error} = record(opts, "NOK", ~D[2026-11-25], %{"SEK" => "1"})
    assert Exception.message(error) =~ "there is no currency NOK"

    # One code twice, once in capitals: refused, not one silently kept.
    assert {:error, error} =
             record(opts, "EUR", ~D[2026-11-25], %{"usd" => "1.1", "USD" => "1.2"})

    assert Exception.message(error) =~ "rates names USD more than once"
    assert length(Ash.read!(ExchangeRate, opts)) == 2
  end

  test "record_rates needs the role that writes", %{tenant: tenant} do
    viewer = Host.actor([tenant], :viewer)

    assert {:error, %Ash.Error.Forbidden{}} =
             record([tenant: tenant, actor: viewer], "EUR", ~D[2026-11-24], %{"SEK" => "11"})
  end

  test "convert: direct, inverted, across a base, on or before a day", %{
    tenant: tenant,
    opts: opts
  } do
    {:ok, _} = record(opts, "EUR", ~D[2026-11-20], %{"SEK" => "11.00", "USD" => "1.10", "JPY" => "160"})
    {:ok, _} = record(opts, "EUR", ~D[2026-11-24], %{"SEK" => "11.50", "USD" => "1.15"})

    # Any role may convert: it reads.
    viewer = [tenant: tenant, actor: Host.actor([tenant], :viewer)]

    assert {:ok, %{result: result, rate_date: ~D[2026-11-24], via: nil}} =
             convert(viewer, %{amount: "100", from: "EUR", to: "sek"})

    assert Decimal.eq?(result, "1150.00")

    assert {:ok, %{result: result, via: nil}} =
             convert(opts, %{amount: "1150", from: "SEK", to: "EUR"})

    assert Decimal.eq?(result, "100.00")

    # SEK→USD through EUR: 1.15 / 11.50 = 0.1
    assert {:ok, %{result: result, via: "EUR", rate_date: ~D[2026-11-24]}} =
             convert(opts, %{amount: "100", from: "SEK", to: "USD"})

    assert Decimal.eq?(result, "10.00")

    # An older day uses that day's rates.
    assert {:ok, %{result: result, rate_date: ~D[2026-11-20]}} =
             convert(opts, %{amount: "100", from: "EUR", to: "SEK", date: ~D[2026-11-22]})

    assert Decimal.eq?(result, "1100.00")

    # JPY has no decimals; its newest rate is from the 20th.
    assert {:ok, %{result: result, rate_date: ~D[2026-11-20]}} =
             convert(opts, %{amount: "1", from: "EUR", to: "JPY"})

    assert Decimal.eq?(result, "160")

    assert {:ok, %{result: result}} = convert(opts, %{amount: "5", from: "SEK", to: "SEK"})
    assert Decimal.eq?(result, "5")

    assert {:error, error} = convert(opts, %{amount: "1", from: "EUR", to: "SEK", date: ~D[2026-11-01]})
    assert Exception.message(error) =~ "no exchange rate between EUR and SEK on or before 2026-11-01"
    assert Exception.message(error) =~ "newest 200 rates"

    assert {:error, error} = convert(opts, %{amount: "1", from: "EUR", to: "GBP"})
    assert Exception.message(error) =~ "there is no currency GBP"
  end

  test "rate: a pair's rate on a day, direct, inverted or across a base", %{
    tenant: tenant,
    opts: opts
  } do
    {:ok, _} = record(opts, "EUR", ~D[2026-11-20], %{"SEK" => "11.00", "USD" => "1.10"})
    {:ok, _} = record(opts, "EUR", ~D[2026-11-24], %{"SEK" => "11.50", "USD" => "1.15"})
    viewer = [tenant: tenant, actor: Host.actor([tenant], :viewer)]

    assert {:ok, %{from: "EUR", to: "SEK", rate: rate, rate_date: ~D[2026-11-24], via: nil}} =
             calculate(viewer, :rate, %{from: "EUR", to: "SEK"})

    assert Decimal.eq?(rate, "11.50")

    # A historic rate: the newest on or before the day.
    assert {:ok, %{rate: rate, rate_date: ~D[2026-11-20]}} =
             calculate(opts, :rate, %{from: "eur", to: "sek", date: ~D[2026-11-23]})

    assert Decimal.eq?(rate, "11.00")

    assert {:ok, %{rate: rate, via: nil}} = calculate(opts, :rate, %{from: "USD", to: "EUR"})
    assert Decimal.eq?(rate, Decimal.div(1, Decimal.new("1.15")) |> Decimal.round(10))

    assert {:ok, %{rate: rate, via: "EUR"}} = calculate(opts, :rate, %{from: "SEK", to: "USD"})
    assert Decimal.eq?(rate, "0.1")

    assert {:error, error} = calculate(opts, :rate, %{from: "EUR", to: "SEK", date: ~D[2026-11-01]})
    assert Exception.message(error) =~ "no exchange rate between EUR and SEK on or before 2026-11-01"
  end

  test "history: a pair's rate on every day of a period that has one", %{opts: opts} do
    {:ok, _} = record(opts, "EUR", ~D[2026-11-20], %{"SEK" => "11.00", "USD" => "1.10"})
    {:ok, _} = record(opts, "EUR", ~D[2026-11-23], %{"SEK" => "11.20"})
    {:ok, _} = record(opts, "EUR", ~D[2026-11-24], %{"SEK" => "11.50", "USD" => "1.15"})

    input = %{from: "SEK", to: "USD", since: ~D[2026-11-01], until: ~D[2026-11-30]}

    # The 23rd has no USD rate, so no SEK→USD cross rate either.
    assert {:ok, %{from: "SEK", to: "USD", since: ~D[2026-11-01], rates: [first, second]}} =
             calculate(opts, :history, input)

    assert %{rate_date: ~D[2026-11-20], via: "EUR"} = first
    assert Decimal.eq?(first.rate, "0.1")
    assert %{rate_date: ~D[2026-11-24], via: "EUR"} = second
    assert Decimal.eq?(second.rate, "0.1")

    assert {:ok, %{rates: rates}} =
             calculate(opts, :history, %{input | from: "EUR", to: "SEK"})

    assert Enum.map(rates, & &1.rate_date) == [~D[2026-11-20], ~D[2026-11-23], ~D[2026-11-24]]
    assert Enum.map(rates, &Decimal.to_string(&1.rate)) == ["11.00", "11.20", "11.50"]

    assert {:ok, %{rates: [%{rate_date: ~D[2026-11-24]}]}} =
             calculate(opts, :history, %{input | from: "SEK", to: "EUR", since: ~D[2026-11-24]})

    # A currency against itself is 1 on each day it has a rate, as the
    # base of an EUR-based feed too.
    assert {:ok, %{rates: rates}} = calculate(opts, :history, %{input | from: "EUR", to: "EUR"})
    assert Enum.map(rates, & &1.rate_date) == [~D[2026-11-20], ~D[2026-11-23], ~D[2026-11-24]]
    assert Enum.all?(rates, &Decimal.eq?(&1.rate, 1))

    # The last 90 days by default.
    assert {:ok, %{since: since, until: until}} = calculate(opts, :history, %{from: "EUR", to: "SEK"})
    assert until == Date.utc_today()
    assert Date.diff(until, since) == 90

    assert {:error, error} = calculate(opts, :history, %{input | since: ~D[2026-12-01]})
    assert Exception.message(error) =~ "is after until"

    assert {:error, error} = calculate(opts, :history, %{input | since: ~D[2010-01-01]})
    assert Exception.message(error) =~ "at most 3660 days"
  end

  test "a rate names its currencies by code, in and out", %{opts: opts} do
    create = fn input ->
      ExchangeRate |> Ash.Changeset.for_create(:create, input, opts) |> Ash.create(load: [:base_currency_code, :quote_currency_code])
    end

    assert {:ok, rate} =
             create.(%{base_currency_code: "EUR", quote_currency_code: "SEK", rate: "11.4", rate_date: ~D[2026-11-24]})

    assert %{base_currency_code: "EUR", quote_currency_code: "SEK"} = rate

    assert {:error, error} =
             create.(%{base_currency_code: "EUR", quote_currency_code: "GBP", rate: "1", rate_date: ~D[2026-11-24]})

    assert Exception.message(error) =~ ~s|names no currency with code "GBP"|

    assert {:ok, updated} =
             rate
             |> Ash.Changeset.for_update(:update, %{quote_currency_code: "USD"}, opts)
             |> Ash.update(load: [:quote_currency_code])

    assert updated.quote_currency_code == "USD"

    # Filtered on, as the API filters.
    assert [%{id: id}] =
             ExchangeRate |> Ash.Query.filter_input(%{"quote_currency_code" => %{"eq" => "USD"}}) |> Ash.read!(opts)

    assert id == rate.id
  end

  test "a unit names its base unit by code", %{opts: opts} do
    create = &Ash.create!(Ash.Changeset.for_create(UnitOfMeasure, :create, &1, opts))
    create.(%{code: "G", name: "Gram"})
    kg = create.(%{code: "KG", name: "Kilogram", base_unit_code: "G", factor: 1000})
    assert %{base_unit_code: "G"} = Ash.load!(kg, :base_unit_code, opts)
  end

  test "the unit convert action answers a map", %{opts: opts} do
    create = &Ash.create!(Ash.Changeset.for_create(UnitOfMeasure, :create, &1, opts))
    g = create.(%{code: "G", name: "Gram"})
    create.(%{code: "KG", name: "Kilogram", base_unit_id: g.id, factor: 1000})

    assert {:ok, %{from: "KG", to: "G", result: result}} =
             UnitOfMeasure
             |> Ash.ActionInput.for_action(:convert, %{amount: "2", from: "kg", to: "g"}, opts)
             |> Ash.run_action()

    assert Decimal.eq?(result, 2000)
  end

  test "the exchange rates' Convert button says the result and the rate", %{
    tenant: tenant,
    actor: actor,
    opts: opts
  } do
    {:ok, _} = record(opts, "EUR", ~D[2026-11-24], %{"SEK" => "11.50", "USD" => "1.15"})
    ctx = ui_ctx(tenant, actor, resource: ExchangeRate)

    assert %{status: :ok, message: "100 SEK = 10 USD (rate 0.1 on 2026-11-24, via EUR)"} =
             run_ui_action(ExchangeRate, :convert, :resource, %{amount: Decimal.new(100), from: "SEK", to: "USD"}, ctx)

    assert %{status: :error, message: "there is no currency GBP"} =
             run_ui_action(ExchangeRate, :convert, :resource, %{amount: Decimal.new(1), from: "GBP", to: "USD"}, ctx)
  end

  test "the History view draws a chart per pair of the search", %{
    tenant: tenant,
    actor: actor,
    opts: opts
  } do
    today = Date.utc_today()

    for days_ago <- 10..0//-1 do
      rate = Decimal.add(Decimal.new("11"), Decimal.div(Decimal.new(10 - days_ago), 10))
      {:ok, _} = record(opts, "EUR", Date.add(today, -days_ago), %{"SEK" => rate, "USD" => "1.1"})
    end

    ctx = ui_ctx(tenant, actor, resource: ExchangeRate)
    records = Ash.read!(ExchangeRate, UI.opts(ctx))

    html = render_component(RateHistoryView, id: "history", ctx: ctx, records: records, count: length(records), truncated?: false)

    assert html =~ ~s|data-pair="EUR → SEK"|
    assert html =~ ~s|data-pair="EUR → USD"|
    assert html =~ "<polyline"
    # The newest SEK rate, its change over the period, low and high in words.
    assert html =~ "12"
    assert html =~ "+9.09 %"
    assert html =~ "11 rates since #{Date.add(today, -10)}"

    # A search that finds only the SEK pair shows only its card.
    sek = Enum.filter(records, &Decimal.gt?(&1.rate, 2))
    html = render_component(RateHistoryView, id: "history", ctx: ctx, records: sek, count: length(sek), truncated?: false)
    refute html =~ ~s|data-pair="EUR → USD"|

    assert render_component(RateHistoryView, id: "history", ctx: ctx, records: [], count: 0, truncated?: false) =~
             "No exchange rates match the search."
  end
end
