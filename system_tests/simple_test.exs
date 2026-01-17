# Super simple test to verify basic proxy flow
Code.require_file("system_tests/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

require Logger
import Ecto.Query

defmodule SimpleTest do
  alias ReactiveProxy.SystemTest.SystemTestHelper
  alias ReactiveProxy.Proxy.HttpExchange
  require Ash.Query

  def run do
    IO.puts("\n=== Simple System Test ===\n")

    tenant_id = "b2512db0-3bef-42ec-a13f-02925c297063"
    IO.puts("Tenant ID: #{tenant_id}")

    # 1. Raw Ecto query (no Ash)
    IO.puts("\n1. Raw Ecto query:")

    query =
      from(e in "http_exchanges",
        where: e.tenant_id == type(^tenant_id, Ecto.UUID),
        select: %{id: e.id, url: e.url, status_code: e.status_code},
        order_by: [desc: e.requested_at],
        limit: 5
      )

    result = ReactiveProxy.Repo.all(query)
    IO.puts("   Found #{length(result)} exchanges via raw Ecto")

    Enum.each(result, fn r ->
      IO.puts("   -> #{inspect(r)}")
    end)

    # 2. Ash query
    IO.puts("\n2. Ash query:")

    case HttpExchange
         |> Ash.Query.filter(tenant_id == ^tenant_id)
         |> Ash.Query.sort(requested_at: :desc)
         |> Ash.Query.limit(5)
         |> Ash.read(authorize?: false, tenant: tenant_id) do
      {:ok, exchanges} ->
        IO.puts("   Found #{length(exchanges)} exchanges via Ash")

        Enum.each(exchanges, fn e ->
          IO.puts("   -> #{e.id}: #{e.url}")
        end)

      {:error, err} ->
        IO.puts("   Ash error: #{inspect(err)}")
    end

    # 3. Ash query without tenant option
    IO.puts("\n3. Ash query (no tenant option):")

    case HttpExchange
         |> Ash.Query.filter(tenant_id == ^tenant_id)
         |> Ash.Query.sort(requested_at: :desc)
         |> Ash.Query.limit(5)
         |> Ash.read(authorize?: false) do
      {:ok, exchanges} ->
        IO.puts("   Found #{length(exchanges)} exchanges via Ash (no tenant)")

        Enum.each(exchanges, fn e ->
          IO.puts("   -> #{e.id}: #{e.url}")
        end)

      {:error, err} ->
        IO.puts("   Ash error: #{inspect(err)}")
    end
  end
end

SimpleTest.run()
