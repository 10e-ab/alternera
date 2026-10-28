defmodule AlterneraProxy.SearchRepoTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.SearchRepo

  describe "init/2" do
    test "sets statement_timeout and the query timeout from :statement_timeout_ms" do
      {:ok, config} = SearchRepo.init(:runtime, statement_timeout_ms: 120_000)

      assert config[:parameters][:statement_timeout] == "120000ms"
      assert config[:timeout] == 125_000
    end

    test "defaults to 30 s and keeps other parameters" do
      {:ok, config} = SearchRepo.init(:runtime, parameters: [application_name: "rp"])

      assert config[:parameters][:statement_timeout] == "30000ms"
      assert config[:parameters][:application_name] == "rp"
      assert config[:timeout] == 35_000
    end

    test "an explicit :timeout in the config wins" do
      {:ok, config} = SearchRepo.init(:runtime, statement_timeout_ms: 1_000, timeout: 60_000)

      assert config[:timeout] == 60_000
    end
  end

  describe "a running repo" do
    # A private instance outside the sandbox: the sandbox pool would hold every
    # query inside a test transaction on a connection opened with the test
    # config, not the one under test.
    setup do
      pid =
        start_supervised!(
          {SearchRepo,
           name: nil, pool: DBConnection.ConnectionPool, pool_size: 1, statement_timeout_ms: 1_000}
        )

      SearchRepo.put_dynamic_repo(pid)
      :ok
    end

    test "PostgreSQL cancels a query past the configured statement_timeout" do
      assert %{rows: [["1s"]]} = SearchRepo.query!("SHOW statement_timeout")

      assert {:error, %Postgrex.Error{postgres: %{code: :query_canceled}}} =
               SearchRepo.query("SELECT pg_sleep(3)")
    end
  end
end
