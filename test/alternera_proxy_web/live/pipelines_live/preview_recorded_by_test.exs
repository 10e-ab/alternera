defmodule AlterneraProxyWeb.PipelinesLive.PreviewRecordedByTest do
  @moduledoc """
  The preview's upstream node names who made the recorded response when
  the upstream did not (`PreviewPanel.recorded_by/1`), instead of calling
  every recorded response "from the upstream".
  """
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias AlterneraProxyWeb.PipelinesLive.PreviewPanel

  describe "recorded_by/1" do
    test "reads who answered from what the exchange records" do
      assert PreviewPanel.recorded_by(%{answered_by: "cache", upstream: "not_called"}) == :cache

      assert PreviewPanel.recorded_by(%{answered_by: "pipeline", upstream: "not_called"}) ==
               :pipeline

      assert PreviewPanel.recorded_by(%{answered_by: "pipeline", upstream: "replaced"}) ==
               :replaced

      assert PreviewPanel.recorded_by(%{answered_by: nil, upstream: "not_called"}) == :proxy
      assert PreviewPanel.recorded_by(%{answered_by: nil, upstream: "failed"}) == :failed

      assert PreviewPanel.recorded_by({:ok, %{answered_by: nil, upstream: "not_called"}}) ==
               :proxy
    end

    test "the upstream's own response, or one recorded before those columns, is nil" do
      assert PreviewPanel.recorded_by(%{answered_by: nil, upstream: "called"}) == nil
      assert PreviewPanel.recorded_by(%{}) == nil
      assert PreviewPanel.recorded_by(:gone) == nil
      assert PreviewPanel.recorded_by(nil) == nil
    end
  end

  describe "the upstream node's line" do
    defp line(recorded) do
      html =
        render_component(&PreviewPanel.upstream_node/1,
          id: "n",
          prefix: "n",
          upstream: %{state: "recorded", forwarded: %{method: "GET", url: "http://h/x"}},
          recorded: Map.merge(%{status: 404, at: nil, exchange_id: nil}, recorded)
        )

      html |> LazyHTML.from_fragment() |> LazyHTML.query("#n-output") |> LazyHTML.text()
    end

    test "the upstream's response says so" do
      assert line(%{}) =~ "404 from the upstream"
    end

    test "the proxy's own answer does not claim the upstream" do
      text = line(%{by: :proxy})
      assert text =~ "404 answered by the proxy: the upstream was not called"
      refute text =~ "from the upstream"
    end

    test "a pipeline's answer and a cache hit say so" do
      assert line(%{by: :pipeline}) =~ "404 answered by a pipeline: the upstream was not called"

      assert line(%{by: :replaced}) =~
               "answered by a pipeline, in place of the upstream's response"

      assert line(%{by: :cache}) =~ "404 from the response cache: the upstream was not called"
    end
  end
end
