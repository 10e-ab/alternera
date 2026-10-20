defmodule ReactiveProxy.Pipelines.Store.ResponseFill do
  @moduledoc """
  Keeps an upstream response for a response cache (spec 062 S3): the door
  calls `store/2` with the response as it came from the upstream (status,
  headers in the case it had, the whole held body, trailers) once its
  body has ended, for each fill the runner marked
  (`Pipelines.Runner.response_fills/1`), and `Runner.abandon_response_fills/1`
  on every other end.

  The entry is a `:response` value of plain data:
  `%{"status", "headers" => [[name, value]], "body", "trailers"}`. A body
  over the cache's body limit (`limits.max_body_bytes`, else the tenant's
  `cache_max_body_bytes`) or the store's value limit is not kept
  (`:too_large`). Either way the flight ends: its waiters get the entry,
  or run uncached.

  In this slice the body is kept in memory, inline; a body the door
  spooled to a file is read when it is within the limits. Keeping large
  bodies on disk and serving them as a stream come with the streamed
  bodies (S4). The trailers are stored but a hit does not send them yet
  (`Runner`'s `hit_answer/2` answers with status, headers and body): a
  hit of a response that had trailers comes without them until then.

  The headers are kept without the ones that frame or belong to the
  upstream's connection (`Connection`, `Keep-Alive`, `Transfer-Encoding`,
  `Content-Length`, `TE`, `Trailer`, `Upgrade`, `Proxy-Connection`, and
  any `Connection` names): the body is kept decoded, and the door that
  serves a hit frames it itself, on HTTP/2 without connection headers.

  A container's own `max_body_bytes` never raises the tenant's
  `cache_max_body_bytes` (Q11): the smaller of the two applies.
  """

  require Logger

  alias ReactiveProxy.Pipelines.Body
  alias ReactiveProxy.Pipelines.Store
  alias ReactiveProxy.Pipelines.Store.Flight
  alias ReactiveProxy.Settings

  require Body

  @type response :: %{
          status: 100..599,
          headers: [{String.t(), String.t()}],
          body: binary() | Body.t(),
          trailers: [{String.t(), String.t()}]
        }

  @doc "Stores `response` for `fill`: `:ok`, or `{:bypass, reason}` when it is not kept."
  @spec store(map(), response()) :: :ok | {:bypass, String.t()}
  def store(fill, response) do
    size = body_size(response.body)

    result =
      if size > max_body_bytes(fill),
        do: {:bypass, "too_large"},
        else: put(fill, response)

    finish(fill, result)
  end

  defp put(fill, response) do
    value = %{
      "status" => response.status,
      "headers" => response.headers |> end_to_end() |> pairs(),
      "body" => read(response.body),
      "trailers" => pairs(Map.get(response, :trailers) || [])
    }

    opts =
      [kind: :response, overrides: fill.limits] ++
        if(fill.ttl, do: [ttl: fill.ttl], else: [])

    case Store.put(fill.tenant, fill.ref, fill.key, value, opts) do
      :ok ->
        {:ok, value}

      {:error, :store_value_too_large} ->
        {:bypass, "too_large"}

      {:error, reason} ->
        Logger.error(
          "Pipeline response cache #{fill.cache_id}: the response was not stored: #{inspect(reason)}"
        )

        {:bypass, "aborted"}
    end
  end

  defp finish(fill, {:ok, value}) do
    with {flight_key, leader} <- fill.flight,
         do: Flight.complete(flight_key, leader, %{value: value, kind: :response, age_s: 0})

    :ok
  end

  defp finish(fill, {:bypass, _reason} = bypass) do
    with {flight_key, leader} <- fill.flight, do: Flight.abandon(flight_key, leader)
    Store.count_bypass(fill.tenant, fill.ref)
    bypass
  end

  defp max_body_bytes(fill) do
    tenant_cap = Settings.store_settings(fill.tenant).cache_max_body_bytes

    case Map.get(fill.limits || %{}, "max_body_bytes") do
      limit when is_integer(limit) -> min(limit, tenant_cap)
      _none -> tenant_cap
    end
  end

  defp body_size(body) when is_binary(body), do: byte_size(body)
  defp body_size(body) when Body.is_body(body), do: Body.size(body)
  defp body_size(_none), do: 0

  defp read(body) when is_binary(body), do: body
  defp read(body) when Body.is_body(body), do: Body.read(body)
  defp read(_none), do: <<>>

  @hop_by_hop ~w(connection keep-alive transfer-encoding content-length te trailer upgrade proxy-connection)

  # The end-to-end headers: what `Connection` names goes with it.
  defp end_to_end(headers) do
    named =
      for {name, value} <- headers,
          String.downcase(to_string(name)) == "connection",
          token <- value |> to_string() |> String.split(","),
          do: token |> String.trim() |> String.downcase()

    drop = @hop_by_hop ++ named
    Enum.reject(headers, fn {name, _value} -> String.downcase(to_string(name)) in drop end)
  end

  defp pairs(headers),
    do: Enum.map(headers, fn {name, value} -> [to_string(name), to_string(value)] end)
end
