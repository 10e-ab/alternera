defmodule AlterneraProxy.RateLimiting.RateLimitCounter do
  @moduledoc """
  Represents a rate limit counter for a specific tenant, traffic type, and time window.

  This is a pure data structure used to track:
  - Current count of requests/messages
  - Time window boundaries
  - Threshold configuration
  - Persistence settings
  """

  @type window :: :second | :minute | :hour | :day | :week | :month
  @type traffic_type :: :http | :websocket

  @type t :: %__MODULE__{
          tenant_id: Ecto.UUID.t(),
          traffic_type: traffic_type(),
          window: window(),
          count: non_neg_integer(),
          window_start: DateTime.t(),
          window_end: DateTime.t(),
          threshold: pos_integer() | nil,
          persist: boolean()
        }

  @enforce_keys [:tenant_id, :traffic_type, :window]
  defstruct [
    :tenant_id,
    :traffic_type,
    :window,
    :window_start,
    :window_end,
    :threshold,
    count: 0,
    persist: false
  ]

  @doc """
  Creates a new counter with the current time window boundaries.
  """
  @spec new(Ecto.UUID.t(), traffic_type(), window(), keyword()) :: t()
  def new(tenant_id, traffic_type, window, opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    threshold = Keyword.get(opts, :threshold)
    persist = Keyword.get(opts, :persist, false)

    {window_start, window_end} = calculate_window_boundaries(window, now)

    %__MODULE__{
      tenant_id: tenant_id,
      traffic_type: traffic_type,
      window: window,
      count: 0,
      window_start: window_start,
      window_end: window_end,
      threshold: threshold,
      persist: persist
    }
  end

  @doc """
  Calculate window boundaries for a given window type and current time.
  """
  @spec calculate_window_boundaries(window(), DateTime.t()) ::
          {DateTime.t(), DateTime.t()}
  def calculate_window_boundaries(:second, now) do
    start = DateTime.truncate(now, :second)
    end_time = DateTime.add(start, 1, :second)
    {start, end_time}
  end

  def calculate_window_boundaries(:minute, now) do
    start =
      now
      |> DateTime.truncate(:second)
      |> Map.put(:second, 0)

    end_time = DateTime.add(start, 60, :second)
    {start, end_time}
  end

  def calculate_window_boundaries(:hour, now) do
    start =
      now
      |> DateTime.truncate(:second)
      |> Map.put(:second, 0)
      |> Map.put(:minute, 0)

    end_time = DateTime.add(start, 3600, :second)
    {start, end_time}
  end

  def calculate_window_boundaries(:day, now) do
    {:ok, start} =
      now
      |> DateTime.to_date()
      |> DateTime.new(~T[00:00:00], "Etc/UTC")

    end_time = DateTime.add(start, 86_400, :second)
    {start, end_time}
  end

  def calculate_window_boundaries(:week, now) do
    date = DateTime.to_date(now)
    days_to_monday = Date.day_of_week(date) - 1

    monday =
      date
      |> Date.add(-days_to_monday)

    {:ok, start} = DateTime.new(monday, ~T[00:00:00], "Etc/UTC")
    end_time = DateTime.add(start, 604_800, :second)
    {start, end_time}
  end

  def calculate_window_boundaries(:month, now) do
    date = DateTime.to_date(now)

    first_of_month = %{date | day: 1}
    {:ok, start} = DateTime.new(first_of_month, ~T[00:00:00], "Etc/UTC")

    # Calculate end of month
    last_day = Date.days_in_month(date)
    last_of_month = %{date | day: last_day}
    {:ok, end_of_month} = DateTime.new(last_of_month, ~T[23:59:59], "Etc/UTC")
    end_time = DateTime.add(end_of_month, 1, :second)

    {start, end_time}
  end

  @doc """
  Check if the counter is still valid (within current window).
  """
  @spec valid?(t(), DateTime.t()) :: boolean()
  def valid?(%__MODULE__{window_end: window_end}, now) do
    DateTime.compare(now, window_end) == :lt
  end

  @doc """
  Check if the counter has exceeded its threshold.
  """
  @spec exceeded?(t()) :: boolean()
  def exceeded?(%__MODULE__{count: count, threshold: threshold})
      when is_integer(threshold) do
    count >= threshold
  end

  def exceeded?(%__MODULE__{threshold: nil}), do: false
end
