defmodule AlterneraProxyWeb.ViewerModalsTest do
  use ExUnit.Case, async: true

  alias AlterneraProxyWeb.PipelinesLive
  alias AlterneraProxyWeb.ProxyMonitorLive
  alias AlterneraProxyWeb.SearchLive
  alias AlterneraProxyWeb.TenantShowLive
  alias AlterneraProxyWeb.TestsLive
  alias AlterneraProxyWeb.ViewerModals

  @uuid "019a0b6e-7c1d-7f00-8000-0123456789ab"

  describe "params_for_route/2" do
    test "names each route's viewer-modal query parameters" do
      assert ViewerModals.params_for_route(ProxyMonitorLive, :index) == [
               "trace",
               "pipeline_executions"
             ]

      assert ViewerModals.params_for_route(SearchLive, :index) == ["pipeline_executions"]

      assert ViewerModals.params_for_route(PipelinesLive.Index, :index) == [
               "pipeline_executions"
             ]

      assert ViewerModals.params_for_route(TestsLive, :index) == ["execution_id"]

      assert ViewerModals.params_for_route(TenantShowLive, :show) == [
               "certificate",
               "ca_certificate"
             ]
    end

    test "a route of its own has no query parameter, and other actions none" do
      assert ViewerModals.params_for_route(TestsLive, :history) == []
      assert ViewerModals.params_for_route(TestsLive, :edit) == []
      # The pipeline editor shares the Executions modal's LiveView, not its URL.
      assert ViewerModals.params_for_route(PipelinesLive.Index, :edit) == []
    end
  end

  describe "from_params/3" do
    test "the open modal and the id it shows" do
      assert ViewerModals.from_params(ProxyMonitorLive, :index, %{"trace" => @uuid}) ==
               {:trace, @uuid}

      assert ViewerModals.from_params(SearchLive, :index, %{"pipeline_executions" => @uuid}) ==
               {:pipeline_executions, @uuid}

      assert ViewerModals.from_params(PipelinesLive.Index, :index, %{
               "pipeline_executions" => @uuid
             }) == {:pipeline_executions, @uuid}

      assert ViewerModals.from_params(TestsLive, :index, %{"execution_id" => @uuid}) ==
               {:test_execution, @uuid}

      assert ViewerModals.from_params(TenantShowLive, :show, %{"ca_certificate" => @uuid}) ==
               {:ca_certificate, @uuid}
    end

    test "the test version history from its path parameter" do
      assert ViewerModals.from_params(TestsLive, :history, %{"id" => @uuid}) ==
               {:test_history, @uuid}

      # The editor's path has the same parameter; it is not a viewer modal.
      assert ViewerModals.from_params(TestsLive, :edit, %{"id" => @uuid}) == nil
    end

    test "nothing when the parameter is absent or empty" do
      assert ViewerModals.from_params(ProxyMonitorLive, :index, %{}) == nil
      assert ViewerModals.from_params(ProxyMonitorLive, :index, %{"trace" => ""}) == nil
    end

    test "nothing for a value that is not id-like" do
      for value <- ["a/b", "a b", String.duplicate("a", 81), ["list"], %{"a" => "b"}] do
        assert ViewerModals.from_params(ProxyMonitorLive, :index, %{"trace" => value}) == nil,
               "accepted #{inspect(value)}"
      end
    end

    test "nothing on a route the parameter does not belong to" do
      assert ViewerModals.from_params(SearchLive, :index, %{"trace" => @uuid}) == nil
      assert ViewerModals.from_params(nil, nil, %{"trace" => @uuid}) == nil
    end
  end

  # A viewer modal's parameter must never be one of its page's filter keys:
  # the monitor strips a tab's filter keys from the URL on every filter change
  # (`{:url_params_changed, ...}`), which would close the modal, and a filter
  # change re-reads the list, which a modal parameter must not do (spec 066,
  # FR-014).
  test "no monitor viewer-modal parameter is a monitor filter key" do
    filter_keys = ProxyMonitorLive.tab_filter_keys() |> Map.values() |> List.flatten()

    for param <- ViewerModals.params_for_route(ProxyMonitorLive, :index) do
      refute param in filter_keys, "#{param} is a monitor filter key"
    end
  end

  test "every name and parameter is unique on its route" do
    for {route, entries} <- Enum.group_by(ViewerModals.all(), &{&1.view, &1.action}) do
      names = Enum.map(entries, & &1.name)
      keys = Enum.map(entries, &(Map.get(&1, :param) || &1.path_param))
      assert names == Enum.uniq(names), inspect(route)
      assert keys == Enum.uniq(keys), inspect(route)
    end
  end
end
