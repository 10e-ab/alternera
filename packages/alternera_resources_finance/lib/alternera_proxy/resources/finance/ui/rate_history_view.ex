defmodule AlterneraProxy.Resources.Finance.UI.RateHistoryView do
  @moduledoc """
  The exchange rates' **History** view: a card per currency pair with a
  line chart of its rate over the chosen period (30 days, 90 days, a year
  or everything kept), and beside it in words the newest rate, its day, the
  change over the period and the period's low and high.

  The search picks the pairs: every pair among the records the host hands
  the view (the page of the search, as for every view) gets a card. The
  chart itself reads each pair's whole history in the period with Ash as
  the viewer, oldest first and at most #{20_000} rates in all; the view
  says so beside the period when the period holds more.

  Plain SVG, no script: a polyline of at most #{160} points per pair (a
  longer history is thinned evenly, the newest rate always kept). The
  numbers in words carry what the line shows, for a reader who cannot see
  it.
  """

  use AlterneraProxy.Resource.UI, :component

  require Ash.Query
  require Logger

  alias AlterneraProxy.Resources.Finance.Currency
  alias AlterneraProxy.Resources.Finance.ExchangeRate

  @ranges [{"30", "30 days"}, {"90", "90 days"}, {"365", "1 year"}, {"all", "All"}]
  @default_range "90"
  @max_rates 20_000
  @max_points 160
  @width 300
  @height 80

  @impl true
  def mount(socket), do: {:ok, assign(socket, range: @default_range, ranges: @ranges)}

  @impl true
  def update(assigns, socket) do
    socket = assign(socket, assigns)
    {:ok, load(socket)}
  end

  @impl true
  def handle_event("range", %{"range" => range}, socket) do
    range = if List.keymember?(@ranges, range, 0), do: range, else: @default_range
    {:noreply, socket |> assign(:range, range) |> load()}
  end

  defp load(socket) do
    %{ctx: ctx, records: records, range: range} = socket.assigns
    pairs = records |> Enum.map(&pair/1) |> Enum.uniq()

    with {:ok, codes} <- currency_codes(ctx),
         {:ok, rates, truncated?} <- rates(ctx, range) do
      by_pair = Enum.group_by(rates, &pair/1)

      cards =
        pairs
        |> Enum.map(&card(&1, Map.get(by_pair, &1, []), codes))
        |> Enum.sort_by(& &1.label)

      assign(socket, cards: cards, truncated?: truncated?, error: nil)
    else
      {:error, error} ->
        Logger.warning("Exchange rate history could not be read: #{inspect(error)}")
        assign(socket, cards: [], truncated?: false, error: "The rates could not be read.")
    end
  end

  defp pair(rate), do: {rate.base_currency_id, rate.quote_currency_id}

  defp currency_codes(ctx) do
    case UI.Records.all(ctx, Currency) do
      {:ok, %{records: currencies}} -> {:ok, Map.new(currencies, &{&1.id, &1.code})}
      {:error, _} = error -> error
    end
  end

  # The package's own resource, read with Ash as the viewer: the period
  # and the order are the database's work, one more than the cap tells
  # whether there are more.
  defp rates(ctx, range) do
    ExchangeRate
    |> since(range)
    |> Ash.Query.sort(rate_date: :asc)
    |> Ash.Query.limit(@max_rates + 1)
    |> Ash.read(UI.opts(ctx))
    |> case do
      {:ok, rates} when length(rates) > @max_rates -> {:ok, Enum.take(rates, @max_rates), true}
      {:ok, rates} -> {:ok, rates, false}
      {:error, _} = error -> error
    end
  end

  defp since(query, "all"), do: query

  defp since(query, days) do
    from = Date.add(Date.utc_today(), -String.to_integer(days))
    Ash.Query.filter(query, rate_date >= ^from)
  end

  defp card({base_id, quote_id} = pair, rates, codes) do
    base = Map.get(codes, base_id, "?")
    quote_code = Map.get(codes, quote_id, "?")
    id = "#{base}-#{quote_code}" |> String.downcase()

    case rates do
      [] ->
        %{id: id, label: "#{base} → #{quote_code}", pair: pair, empty?: true}

      [first | _] ->
        last = List.last(rates)
        values = Enum.map(rates, &Decimal.to_float(&1.rate))
        {low, high} = Enum.min_max(values)

        %{
          id: id,
          label: "#{base} → #{quote_code}",
          pair: pair,
          empty?: false,
          latest: last.rate,
          latest_date: last.rate_date,
          first_date: first.rate_date,
          low: low,
          high: high,
          change: change(first.rate, last.rate),
          count: length(rates),
          points: points(thin(values), low, high)
        }
    end
  end

  defp change(first, last) do
    if Decimal.eq?(first, 0),
      do: nil,
      else:
        last
        |> Decimal.sub(first)
        |> Decimal.div(first)
        |> Decimal.mult(100)
        |> Decimal.round(2)
        |> Decimal.to_float()
  end

  # Evenly spaced values, the last always kept.
  defp thin(values) when length(values) <= @max_points, do: values

  defp thin(values) do
    count = length(values)
    step = count / (@max_points - 1)
    tuple = List.to_tuple(values)

    for(i <- 0..(@max_points - 2), do: elem(tuple, trunc(i * step))) ++ [List.last(values)]
  end

  defp points([_only], _low, _high), do: "0,#{@height / 2} #{@width},#{@height / 2}"

  defp points(values, low, high) do
    span = if high == low, do: 1.0, else: high - low
    last = length(values) - 1

    values
    |> Enum.with_index()
    |> Enum.map_join(" ", fn {value, i} ->
      x = Float.round(i / last * @width, 1)
      # 4 units of margin top and bottom so the line is not cut at the edge.
      y = if high == low, do: @height / 2, else: 4 + (1 - (value - low) / span) * (@height - 8)
      "#{x},#{Float.round(y * 1.0, 1)}"
    end)
  end

  defp show_rate(value) when is_float(value), do: show_rate(Decimal.from_float(value))

  defp show_rate(%Decimal{} = value),
    do: value |> Decimal.round(4) |> Decimal.normalize() |> Decimal.to_string(:normal)

  defp show_change(nil), do: "–"

  defp show_change(change) when change > 0,
    do: "+#{:erlang.float_to_binary(change, decimals: 2)} %"

  defp show_change(change), do: "#{:erlang.float_to_binary(change, decimals: 2)} %"

  defp change_class(nil), do: "text-gray-500 dark:text-gray-400"
  defp change_class(change) when change > 0, do: "text-sky-700 dark:text-sky-300"
  defp change_class(change) when change < 0, do: "text-orange-700 dark:text-orange-300"
  defp change_class(_change), do: "text-gray-500 dark:text-gray-400"

  @impl true
  def render(assigns) do
    assigns = assign(assigns, width: @width, height: @height, max_rates: @max_rates)

    ~H"""
    <div id={@id} class="space-y-3">
      <div class="flex items-center gap-3">
        <div class="alternera-segmented" role="radiogroup" aria-label="Period">
          <button
            :for={{value, label} <- @ranges}
            type="button"
            id={@id <> "-range-" <> value}
            class="alternera-segment px-3"
            role="radio"
            aria-checked={to_string(@range == value)}
            phx-click="range"
            phx-value-range={value}
            phx-target={@myself}
          >
            {label}
          </button>
        </div>
        <span :if={@truncated?} class="text-xs text-gray-500 dark:text-gray-400">
          Only the oldest {@max_rates} rates of the period are drawn; pick a shorter period.
        </span>
      </div>

      <.empty :if={@error}>{@error}</.empty>
      <.empty :if={!@error and @cards == []}>No exchange rates match the search.</.empty>

      <div class="grid gap-3 sm:grid-cols-2 xl:grid-cols-3">
        <section
          :for={card <- @cards}
          id={@id <> "-pair-" <> card.id}
          class="alternera-card p-3 space-y-2"
          data-pair={card.label}
        >
          <header class="flex items-baseline gap-2">
            <h3 class="font-semibold font-mono text-gray-900 dark:text-gray-100">{card.label}</h3>
            <span
              :if={!card.empty?}
              class="ml-auto font-mono text-lg text-gray-900 dark:text-gray-100"
            >
              {show_rate(card.latest)}
            </span>
          </header>
          <p :if={card.empty?} class="text-xs text-gray-500 dark:text-gray-400">
            No rates in this period.
          </p>
          <svg
            :if={!card.empty?}
            viewBox={"0 0 #{@width} #{@height}"}
            preserveAspectRatio="none"
            class="h-20 w-full text-sky-600 dark:text-sky-400"
            role="img"
            aria-label={"#{card.label} from #{card.first_date} to #{card.latest_date}: low #{show_rate(card.low)}, high #{show_rate(card.high)}, newest #{show_rate(card.latest)}"}
          >
            <polyline
              points={card.points}
              fill="none"
              stroke="currentColor"
              stroke-width="1.5"
              vector-effect="non-scaling-stroke"
              stroke-linejoin="round"
            />
          </svg>
          <dl :if={!card.empty?} class="grid grid-cols-4 gap-2 text-xs">
            <div>
              <dt class="text-gray-500 dark:text-gray-400">Newest</dt>
              <dd class="font-mono">{card.latest_date}</dd>
            </div>
            <div>
              <dt class="text-gray-500 dark:text-gray-400">Change</dt>
              <dd class={["font-mono", change_class(card.change)]}>{show_change(card.change)}</dd>
            </div>
            <div>
              <dt class="text-gray-500 dark:text-gray-400">Low</dt>
              <dd class="font-mono">{show_rate(card.low)}</dd>
            </div>
            <div>
              <dt class="text-gray-500 dark:text-gray-400">High</dt>
              <dd class="font-mono">{show_rate(card.high)}</dd>
            </div>
          </dl>
          <p :if={!card.empty?} class="text-xs text-gray-500 dark:text-gray-400">
            {card.count} rates since {card.first_date}
          </p>
        </section>
      </div>
    </div>
    """
  end
end
