defmodule AlterneraProxy.Search.Fields.CertificateErrorTest do
  @moduledoc """
  The SSL error advanced-search catalogue, run through the generic tree
  walker against real rows: every field and operator, the conversion of
  string values to the resource's atoms, and what the catalogue refuses.
  """
  use AlterneraProxy.DataCase, async: true

  import Ash.Query

  alias AlterneraProxy.ListFixtures
  alias AlterneraProxy.Partition.UUIDv7
  alias AlterneraProxy.Proxy.CertificateError
  alias AlterneraProxy.Search.Fields
  alias AlterneraProxy.Search.QueryBuilder

  setup do
    {:ok, tenant} =
      AlterneraProxy.Accounts.Tenant
      |> Ash.Changeset.for_create(:create, %{
        name: "SSL Fields #{System.unique_integer([:positive])}"
      })
      |> Ash.create(authorize?: false)

    exchange_id = Ash.UUIDv7.generate()

    expired =
      ListFixtures.create_certificate_error(tenant, %{
        host: "old.example.test",
        error_type: :expired,
        error_message: "certificate has expired",
        http_exchange_id: exchange_id
      })

    ca =
      ListFixtures.create_certificate_error(tenant, %{
        host: "api.example.test",
        port: 8443,
        error_type: :unknown_ca,
        error_message: "unable to get local issuer certificate"
      })

    client =
      ListFixtures.create_certificate_error(tenant, %{
        host: "phone.example.test",
        error_direction: :client_handshake,
        error_type: :alert_unknown_ca,
        error_message: "Client does not trust the proxy's CA certificate"
      })

    %{tenant: tenant, expired: expired, ca: ca, client: client, exchange_id: exchange_id}
  end

  describe "apply_condition/5 through QueryBuilder.build_query/3" do
    test "host contains and equals; not_contains is the complement", ctx do
      assert ids(ctx, [cond("host", "contains", "api.")]) == [ctx.ca.id]
      assert ids(ctx, [cond("host", "eq", "old.example.test")]) == [ctx.expired.id]

      assert ids(ctx, [cond("host", "not_contains", "api.")]) ==
               Enum.sort([ctx.expired.id, ctx.client.id])
    end

    test "error_message contains is case-insensitive", ctx do
      assert ids(ctx, [cond("error_message", "contains", "EXPIRED")]) == [ctx.expired.id]
    end

    test "error_direction and error_type take their stored names", ctx do
      assert ids(ctx, [cond("error_direction", "eq", "client_handshake")]) == [ctx.client.id]

      assert ids(ctx, [cond("error_direction", "not_eq", "client_handshake")]) ==
               Enum.sort([ctx.expired.id, ctx.ca.id])

      assert ids(ctx, [cond("error_type", "in", ["unknown_ca", "alert_unknown_ca"])]) ==
               Enum.sort([ctx.ca.id, ctx.client.id])

      # A comma-separated string is a list too, as the enum widget sends it.
      assert ids(ctx, [cond("error_type", "not_in", "unknown_ca, alert_unknown_ca")]) ==
               [ctx.expired.id]
    end

    test "a value the resource does not know fails the search instead of reaching the database" do
      structure = tree([cond("error_type", "eq", "no_such_type")])

      assert {:error, _} =
               QueryBuilder.build_query(CertificateError, structure, Fields.CertificateError)
    end

    test "port compares whole numbers", ctx do
      assert ids(ctx, [cond("port", "gt", "443")]) == [ctx.ca.id]
      assert ids(ctx, [cond("port", "in", "8443,9443")]) == [ctx.ca.id]
    end

    test "the ids take equality and a text fragment", ctx do
      assert ids(ctx, [cond("id", "eq", ctx.client.id)]) == [ctx.client.id]
      assert ids(ctx, [cond("http_exchange_id", "eq", ctx.exchange_id)]) == [ctx.expired.id]

      # The trailing characters: the leading ones are a millisecond timestamp
      # that every fixture written in the same instant shares.
      fragment = String.slice(ctx.ca.id, -12, 12)
      assert ids(ctx, [cond("id", "contains", fragment)]) == [ctx.ca.id]
    end
  end

  describe "a bar in a contains value" do
    test "matches a host or message holding either term", ctx do
      assert ids(ctx, [cond("host", "contains", "old.|phone.")]) ==
               Enum.sort([ctx.expired.id, ctx.client.id])

      assert ids(ctx, [cond("error_message", "contains", "expired|issuer")]) ==
               Enum.sort([ctx.expired.id, ctx.ca.id])
    end
  end

  describe "the catalogue" do
    test "validate_query/2 refuses an HTTP field and accepts every SSL error field" do
      assert {:error, _} =
               QueryBuilder.validate_query(
                 tree([cond("method", "eq", "GET")]),
                 Fields.CertificateError
               )

      for {field, config} <- Fields.CertificateError.supported_fields() do
        assert {:ok, :valid} =
                 QueryBuilder.validate_query(
                   tree([cond(field, Atom.to_string(hd(config.operators)), "x")]),
                   Fields.CertificateError
                 )
      end
    end

    test "a new condition starts on host, a field this type has and that takes contains" do
      field = Fields.CertificateError.default_field()
      assert field == "host"
      assert :contains in Fields.CertificateError.supported_fields()[field].operators
      refute Fields.CertificateError.valid_field?("url")
    end

    test "the enum values are the resource's own" do
      values = Fields.CertificateError.supported_fields()["error_type"].values
      assert "proxy_client_cert_rejected" in values
      assert length(values) == length(Fields.CertificateError.error_types())

      assert Fields.CertificateError.supported_fields()["error_direction"].values ==
               ["upstream", "client_handshake"]
    end
  end

  defp cond(field, operator, value),
    do: %{"field" => field, "operator" => operator, "value" => value, "enabled" => true}

  defp tree(conditions) do
    %{
      "combinator" => "and",
      "not" => false,
      "enabled" => true,
      "conditions" => conditions,
      "groups" => []
    }
  end

  defp ids(ctx, conditions), do: run(ctx, tree(conditions))

  # Every traffic read must carry an id bound; an hour back covers the rows
  # the fixtures just wrote.
  defp run(ctx, structure) do
    {:ok, query} =
      QueryBuilder.build_query(CertificateError, structure, Fields.CertificateError)

    floor = UUIDv7.from_datetime(DateTime.add(DateTime.utc_now(), -1, :hour))

    query
    |> filter(id >= ^floor)
    |> Ash.read!(authorize?: false, tenant: ctx.tenant.id)
    |> Enum.map(& &1.id)
    |> Enum.sort()
  end
end
