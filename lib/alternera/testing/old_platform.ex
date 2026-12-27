defmodule Alternera.Testing.OldPlatform do
  @moduledoc """
  What the platform a pipeline took over from answers now, for a migration that
  is still compared where the pipeline answers (`Testing.MigrationComparison`).

  Nothing of the other platform is recorded there any more, so `ask/3` sends it
  a copy of each of the newest requests that only read (`GET` and `HEAD`: any
  other could do its work twice). A copy goes in at the migration's site inside
  this app (`Proxy.ForwardCall`), served as if the pipeline were not there, and
  is recorded with the request it copies as its `parent_exchange_id`. It is
  then a request the other platform handled, with the backend calls made for it,
  and is compared as those from before the switch are: what has changed in the
  backends since the client asked makes no difference.

  A copy has the client's own headers, so credentials the recording kept masked
  cannot be sent, and ones that have run out are refused. It carries no trace or
  correlation id of the request it copies, which would mix the two flows up.

  A request is copied once: a copy the other platform answered is used again.
  Copies are sent two at a time, and only when someone compares.
  """

  require Ash.Query
  require Logger

  alias Alternera.DataRedactor
  alias Alternera.HeaderUtils
  alias Alternera.Pipelines.MigrationSite
  alias Alternera.Pipelines.MigrationUnit
  alias Alternera.Plugin.Body
  alias Alternera.Proxy.ForwardCall
  alias Alternera.Proxy.HttpExchange
  alias Alternera.Proxy.OriginalRequest
  alias Alternera.Proxy.RecordedBody
  alias Alternera.Proxy.SiteCache
  alias Alternera.Settings
  alias Alternera.Testing.FlowBatch

  # The most requests taken from a site, and so the most copies one comparison
  # sends to it.
  @limit 50
  @concurrency 2
  @timeout_ms 30_000

  # How long the last copy's flow is left to end: a read rarely calls a backend
  # after it has answered.
  @quiet_seconds 5

  # How often, and how many times, the copies are looked for once they are sent.
  @wait_ms 200
  @waits 50

  # What says which request or connection a copied request was.
  @own_headers ~w(traceparent tracestate keep-alive)

  @type reason ::
          :masked
          | :request_body
          | :other_site
          | :not_sent
          | :not_recorded
          | :refused_sign_in
          | :not_answered

  @type asked :: %{
          ids: [String.t()],
          failed: [%{id: String.t(), reason: reason()}],
          copied: [String.t()],
          sent: non_neg_integer()
        }

  @doc "The seconds a copy's flow must have been still before it is compared."
  @spec quiet_seconds() :: non_neg_integer()
  def quiet_seconds, do: @quiet_seconds

  @doc """
  The exchanges that show what the other platform answers at `site`, whose
  `unit` has its pipeline loaded: `ids`, the newest reads that it handled itself
  and the copies of the others, `copied`, the requests those are of, and
  `failed`, the requests whose copy it did not answer. Options: `:actor` (required), who reads, and `:limit`, at most
  #{@limit}.
  """
  @spec ask(MigrationSite.t(), MigrationUnit.t(), keyword()) :: {:ok, asked()} | {:error, term()}
  def ask(site, unit, opts) do
    actor = Keyword.fetch!(opts, :actor)
    limit = min(Keyword.get(opts, :limit, @limit), @limit)

    only = &(read?(&1) and (by_pipeline?(&1, unit.pipeline_id) or handled?(&1)))
    picked = [actor: actor, limit: limit, only: only]

    with {:ok, %{ids: ids}} <- FlowBatch.requests_of_site(site.reverse_site_id, unit, picked),
         {:ok, requests} <- read(ids, unit, actor),
         {taken_over, own} = Enum.split_with(requests, &by_pipeline?(&1, unit.pipeline_id)),
         {:ok, before} <- copies(taken_over, site, unit, actor),
         {known, new} = Enum.split_with(taken_over, &is_map_key(before, &1.id)),
         {sent, unsent} = send_all(new, site, unit),
         {:ok, copied} <- await(sent, unit, actor) do
      results = for request <- new, id = sent[request.id], do: {request, copied[id]}
      {answered, refused} = Enum.split_with(results, fn {_, copy} -> reason(copy) == nil end)

      {:ok,
       %{
         ids:
           Enum.map(own, & &1.id) ++
             Enum.map(known, &before[&1.id]) ++ Enum.map(answered, fn {_, copy} -> copy.id end),
         failed:
           unsent ++
             for({request, copy} <- refused, do: %{id: request.id, reason: reason(copy)}),
         copied:
           Enum.map(known, & &1.id) ++ Enum.map(answered, fn {request, _} -> request.id end),
         sent: map_size(sent)
       }}
    end
  end

  @doc "Whether `exchange` was answered with pipeline `pipeline_id` in it."
  @spec by_pipeline?(map(), String.t()) :: boolean()
  def by_pipeline?(%{applied_pipeline_ids: ids}, pipeline_id),
    do: to_string(pipeline_id) in Enum.map(ids || [], &to_string/1)

  @doc """
  Whether the platform behind the site answered `exchange`: not this app, with a
  refusal, a mock or another pipeline's answer, and not an error in its place.
  """
  @spec handled?(map()) :: boolean()
  def handled?(%{upstream: nil, termination: termination}), do: termination == nil
  def handled?(%{upstream: upstream}), do: upstream in ~w(called replaced)

  @doc "Whether `exchange` only read, so that asking again changes nothing."
  @spec read?(map()) :: boolean()
  def read?(exchange), do: method(OriginalRequest.head_of_exchange(exchange)) in ~w(GET HEAD)

  @doc "Why a request's copy shows nothing, in words."
  @spec words(reason()) :: String.t()
  def words(:masked),
    do: "The recording masks headers or parts of the address, so the request cannot be sent again"

  def words(:request_body), do: "The request's body was not recorded whole"
  def words(:other_site), do: "The request's host is no longer the site's"
  def words(:not_sent), do: "The copy could not be sent"
  def words(:not_recorded), do: "The copy was not recorded"

  def words(:refused_sign_in),
    do: "The old platform refused the client's sign-in, which may have run out"

  def words(:not_answered), do: "The old platform did not answer"

  # -- Reading -------------------------------------------------------------------

  defp read([], _unit, _actor), do: {:ok, []}

  defp read(ids, unit, actor) do
    HttpExchange
    |> Ash.Query.filter(id in ^ids)
    |> Ash.Query.sort(id: :desc)
    |> all(unit, actor)
  end

  # The newest usable copy of each request, by the request's id.
  defp copies([], _site, _unit, _actor), do: {:ok, %{}}

  defp copies(requests, site, unit, actor) do
    ids = Enum.map(requests, & &1.id)
    # A copy is made after its request, and ids are in the order of time.
    from = Enum.min(ids)

    HttpExchange
    |> Ash.Query.filter(
      id >= ^from and parent_exchange_id in ^ids and direction == :reverse and
        reverse_site_id == ^site.reverse_site_id
    )
    |> Ash.Query.sort(id: :asc)
    |> all(unit, actor)
    |> case do
      {:ok, rows} ->
        {:ok,
         for(copy <- rows, reason(copy) == nil, into: %{}, do: {copy.parent_exchange_id, copy.id})}

      error ->
        error
    end
  end

  # The recorder writes a row a moment after the answer.
  defp await(sent, unit, actor, waits \\ @waits)
  defp await(sent, _unit, _actor, _waits) when map_size(sent) == 0, do: {:ok, %{}}

  defp await(sent, unit, actor, waits) do
    with {:ok, rows} <- read(Map.values(sent), unit, actor) do
      if length(rows) == map_size(sent) or waits == 0 do
        {:ok, Map.new(rows, &{&1.id, &1})}
      else
        Process.sleep(@wait_ms)
        await(sent, unit, actor, waits - 1)
      end
    end
  end

  defp all(query, unit, actor) do
    with {:error, error} <- Ash.read(query, actor: actor, tenant: unit.tenant_id) do
      Logger.error("Migration #{unit.id}: its requests were not read: #{inspect(error)}")
      {:error, error}
    end
  end

  # Why a copy is not the other platform's answer, nil when it is.
  defp reason(nil), do: :not_recorded
  defp reason(%{executed_test_id: id}) when not is_nil(id), do: :not_answered

  defp reason(%{upstream: "called", status_code: status}) when status in [401, 403],
    do: :refused_sign_in

  defp reason(%{upstream: "called", termination: nil}), do: nil
  defp reason(_copy), do: :not_answered

  # -- Sending -------------------------------------------------------------------

  # `{%{request id => copy id}, failed}`.
  defp send_all(requests, site, unit) do
    requests
    |> Task.async_stream(&{&1.id, send_copy(&1, site, unit)},
      max_concurrency: @concurrency,
      # The call has its own.
      timeout: :infinity
    )
    |> Enum.reduce({%{}, []}, fn
      {:ok, {id, {:ok, copy_id}}}, {sent, failed} ->
        {Map.put(sent, id, copy_id), failed}

      {:ok, {id, {:error, reason}}}, {sent, failed} ->
        {sent, [%{id: id, reason: reason} | failed]}
    end)
  end

  defp send_copy(request, site, unit) do
    head = OriginalRequest.head_of_exchange(request)

    with :ok <- unmasked(head),
         {:ok, body} <- body(request),
         {:ok, entry} <- entry(head, site) do
      id = Uniq.UUID.uuid7()

      call = %{
        method: method(head),
        url: head.url,
        tenant_id: unit.tenant_id,
        headers: headers(head, unit.tenant_id),
        body: body,
        timeout_ms: @timeout_ms,
        depth: 0,
        in_app: true,
        parent_exchange_id: request.id,
        environment: {:chosen, site.reverse_site.environment_id},
        door: {:site, entry},
        without_pipeline: %{id: unit.pipeline_id, name: unit.pipeline.name}
      }

      # The answer is read from the recording.
      case ForwardCall.request(call, exchange_id: id, cap: :infinity) do
        {:ok, response} ->
          response.body |> Body.wrap() |> Body.release()
          {:ok, id}

        error ->
          Logger.warning(
            "Migration #{unit.id}: request #{request.id} could not be copied: #{inspect(error)}"
          )

          {:error, :not_sent}
      end
    end
  end

  # The copy goes in at the migration's site: a request to a host that is no
  # longer the site's would be another platform's.
  defp entry(%{url: url}, site) do
    with :no_match <- SiteCache.entry_of(site.reverse_site, URI.parse(url || "").host),
         do: {:error, :other_site}
  end

  defp body(request) do
    with {:error, reason} <- RecordedBody.read(request, :request) do
      Logger.info(
        "Request #{request.id} is not copied: its body #{RecordedBody.describe(reason)}"
      )

      {:error, :request_body}
    end
  end

  defp unmasked(%{url: url, headers: headers}) do
    mask = DataRedactor.redacted_value()
    texts = [url, decoded(url || "") | Enum.map(headers, fn {_name, value} -> value end)]

    if Enum.any?(texts, &(is_binary(&1) and String.contains?(&1, mask))),
      do: {:error, :masked},
      else: :ok
  end

  # A client's URL may have a "%" that is no escape, which `URI.decode/1` raises on.
  defp decoded(url) do
    Regex.replace(~r/%([0-9a-fA-F]{2})/, url, fn _escape, hex ->
      <<String.to_integer(hex, 16)>>
    end)
  end

  defp headers(%{headers: headers}, tenant_id) do
    dropped =
      ForwardCall.framing_headers() ++
        @own_headers ++ List.wrap(Settings.get_correlation_header(tenant_id))

    for {name, value} <- headers,
        not HeaderUtils.lower_in?(name, dropped),
        one <- List.wrap(value),
        do: {name, to_string(one)}
  end

  defp method(head), do: head.method |> to_string() |> String.upcase()
end
