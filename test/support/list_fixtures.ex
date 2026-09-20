defmodule ReactiveProxy.ListFixtures do
  @moduledoc """
  Row fixtures for the filterable list pages.

  Nine test files carry their own near-identical private `create_http_exchange`,
  each with slightly different defaults, so a change to the resource has to be
  found in nine places and a filter test can silently depend on a default its
  neighbour does not set. New list tests use these; the private copies are
  removed as each file is next edited rather than in one sweep.
  """

  alias ReactiveProxy.Proxy.HttpExchange

  @doc """
  Inserts one HTTP exchange for `tenant` and returns the created record.

  Defaults describe a plain completed GET so that a test only states the
  fields its filter actually looks at. Note that `:id` is a
  `uuid_v7_primary_key` and is *not* settable: the monitor's date-range
  filter bounds on that id, so a row's effective timestamp for that filter is
  always its insert time, whatever `:requested_at` says.
  """
  def create_http_exchange(tenant, attrs \\ %{}) do
    attrs =
      Map.merge(
        %{
          tenant_id: tenant_id(tenant),
          method: "GET",
          url: "https://example.com/",
          status_code: 200,
          response_time_us: 1_000,
          client_ip: "127.0.0.1",
          client_protocol: "HTTP/1.1",
          upstream_protocol: "HTTP/1.1",
          direction: :forward,
          request_headers: %{"user-agent" => "test-client"},
          response_headers: %{"content-type" => "application/json"},
          query_params: %{},
          request_body_size: 0,
          response_body_size: 0,
          requested_at: DateTime.utc_now(),
          responded_at: DateTime.utc_now()
        },
        Map.new(attrs)
      )

    HttpExchange
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.create!(authorize?: false, tenant: attrs.tenant_id)
  end

  @doc """
  Rebuilds `record` in the shape the recorder broadcasts for a live row.

  A live exchange does not arrive as the database row: it arrives as a plain
  map carrying *previews* of the bodies rather than the stored text columns.
  `exchange_passes_filters?/4` reads `:request_text_body` first and falls back
  to `:request_body_preview`, so pushing the database struct straight back at
  the LiveView would quietly test the wrong branch. The id is preserved, which
  is what lets a test compare the live rows against the queried rows by id.

  Keep this a superset of every field the predicate reads, and in step with
  the payload `ReactiveProxy.Proxy.ExchangeBuffer` actually broadcasts — a
  field missing here does not raise, it just makes the row silently fail a
  filter that the database would have matched.
  """
  def broadcast_shape(record) do
    %{
      id: record.id,
      method: record.method,
      url: record.url,
      status_code: record.status_code,
      response_time_us: record.response_time_us,
      upstream_protocol: record.upstream_protocol,
      client_protocol: record.client_protocol,
      request_headers: record.request_headers,
      response_headers: record.response_headers,
      query_params: record.query_params,
      request_body_preview: record.request_text_body,
      response_body_preview: record.response_text_body,
      request_body_size: record.request_body_size,
      response_body_size: record.response_body_size,
      inbound_connection_id: record.inbound_connection_id,
      outbound_connection_id: record.outbound_connection_id,
      requested_at: record.requested_at,
      responded_at: record.responded_at,
      direction: record.direction,
      termination: record.termination,
      termination_phase: record.termination_phase,
      termination_reason: record.termination_reason,
      rules_applied: record.rules_applied,
      applied_rule_ids: List.wrap(record.applied_rule_ids)
    }
  end

  @doc """
  Removes every HTTP exchange belonging to `tenant`.

  Property tests reseed between runs inside a single sandboxed test, so they
  need a cheap reset that does not tear the sandbox down.
  """
  def delete_http_exchanges(tenant) do
    import Ecto.Query, only: [from: 2]

    ReactiveProxy.Repo.delete_all(
      from(e in "http_exchanges", where: e.tenant_id == type(^tenant_id(tenant), :binary_id))
    )

    :ok
  end

  defp tenant_id(%{id: id}), do: id
  defp tenant_id(id) when is_binary(id), do: id
end
