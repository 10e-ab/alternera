defmodule Alternera.Search.FieldsTableColumnsTest do
  @moduledoc """
  The advanced-search fields that mirror the Search tables' columns: every
  column a table can show is also a field the builder offers. Each added
  field, with each of its operators, builds and runs against real rows; the
  HTTP exchange fields with rules of their own (milliseconds over a
  microsecond column, a pipeline part unknown on older rows, a vocabulary
  whose negation keeps NULL rows, the evaluation modes, the connection ids)
  are checked for what they match.
  """
  use Alternera.DataCase, async: true

  import Ash.Query

  alias Alternera.ListFixtures
  alias Alternera.Partition.UUIDv7
  alias Alternera.Proxy.CertificateError
  alias Alternera.Proxy.HttpExchange
  alias Alternera.Proxy.InboundConnection
  alias Alternera.Proxy.OutboundConnection
  alias Alternera.Proxy.WebSocketMessage
  alias Alternera.Proxy.WebSocketSession
  alias Alternera.Search.Fields
  alias Alternera.Search.QueryBuilder

  @added %{
    Fields.HttpExchange =>
      {HttpExchange, ~w(http2_stream_id answered_by upstream on_error pipeline_request_us
          pipeline_response_us pipeline_outbound_us pipeline_reductions pipeline_evaluation_time_us
          pipeline_evaluation_mode test_matching_time_us test_matching_mode test_kind draft_ran
          executed_test_id test_execution_id inbound_connection_id outbound_connection_id)},
    Fields.WebSocketSession =>
      {WebSocketSession,
       ~w(client_port messages_recording_skipped recording_stopped_reason instance_id)},
    Fields.WebSocketMessage =>
      {WebSocketMessage, ~w(opcode is_truncated is_masked is_compressed is_fragmented)},
    Fields.InboundConnection =>
      {InboundConnection,
       ~w(client_port local_port cipher_suite tls_session_resumed client_cert_fingerprint
          time_to_first_request_ms idle_ms_at_close goaway_error_code streams_refused_count
          instance_id key_exchange post_quantum client_offered_post_quantum)},
    Fields.OutboundConnection =>
      {OutboundConnection,
       ~w(server_cert_issuer cipher_suite tcp_connect_duration_us max_concurrent_streams
          instance_id key_exchange post_quantum)},
    Fields.CertificateError => {CertificateError, ~w(instance_id)}
  }

  setup do
    {:ok, tenant} =
      Alternera.Accounts.Tenant
      |> Ash.Changeset.for_create(:create, %{
        name: "Table Column Fields #{System.unique_integer([:positive])}"
      })
      |> Ash.create(authorize?: false)

    %{tenant: tenant}
  end

  describe "every added field" do
    setup %{tenant: tenant} do
      ListFixtures.create_http_exchange(tenant)
      session = ListFixtures.create_ws_session(tenant)
      ListFixtures.create_ws_message(tenant, session)
      ListFixtures.create_inbound_connection(tenant)
      ListFixtures.create_outbound_connection(tenant)
      ListFixtures.create_certificate_error(tenant)
      :ok
    end

    test "is offered and valid in its catalogue" do
      for {catalogue, {_resource, fields}} <- @added, field <- fields do
        config = catalogue.supported_fields()[field]
        assert config, "#{inspect(catalogue)} offers no #{field}"
        assert is_binary(config.label)
        assert config.operators != []
        assert catalogue.valid_field?(field), "#{inspect(catalogue)} refuses #{field}"
      end
    end

    test "builds and runs with each of its operators, negated or not", %{tenant: tenant} do
      for {catalogue, {resource, fields}} <- @added,
          field <- fields,
          config = catalogue.supported_fields()[field],
          operator <- config.operators,
          negate <- [false, true] do
        operator = Atom.to_string(operator)
        condition = cond(field, operator, value_for(config, operator))

        assert {:ok, :valid} = QueryBuilder.validate_query(tree([condition]), catalogue)

        assert {:ok, query} =
                 QueryBuilder.build_query(resource, tree([condition], negate), catalogue),
               "#{field} #{operator} did not build"

        # A catalogue returns the query unchanged for a condition it does not
        # handle, so a field that fell through would still build and run.
        {:ok, bare} = QueryBuilder.build_query(resource, tree([]), catalogue)
        assert query.filter != bare.filter, "#{field} #{operator} was ignored"

        assert is_list(read(query, tenant)), "#{field} #{operator} did not run"
      end
    end
  end

  describe "the HTTP exchange fields" do
    setup %{tenant: tenant} do
      inbound_id = Ecto.UUID.generate()
      outbound_id = Ecto.UUID.generate()
      test_id = Ecto.UUID.generate()

      rows = [
        # No pipeline, no test, nothing recorded about the upstream.
        {"plain", %{}},
        # Pipelines recorded before the `outbound` part existed.
        {"legacy",
         %{
           applied_pipeline_ids: [Ecto.UUID.generate()],
           metadata: %{"pipeline_time" => %{"match" => 10, "request" => 20, "response" => 30}}
         }},
        {"pipelined",
         %{
           applied_pipeline_ids: [Ecto.UUID.generate()],
           pipeline_evaluation_time_us: 1_500,
           pipeline_evaluation_mode: :compiled,
           metadata: %{
             "pipeline_time" => %{
               "match" => 5,
               "request" => 2_000,
               "response" => 400,
               "outbound" => 1_800,
               "reductions" => 70_000
             }
           },
           answered_by: "pipeline",
           upstream: "not_called",
           on_error: "answered",
           http2_stream_id: 7,
           inbound_connection_id: inbound_id,
           outbound_connection_id: outbound_id
         }},
        {"mocked",
         %{
           test_matching_time_us: 2_500,
           test_matching_mode: :interpreted,
           executed_test_id: test_id,
           metadata: %{"test_kind" => "mock"},
           upstream: "called",
           http2_stream_id: 1
         }}
      ]

      for {slug, extra} <- rows do
        ListFixtures.create_http_exchange(
          tenant,
          Map.put(extra, :url, "https://example.com/#{slug}")
        )
      end

      %{inbound_id: inbound_id, outbound_id: outbound_id, test_id: test_id}
    end

    test "the pipeline parts load as each row recorded them", %{tenant: tenant} do
      parts =
        HttpExchange
        |> QueryBuilder.search_stored_values()
        |> Ash.Query.load([:pipeline_request_us, :pipeline_response_us, :pipeline_outbound_us])
        |> read(tenant)
        |> Map.new(
          &{slug(&1), {&1.pipeline_request_us, &1.pipeline_response_us, &1.pipeline_outbound_us}}
        )

      assert parts == %{
               "plain" => {0, 0, 0},
               "legacy" => {20, 30, nil},
               "pipelined" => {2_000, 400, 1_800},
               "mocked" => {0, 0, 0}
             }
    end

    test "the durations filter in milliseconds, fractions included", %{tenant: tenant} do
      assert matching(tenant, "pipeline_request_us", "gte", "1") == ["pipelined"]
      assert matching(tenant, "pipeline_response_us", "gte", "0.3") == ["pipelined"]
      assert matching(tenant, "pipeline_outbound_us", "gt", "1.5") == ["pipelined"]
      assert matching(tenant, "pipeline_evaluation_time_us", "gte", "1.5") == ["pipelined"]
      assert matching(tenant, "test_matching_time_us", "gt", "2") == ["mocked"]
    end

    test "an outbound time unknown on an older row matches no comparison", %{tenant: tenant} do
      assert matching(tenant, "pipeline_outbound_us", "eq", "0") == ["mocked", "plain"]
      assert matching(tenant, "pipeline_outbound_us", "lt", "1") == ["mocked", "plain"]

      assert matching(tenant, "pipeline_outbound_us", "gte", "0") == [
               "mocked",
               "pipelined",
               "plain"
             ]
    end

    test "reductions compare as recorded, and unknown ones match nothing", %{tenant: tenant} do
      assert matching(tenant, "pipeline_reductions", "gt", "1000") == ["pipelined"]
      assert matching(tenant, "pipeline_reductions", "eq", "0") == ["mocked", "plain"]

      assert matching(tenant, "pipeline_reductions", "gte", "0") == [
               "mocked",
               "pipelined",
               "plain"
             ]
    end

    test "a negated vocabulary keeps the rows with no word", %{tenant: tenant} do
      assert matching(tenant, "upstream", "eq", "called") == ["mocked"]
      assert matching(tenant, "upstream", "not_eq", "called") == ["legacy", "pipelined", "plain"]
      assert matching(tenant, "answered_by", "eq", "pipeline") == ["pipelined"]
      assert matching(tenant, "answered_by", "not_eq", "cache") == all_rows()
      assert matching(tenant, "on_error", "not_eq", "answered") == ["legacy", "mocked", "plain"]
      assert matching(tenant, "test_kind", "eq", "mock") == ["mocked"]
      assert matching(tenant, "test_kind", "not_eq", "mock") == ["legacy", "pipelined", "plain"]
    end

    test "a draft is found by its reference and by the request's id", %{tenant: tenant} do
      id = "0190a2b4-7f00-7000-8000-0123456789ab"

      for {slug, draft} <- [
            {"drafted", %{"ran" => "draft", "request_id" => id, "reference" => "456789ab"}},
            {"saved", %{"ran" => "saved"}},
            {"refused", %{"refused" => "the token is not known"}}
          ] do
        ListFixtures.create_http_exchange(tenant, %{
          url: "https://example.com/#{slug}",
          metadata: %{"draft" => draft}
        })
      end

      assert matching(tenant, "draft_ran", "eq", "456789ab") == ["drafted"]
      assert matching(tenant, "draft_ran", "eq", id) == ["drafted"]
      assert matching(tenant, "draft_ran", "contains", "saved") == ["saved"]
      assert matching(tenant, "draft_ran", "eq", "refused") == ["refused"]
      refute "drafted" in matching(tenant, "draft_ran", "not_eq", id)
    end

    test "the row's NOT toggle negates a vocabulary the same way", %{tenant: tenant} do
      assert matching(tenant, "upstream", "eq", "called", true) == [
               "legacy",
               "pipelined",
               "plain"
             ]
    end

    test "the evaluation modes match the resource's atoms", %{tenant: tenant} do
      assert matching(tenant, "pipeline_evaluation_mode", "eq", "compiled") == ["pipelined"]

      assert matching(tenant, "pipeline_evaluation_mode", "not_eq", "compiled") ==
               ["legacy", "mocked", "plain"]

      assert matching(tenant, "test_matching_mode", "in", "compiled,interpreted") == ["mocked"]

      assert "no_host_tests" in QueryBuilder.supported_fields()["test_matching_mode"].values
    end

    test "the HTTP/2 stream id compares whole numbers", %{tenant: tenant} do
      assert matching(tenant, "http2_stream_id", "gt", "1") == ["pipelined"]
      assert matching(tenant, "http2_stream_id", "eq", "1") == ["mocked"]
    end

    test "the connection and test ids match their row", ctx do
      assert matching(ctx.tenant, "inbound_connection_id", "eq", ctx.inbound_id) == ["pipelined"]

      assert matching(
               ctx.tenant,
               "outbound_connection_id",
               "contains",
               String.slice(ctx.outbound_id, 0, 8)
             ) ==
               ["pipelined"]

      assert matching(ctx.tenant, "executed_test_id", "eq", ctx.test_id) == ["mocked"]

      assert matching(ctx.tenant, "inbound_connection_id", "not_eq", ctx.inbound_id) ==
               ["legacy", "mocked", "plain"]
    end
  end

  defp all_rows, do: ["legacy", "mocked", "pipelined", "plain"]

  # A value each operator accepts: the first word of an enum (two for a
  # list), a whole number, or a uuid, which a string field and a uuid field
  # both take.
  defp value_for(%{values: [first, second | _]}, op) when op in ["in", "not_in"],
    do: "#{first},#{second}"

  defp value_for(%{values: [first | _]}, _op), do: first
  defp value_for(%{type: :integer}, op) when op in ["in", "not_in"], do: "1,2"
  defp value_for(%{type: :integer}, _op), do: "1"
  defp value_for(_config, _op), do: Ecto.UUID.generate()

  defp matching(tenant, field, operator, value, negate \\ false) do
    {:ok, query} =
      QueryBuilder.build_query(
        QueryBuilder.search_stored_values(HttpExchange),
        tree([cond(field, operator, value)], negate),
        Fields.HttpExchange
      )

    query
    |> read(tenant)
    |> Enum.map(&slug/1)
    |> Enum.sort()
  end

  defp slug(exchange), do: exchange.url |> String.split("/") |> List.last()

  defp cond(field, operator, value),
    do: %{"field" => field, "operator" => operator, "value" => value, "enabled" => true}

  defp tree(conditions, negate \\ false) do
    %{
      "combinator" => "and",
      "not" => false,
      "enabled" => true,
      "conditions" => Enum.map(conditions, &Map.put(&1, "not", negate)),
      "groups" => []
    }
  end

  # Every traffic read must carry an id bound; an hour back covers the rows
  # the fixtures just wrote.
  defp read(query, tenant) do
    floor = UUIDv7.from_datetime(DateTime.add(DateTime.utc_now(), -1, :hour))

    query
    |> filter(id >= ^floor)
    |> Ash.read!(authorize?: false, tenant: tenant.id)
  end
end
