defmodule AlterneraProxy.Resources.Finance.ExchangeRate do
  @moduledoc """
  An exchange rate on a day: one unit of the base currency is `rate` units
  of the quote currency. A record per pair and day, so the history stays:
  a new day's rates are new records.

  Its calculations (`Finance.RateLookup`) read that history: `convert` an
  amount from one currency to another, `rate` a pair's rate on a day, and
  `history` a pair's rate on every day of a period; each finds a direct,
  inverted or cross rate. Any role may run them, and they are open to the
  API, MCP and pipelines.

  `record_rates` stores one day's rates against one base in a single call,
  creating or updating each pair's record for the day; the daily rates
  pipeline the package's guide describes calls it.
  """
  use AlterneraProxy.Resource,
    domain: AlterneraProxy.Resources.Finance,
    id: "exchange_rate",
    table: "exchange_rates"

  alternera_resource do
    label("Exchange rates")
    description "Daily exchange rates between two currencies, the history kept."
    list_fields([:rate_date, :base_currency_id, :quote_currency_id, :rate, :source])

    expose(
      api: [:index, :get, :post, :patch, :delete, :record_rates, :convert, :rate, :history],
      mcp: [:read, :create, :update, :convert, :rate, :history]
    )

    read_only_actions([:convert, :rate, :history])

    ui do
      action :convert, "Convert" do
        on :resource
        read_only(true)
        handler(AlterneraProxy.Resources.Finance.UI.ConvertCurrencyHandler)
        icon "hero-arrows-right-left"
        description "Converts an amount between two currencies at the kept exchange rates."
        argument :amount, :decimal, allow_nil?: false
        argument :from, :string, allow_nil?: false, description: "A currency's code (SEK)."
        argument :to, :string, allow_nil?: false, description: "A currency's code (EUR)."
        argument :date, :date, description: "The day's rate to use; today when empty."
      end

      view(:history, "History", AlterneraProxy.Resources.Finance.UI.RateHistoryView,
        icon: "hero-chart-bar",
        description: "A chart per currency pair of its rate over time.",
        # Reads each pair's history itself; the search's records pick the pairs.
        reads_own: true
      )
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :rate_date, :date do
      description "The day the rate applies to."
      allow_nil? false
      public? true
    end

    attribute :rate, :decimal do
      description "How many units of the quote currency one unit of the base currency buys."
      allow_nil? false
      public? true
      constraints greater_than: 0
    end

    attribute :source, :string do
      description "Where the rate came from (a feed's name, manual)."
      public? true
    end
  end

  relationships do
    belongs_to :base_currency, AlterneraProxy.Resources.Finance.Currency do
      description "The currency one unit of which the rate prices."
      allow_nil? false
      public? true
      attribute_writable? true
    end

    belongs_to :quote_currency, AlterneraProxy.Resources.Finance.Currency do
      description "The currency the rate is in."
      allow_nil? false
      public? true
      attribute_writable? true
    end
  end

  identities do
    identity :pair_on_day, [:base_currency_id, :quote_currency_id, :rate_date]
  end

  postgres do
    references do
      reference :base_currency, on_delete: :restrict
      reference :quote_currency, on_delete: :restrict
    end

    custom_indexes do
      index [:tenant_id, :quote_currency_id, :rate_date]
    end
  end

  actions do
    defaults [:read, :destroy, create: :*, update: :*]

    action :record_rates, :map do
      description """
      Stores one day's rates against one base currency: for each quote currency in `rates`,
      creates the pair's record for `date` or updates the one there is. A code with no
      currency is skipped and named in `skipped`.
      """

      constraints fields: [
                    date: [type: :date, allow_nil?: false],
                    base: [type: :string, allow_nil?: false],
                    stored: [type: :integer, allow_nil?: false],
                    skipped: [type: {:array, :string}, allow_nil?: false]
                  ]

      argument :base, :string, allow_nil?: false, description: "The base currency's code (EUR)."

      argument :date, :date,
        allow_nil?: false,
        description: "The day the rates apply to (2026-11-26)."

      argument :rates, :map,
        allow_nil?: false,
        description: ~s|Quote currency code to rate, e.g. {"USD": "1.0512", "SEK": "11.43"}.|

      argument :source, :string, description: "Where the rates came from."

      run AlterneraProxy.Resources.Finance.RecordRates
    end

    action :convert, :map do
      description """
      An amount in one currency, in another, at the newest exchange rate on or before `date`:
      direct, inverted or across a base both are quoted against.
      """

      constraints fields: [
                    amount: [type: :decimal, allow_nil?: false],
                    from: [type: :string, allow_nil?: false],
                    to: [type: :string, allow_nil?: false],
                    result: [type: :decimal, allow_nil?: false],
                    rate: [type: :decimal, allow_nil?: false],
                    rate_date: [type: :date, allow_nil?: false],
                    via: [type: :string, allow_nil?: true]
                  ]

      argument :amount, :decimal, allow_nil?: false, description: "The amount to convert."
      argument :from, :string, allow_nil?: false, description: "A currency's code (SEK)."
      argument :to, :string, allow_nil?: false, description: "A currency's code (EUR)."

      argument :date, :date,
        description: "The day whose rate to use (the newest on or before it); today by default."

      run AlterneraProxy.Resources.Finance.RateLookup
    end

    action :rate, :map do
      description """
      The rate from one currency to another on a day (the newest on or before it): direct,
      inverted or across a base both are quoted against. One `from` buys `rate` of `to`.
      """

      constraints fields: [
                    from: [type: :string, allow_nil?: false],
                    to: [type: :string, allow_nil?: false],
                    rate: [type: :decimal, allow_nil?: false],
                    rate_date: [type: :date, allow_nil?: false],
                    via: [type: :string, allow_nil?: true]
                  ]

      argument :from, :string, allow_nil?: false, description: "A currency's code (SEK)."
      argument :to, :string, allow_nil?: false, description: "A currency's code (EUR)."

      argument :date, :date,
        description:
          "The day whose rate to answer (the newest on or before it); today by default."

      run AlterneraProxy.Resources.Finance.RateLookup
    end

    action :history, :map do
      description """
      The rate from one currency to another on every day of a period that has one, oldest
      first: direct, inverted or across a base both are quoted against that day. At most
      3660 days; the last 90 days by default.
      """

      constraints fields: [
                    from: [type: :string, allow_nil?: false],
                    to: [type: :string, allow_nil?: false],
                    since: [type: :date, allow_nil?: false],
                    until: [type: :date, allow_nil?: false],
                    rates: [
                      type: {:array, :map},
                      allow_nil?: false,
                      constraints: [
                        items: [
                          fields: [
                            rate_date: [type: :date, allow_nil?: false],
                            rate: [type: :decimal, allow_nil?: false],
                            via: [type: :string, allow_nil?: true]
                          ]
                        ]
                      ]
                    ]
                  ]

      argument :from, :string, allow_nil?: false, description: "A currency's code (SEK)."
      argument :to, :string, allow_nil?: false, description: "A currency's code (EUR)."

      argument :since, :date,
        description: "The period's first day; 90 days before `until` by default."

      argument :until, :date, description: "The period's last day; today by default."

      run AlterneraProxy.Resources.Finance.RateLookup
    end
  end
end
