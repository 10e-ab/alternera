defmodule AlterneraWeb.ProxyMonitor.HttpTabStatistics do
  @moduledoc """
  The figures behind the HTTP tab's statistics panel: requests, errors,
  average response time and bytes for the exchanges the list is showing.

  `load/2` reads them. It takes the list's own filtered query, so the figures
  follow the filters and the date range, and runs one aggregate statement. It
  does not log: the caller does, with the context only it has.

  The rest is pure and turns the figures into what the four cards say. The
  card functions take `nil` for figures there are none of, because no read
  has landed yet or the last one failed, and answer `-`, so the template
  calls them directly with the assigns and needs no branch of its own for
  either.

  The figures change only when the tab reads them again: with a list load
  (a page turn excepted), when the panel is opened, and on the monitor's
  stats tick (`AlterneraWeb.ProxyMonitor.Shared.StatsRefresh`). The tab
  runs each read in a task.
  """

  require Ash.Expr

  alias Alternera.Proxy.HttpExchange
  alias AlterneraWeb.Components.Duration
  alias AlterneraWeb.ProxyMonitor.Shared.FormatHelpers
  alias Ash.Query.Aggregate

  @type traffic :: %{
          requests: non_neg_integer(),
          errors: non_neg_integer(),
          avg_response_us: float() | nil,
          bytes: non_neg_integer()
        }

  @typedoc "The sidebar's quick filters: how many rows each one leaves."
  @type counts :: %{
          all: non_neg_integer(),
          client_errors: non_neg_integer(),
          server_errors: non_neg_integer()
        }

  @typedoc "Attributes spread onto an `alternera_stat_card`."
  @type card :: %{
          required(:value) => String.t(),
          required(:unit) => String.t(),
          optional(:color) => String.t(),
          optional(:unit_on_line) => boolean()
        }

  @no_value "-"

  @doc """
  Traffic figures for the rows `query` selects.

  `query` is the HTTP tab's filtered list query, before sort, limit and
  select; `opts` go to Ash (`:actor`, `:authorize?`). An error is an exchange
  that answered 5xx or was ended early (any `termination`), counted once even
  when both apply. The average ignores rows without a response time. Bytes
  are the request and response bodies together, a missing size counting as 0.
  """
  @spec load(Ash.Query.t(), keyword()) :: {:ok, traffic()} | {:error, term()}
  def load(query, opts) do
    aggregates = [
      Aggregate.new!(HttpExchange, :requests, :count, []),
      Aggregate.new!(HttpExchange, :errors, :count,
        query: [filter: Ash.Expr.expr(status_code >= 500 or not is_nil(termination))]
      ),
      Aggregate.new!(HttpExchange, :avg_response_us, :avg, field: :response_time_us),
      Aggregate.new!(HttpExchange, :request_bytes, :sum, field: :request_body_size),
      Aggregate.new!(HttpExchange, :response_bytes, :sum, field: :response_body_size)
    ]

    case Ash.aggregate(query, aggregates, Keyword.put_new(opts, :timeout, 5_000)) do
      {:ok, result} ->
        {:ok,
         %{
           requests: to_integer(result.requests),
           errors: to_integer(result.errors),
           avg_response_us: to_float(result.avg_response_us),
           bytes: to_integer(result.request_bytes) + to_integer(result.response_bytes)
         }}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  How many rows of `query` each quick filter leaves: all, 4xx, 5xx (no upper
  bound, as the Status filter's). `query` is the list's without its Status
  filter, which is what the quick filters set.
  """
  @spec load_counts(Ash.Query.t(), keyword()) :: {:ok, counts()} | {:error, term()}
  def load_counts(query, opts) do
    aggregates = [
      Aggregate.new!(HttpExchange, :all, :count, []),
      Aggregate.new!(HttpExchange, :client_errors, :count,
        query: [filter: Ash.Expr.expr(status_code >= 400 and status_code < 500)]
      ),
      Aggregate.new!(HttpExchange, :server_errors, :count,
        query: [filter: Ash.Expr.expr(status_code >= 500)]
      )
    ]

    case Ash.aggregate(query, aggregates, Keyword.put_new(opts, :timeout, 5_000)) do
      {:ok, result} ->
        {:ok, Map.new([:all, :client_errors, :server_errors], &{&1, to_integer(result[&1])})}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  The Requests card. `cap_limit` is the row budget the figures were capped
  at, or nil when they cover the whole selected range. A capped count keeps
  its unit on the collapsed panel's line, which would otherwise pass it off
  as the whole range.
  """
  @spec requests_card(traffic() | nil, pos_integer() | nil) :: card()
  def requests_card(nil, _cap_limit), do: %{value: @no_value, unit: requests_unit(nil)}

  def requests_card(%{requests: requests}, cap_limit),
    do: %{
      value: format_count(requests),
      unit: requests_unit(cap_limit),
      unit_on_line: cap_limit != nil
    }

  @doc """
  The Errors card: the share of requests that failed, amber once any did.
  """
  @spec errors_card(traffic() | nil) :: card()
  def errors_card(nil),
    do: %{value: @no_value, unit: "5xx or terminated early", color: "default"}

  def errors_card(%{requests: requests, errors: errors}) do
    %{
      value: error_share(requests, errors),
      unit: errors_unit(errors),
      color: if(errors > 0, do: "amber", else: "default")
    }
  end

  @doc """
  Value of the Avg response card, formatted as a row's response time is.
  """
  @spec avg_response(traffic() | nil) :: String.t()
  def avg_response(nil), do: @no_value

  def avg_response(%{avg_response_us: us}),
    do: Duration.format_us(us)

  @doc """
  Value of the Data transferred card.
  """
  @spec data_transferred(traffic() | nil) :: String.t()
  def data_transferred(nil), do: @no_value
  def data_transferred(%{bytes: bytes}), do: FormatHelpers.format_bytes(bytes)

  @doc """
  A count as the monitor's other statistics panels print one: 1234 is
  "1.2K", 1_500_000 is "1.5M".
  """
  @spec format_count(non_neg_integer()) :: String.t()
  def format_count(count) when is_integer(count) and count >= 1_000_000,
    do: "#{Float.round(count / 1_000_000, 1)}M"

  def format_count(count) when is_integer(count) and count >= 1_000,
    do: "#{Float.round(count / 1_000, 1)}K"

  def format_count(count) when is_integer(count), do: Integer.to_string(count)

  @doc """
  Errors as a percentage of requests, one decimal. No requests is `-` and no
  errors is "0%". A share too small for one decimal is "<0.1%", so a card
  that turned amber over a few errors never reads zero.
  """
  @spec error_share(non_neg_integer(), non_neg_integer()) :: String.t()
  def error_share(0, _errors), do: @no_value
  def error_share(_requests, 0), do: "0%"

  def error_share(requests, errors) do
    case Float.round(errors * 100 / requests, 1) do
      share when share < 0.1 -> "<0.1%"
      share -> "#{share}%"
    end
  end

  @doc """
  What the request count covers: the whole selected range, or the newest
  `cap_limit` rows of it when the scan cap cut the window short.
  """
  @spec requests_unit(pos_integer() | nil) :: String.t()
  def requests_unit(nil), do: "in the selected range"
  def requests_unit(cap_limit), do: "in the newest #{format_count(cap_limit)} rows"

  @doc """
  The error count behind the share, with what counts as an error.
  """
  @spec errors_unit(non_neg_integer()) :: String.t()
  def errors_unit(errors), do: "#{format_count(errors)} 5xx or terminated early"

  defp to_integer(nil), do: 0
  defp to_integer(%Decimal{} = value), do: value |> Decimal.round() |> Decimal.to_integer()
  defp to_integer(value) when is_integer(value), do: value
  defp to_integer(value) when is_float(value), do: round(value)

  defp to_float(nil), do: nil
  defp to_float(%Decimal{} = value), do: Decimal.to_float(value)
  defp to_float(value) when is_number(value), do: value / 1
end
