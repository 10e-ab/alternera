defmodule Alternera.Proxy.CorrelationHeader do
  @moduledoc """
  The tenant's correlation header: the one request header (the tenant
  setting `correlation_header`) whose value ties an inbound request to the
  backend calls made for it, for an integration that hands on an id of its
  own and no `traceparent` (`Proxy.TraceContext`).

  Both doors record its value in `http_exchanges.correlation_id`, read from
  the request as the pipelines left it, which is the request the upstream
  got and can hand on. It is a tenant setting and not a site's, because a
  call that arrives at the forward proxy does not say which site's
  integration made it.

  Which names the setting takes is `Accounts.CorrelationHeaderName`'s to say.

  A value is recorded only when it can identify a request: the header came
  once, its value is 1 to 200 bytes of printable text, and the tenant
  does not redact that header. Anything else records nothing, and the
  exchange is found by its trace alone.

  A reverse site with `send_correlation_id` on adds the header, holding the
  exchange's id, to a request that reaches the upstream without it
  (`added/3`); the exchange then records that value as its own.

  Pure functions, but for the settings read in `for_recording/4`.
  """

  alias Alternera.DataRedactor
  alias Alternera.HeaderUtils
  alias Alternera.Settings

  @max_bytes 200

  @doc "The longest value recorded, in bytes."
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_bytes

  @doc """
  The value of `header` (lower case) in a request's header list, whose names
  may be spelled as a pipeline step wrote them: `{:ok, value}`, `:none` when the request has no such header, or
  `:unusable` when it came more than once, is empty, is longer than
  `max_bytes/0` or holds a byte that is not printable text.
  """
  @spec read([{String.t(), String.t()}], String.t()) :: {:ok, String.t()} | :none | :unusable
  def read(headers, header) when is_list(headers) and is_binary(header) do
    case for({name, value} <- headers, HeaderUtils.lower?(name, header), do: value) do
      [] -> :none
      [value] -> usable(HeaderUtils.trim(value))
      [_ | _] -> :unusable
    end
  end

  defp usable(value) do
    if value != "" and byte_size(value) <= @max_bytes and String.printable?(value),
      do: {:ok, value},
      else: :unusable
  end

  @doc """
  The header a reverse site adds to a request toward its upstream:
  `{name, exchange_id}` when the site (`reverse`) has `send_correlation_id`
  on and the tenant names a header, else nil. The caller adds it only when
  the request holds no header of that name, as with `traceparent`.
  """
  @spec added(map() | nil, String.t() | nil, String.t() | nil) ::
          {String.t(), String.t()} | nil
  def added(%{send_correlation_id: true}, tenant_id, exchange_id) when is_binary(exchange_id) do
    case Settings.get_correlation_header(tenant_id) do
      nil -> nil
      header -> {header, exchange_id}
    end
  end

  def added(_reverse, _tenant_id, _exchange_id), do: nil

  @doc """
  What an exchange records as its `correlation_id`, or nil. `headers` is
  the request's header list as forwarded and `scope`
  what the exchange redacts (`DataRedactor.scope/2`, or a tenant id).
  `opts`:

    * `:exchange_id` and `:sends?` — the exchange's id, and whether its
      reverse site adds the header when the request has none: the id is
      then the value.
  """
  @spec for_recording([{String.t(), String.t()}], String.t() | nil, term(), keyword()) ::
          String.t() | nil
  def for_recording(headers, tenant_id, scope, opts \\ []) do
    with header when is_binary(header) <- Settings.get_correlation_header(tenant_id),
         {:ok, value} <- value_or_own_id(read(headers, header), opts),
         %{^header => ^value} <- DataRedactor.redact_headers(%{header => value}, scope) do
      value
    else
      _none_unusable_or_redacted -> nil
    end
  end

  @doc """
  A recorded correlation id as a viewer may see it: when it is the value of
  a request header that `masked` (the same headers, masked for the viewer)
  hides, that header's masked form, else the value. Read off the row and
  not off the setting, which may have named another header since.
  """
  @spec mask(String.t() | nil, map() | nil, map() | nil) :: String.t() | nil
  def mask(value, %{} = headers, %{} = masked) when is_binary(value) do
    Enum.find_value(headers, value, fn {name, raw} ->
      shown = Map.get(masked, name)
      if is_binary(raw) and HeaderUtils.trim(raw) == value and shown != raw, do: shown
    end)
  end

  def mask(value, _headers, _masked), do: value

  defp value_or_own_id(:none, opts) do
    case {opts[:sends?], opts[:exchange_id]} do
      {true, id} when is_binary(id) -> {:ok, id}
      _not_added -> :none
    end
  end

  defp value_or_own_id(read, _opts), do: read
end
