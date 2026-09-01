defmodule ReactiveProxyWeb.SafeParams do
  @moduledoc """
  Safe parameter parsing utilities for LiveViews.

  These functions provide safe alternatives to String.to_integer/1 and similar
  functions that crash on invalid input. Use these in handle_event callbacks
  to prevent process crashes from malformed user input.
  """

  @doc """
  Safely parses an integer from a string, returning a default value on failure.

  ## Examples

      iex> SafeParams.to_integer("42")
      42

      iex> SafeParams.to_integer("invalid")
      0

      iex> SafeParams.to_integer("invalid", 1)
      1

      iex> SafeParams.to_integer(nil, 5)
      5
  """
  @spec to_integer(binary() | nil, integer()) :: integer()
  def to_integer(value, default \\ 0)
  def to_integer(nil, default), do: default
  def to_integer("", default), do: default

  def to_integer(value, default) when is_binary(value) do
    case Integer.parse(value) do
      {int, ""} -> int
      {_int, _rest} -> default
      :error -> default
    end
  end

  def to_integer(value, _default) when is_integer(value), do: value

  @doc """
  Safely parses an integer from a string, returning {:ok, integer} or {:error, :invalid}.

  Use this when you need to handle the error case explicitly.

  ## Examples

      iex> SafeParams.parse_integer("42")
      {:ok, 42}

      iex> SafeParams.parse_integer("invalid")
      {:error, :invalid}
  """
  @spec parse_integer(binary() | nil) :: {:ok, integer()} | {:error, :invalid}
  def parse_integer(nil), do: {:error, :invalid}
  def parse_integer(""), do: {:error, :invalid}

  def parse_integer(value) when is_binary(value) do
    case Integer.parse(value) do
      {int, ""} -> {:ok, int}
      _other -> {:error, :invalid}
    end
  end

  def parse_integer(value) when is_integer(value), do: {:ok, value}

  @doc """
  Safely parses an integer within bounds, clamping to min/max if out of range.

  ## Examples

      iex> SafeParams.to_integer_bounded("50", min: 1, max: 100)
      50

      iex> SafeParams.to_integer_bounded("150", min: 1, max: 100)
      100

      iex> SafeParams.to_integer_bounded("-5", min: 1, max: 100)
      1

      iex> SafeParams.to_integer_bounded("invalid", min: 1, max: 100, default: 10)
      10
  """
  @spec to_integer_bounded(binary() | nil, keyword()) :: integer()
  def to_integer_bounded(value, opts \\ []) do
    min_val = Keyword.get(opts, :min)
    max_val = Keyword.get(opts, :max)
    default = Keyword.get(opts, :default, min_val || 0)

    value
    |> to_integer(default)
    |> then(fn int ->
      int = if min_val, do: max(int, min_val), else: int
      if max_val, do: min(int, max_val), else: int
    end)
  end

  @doc """
  Safely parses a page number, ensuring it's at least 1.

  ## Examples

      iex> SafeParams.to_page("5")
      5

      iex> SafeParams.to_page("0")
      1

      iex> SafeParams.to_page("-1")
      1

      iex> SafeParams.to_page("invalid")
      1
  """
  @spec to_page(binary() | nil) :: pos_integer()
  def to_page(value) do
    to_integer_bounded(value, min: 1, default: 1)
  end

  @doc """
  Safely parses a time range in minutes, with common presets.

  ## Examples

      iex> SafeParams.to_time_range("60")
      60

      iex> SafeParams.to_time_range("invalid")
      60

      iex> SafeParams.to_time_range("1000000", max: 1440)
      1440
  """
  @spec to_time_range(binary() | nil, keyword()) :: pos_integer()
  def to_time_range(value, opts \\ []) do
    default = Keyword.get(opts, :default, 60)
    # 1 week default max
    max = Keyword.get(opts, :max, 10_080)

    to_integer_bounded(value, min: 1, max: max, default: default)
  end

  @doc """
  Safely parses an index (0-based), ensuring it's non-negative.

  ## Examples

      iex> SafeParams.to_index("5")
      5

      iex> SafeParams.to_index("-1")
      0

      iex> SafeParams.to_index("invalid")
      0
  """
  @spec to_index(binary() | nil) :: non_neg_integer()
  def to_index(value) do
    to_integer_bounded(value, min: 0, default: 0)
  end

  @doc """
  Safely encodes query params, handling list and nested-map values by flattening
  them into `key[]=value` / `key[sub]=value` pairs that `URI.encode_query/1` can
  handle.

  Phoenix decodes `?methods[]=GET&methods[]=POST` into `%{"methods" => ["GET", "POST"]}`,
  and `?filters[url]=x` into `%{"filters" => %{"url" => "x"}}` — a shape produced
  by every native (socket-less) submit of a form whose inputs are named
  `filters[...]`. `URI.encode_query/1` crashes on both. This function handles them.

  ## Examples

      iex> SafeParams.encode_query(%{"tab" => "user", "methods" => ["GET", "POST"]})
      "tab=user&methods%5B%5D=GET&methods%5B%5D=POST"

      iex> SafeParams.encode_query(%{"filters" => %{"url" => "example.com"}})
      "filters%5Burl%5D=example.com"

      iex> SafeParams.encode_query(%{"tab" => "user"})
      "tab=user"
  """
  @spec encode_query(Enumerable.t()) :: String.t()
  def encode_query(params) do
    params
    |> Enum.flat_map(&expand_param/1)
    |> URI.encode_query()
  end

  defp expand_param({key, values}) when is_list(values) do
    Enum.map(values, fn v -> {"#{key}[]", v} end)
  end

  defp expand_param({key, nested}) when is_map(nested) do
    Enum.flat_map(nested, fn
      {sub_key, values} when is_list(values) ->
        Enum.map(values, fn v -> {"#{key}[#{sub_key}][]", v} end)

      {sub_key, value} ->
        [{"#{key}[#{sub_key}]", value}]
    end)
  end

  defp expand_param(pair), do: [pair]
end
