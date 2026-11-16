defmodule AlterneraProxy.Assistant.PageContextWorkbenchTest do
  @moduledoc """
  The Workbench's tabs in the page context: the key of the tab in focus and
  of the other panes' drawn tabs, Workbench keys only; the prompt line that
  names them, and how to read the one in focus. Several editors can be open
  in the Workbench at once, each in its own editing session, and only this
  says which one the user is looking at.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.Assistant.PageContext

  @pipeline "019a0b6e-7c1d-7f00-8000-0123456789ab"
  @other "019a0b6e-7c1d-7f00-8000-0123456789cd"

  defp prompt(context, data_access \\ :masked),
    do: PageContext.system_prompt(context, data_access: data_access)

  defp context(fields),
    do: PageContext.new([tenant_id: "t", page: :proxy_monitor, path: "/monitor"] ++ fields)

  describe "new/1" do
    test "keeps the tab in focus and the other drawn tabs" do
      assert %PageContext{
               workbench_tab: "pipeline-flow:" <> @pipeline,
               workbench_shown: ["pipeline-history:" <> @other]
             } =
               context(
                 workbench_tab: "pipeline-flow:#{@pipeline}",
                 workbench_shown: ["pipeline-history:#{@other}"]
               )
    end

    test "keeps a key of ids joined by colons or dots" do
      key = "proxy-user:#{@pipeline}:#{@other}"
      assert %PageContext{workbench_tab: ^key} = context(workbench_tab: key)

      key = "release-compare:live..saved"
      assert %PageContext{workbench_tab: ^key} = context(workbench_tab: key)
    end

    test "keeps Replay's keys, with the pipeline it sends through" do
      for key <- [
            "replay:#{@other}",
            "replay:#{@other}?pipeline=#{@pipeline}",
            "replay:copy:#{@other}?pipeline=#{@pipeline}",
            "replay:new?pipeline=#{@pipeline}"
          ] do
        assert %PageContext{workbench_tab: ^key} = context(workbench_tab: key)
      end
    end

    test "drops what is not a Workbench key" do
      for value <- [
            "replay:new?pipeline=a b",
            "replay:new?other=x",
            "pipeline",
            "a b:c",
            "Pipeline:x",
            "trace:a/b",
            "trace:" <> String.duplicate("a", 121),
            7
          ] do
        assert %PageContext{workbench_tab: nil} = context(workbench_tab: value)
      end

      assert %PageContext{workbench_shown: ["trace:" <> @other]} =
               context(workbench_shown: ["a b:c", "trace:#{@other}"])
    end

    test "has no tabs by default" do
      assert %PageContext{workbench_tab: nil, workbench_shown: []} = context([])
    end
  end

  describe "the prompt" do
    test "names the flow view in focus and its pipeline, and how to read it" do
      prompt = prompt(context(workbench_tab: "pipeline-flow:#{@pipeline}"))

      assert prompt =~
               "Workbench in front of the page, its tab in focus: the flow view of pipeline " <>
                 "#{@pipeline} (key pipeline-flow:#{@pipeline})"

      assert prompt =~ "they mean pipeline #{@pipeline}, the one in focus"
      assert prompt =~ "get_pipeline_text (pipeline_id = #{@pipeline})"
      assert prompt =~ "document_id #{@pipeline}"
    end

    test "names the other panes' tabs apart from the one in focus" do
      prompt =
        prompt(
          context(
            workbench_tab: "pipeline-flow:#{@pipeline}",
            workbench_shown: ["pipeline-history:#{@other}"]
          )
        )

      assert prompt =~ "its tab in focus: the flow view of pipeline #{@pipeline}"

      assert prompt =~
               "also shown in another Workbench pane: the version history of pipeline #{@other}"

      refute prompt =~ "they mean pipeline #{@other}"
    end

    test "a new pipeline's draft is named by its document id" do
      prompt = prompt(context(workbench_tab: "pipeline-flow:new:#{@pipeline}"))

      assert prompt =~
               "not saved yet: its draft is the editing session of kind pipeline " <>
                 "with document_id new:#{@pipeline}."

      refute prompt =~ "get_pipeline_text (pipeline_id = new:"
    end

    test "a test editor's draft is named by its document id" do
      assert prompt(context(workbench_tab: "test:#{@pipeline}")) =~
               "editing session of kind test with document_id #{@pipeline}."
    end

    test "an exchange tab says how to read it only where traffic may be read" do
      assert prompt(context(workbench_tab: "trace:#{@pipeline}"), :masked) =~
               "Read that exchange with search_http_proxy_logs (id = #{@pipeline}), then the trace"

      config_only = prompt(context(workbench_tab: "trace:#{@pipeline}"), :config_only)
      assert config_only =~ "the trace of exchange #{@pipeline}"
      refute config_only =~ "search_http_proxy_logs"
    end

    test "a tab of an unknown type is named by its key" do
      assert prompt(context(workbench_tab: "notebook:abc")) =~
               "its tab in focus: a notebook tab (key notebook:abc)"
    end

    test "names a Replay tab, its exchange and its pipeline" do
      key = "replay:copy:#{@other}?pipeline=#{@pipeline}"
      prompt = prompt(context(workbench_tab: key))

      assert prompt =~
               "its tab in focus: Replay of a copy of exchange #{@other} through pipeline " <>
                 "#{@pipeline} (key #{key})"

      assert prompt =~ "Read that exchange with search_http_proxy_logs (id = #{@other})."

      assert prompt(context(workbench_tab: "replay:new?pipeline=#{@pipeline}")) =~
               "Replay of a new request through pipeline #{@pipeline}"
    end

    test "the page's own hints give way to the tab in focus" do
      prompt =
        prompt(
          context(
            pipeline_id: @other,
            exchange_id: @other,
            workbench_tab: "pipeline-flow:#{@pipeline}"
          )
        )

      # The page's fields are still named, behind the Workbench.
      assert prompt =~ "pipeline #{@other}"
      refute prompt =~ "Read that pipeline with get_pipeline_text."
      refute prompt =~ "get_pipeline_text with exchange_id"
      assert prompt =~ "they mean pipeline #{@pipeline}, the one in focus"
    end

    test "without a tab in focus the page's hints stay" do
      assert prompt(context(pipeline_id: @other)) =~
               "Read that pipeline with get_pipeline_text."
    end

    test "without a tab in focus nothing is said of the Workbench" do
      refute prompt(context([])) =~ "Workbench"
    end
  end
end
