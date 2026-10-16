defmodule ReactiveProxy.SearchRepoTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.SearchRepo

  describe "init/2" do
    test "sets statement_timeout from :statement_timeout_ms" do
      {:ok, config} = SearchRepo.init(:runtime, statement_timeout_ms: 120_000)

      assert config[:parameters][:statement_timeout] == "120000ms"
    end

    test "defaults statement_timeout to 30 s and keeps other parameters" do
      {:ok, config} = SearchRepo.init(:runtime, parameters: [application_name: "rp"])

      assert config[:parameters][:statement_timeout] == "30000ms"
      assert config[:parameters][:application_name] == "rp"
    end
  end

  test "query_timeout_ms/0 leaves PostgreSQL room to cancel first" do
    assert SearchRepo.query_timeout_ms() == SearchRepo.statement_timeout_ms() + 5_000
  end
end
