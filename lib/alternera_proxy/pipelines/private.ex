defmodule AlterneraProxy.Pipelines.Private do
  @moduledoc """
  Private pipelines: a pipeline with `private: true` matches no request,
  whatever its host and conditions. Traffic never reaches it; it runs only
  when another pipeline's Call step or a script's `pipeline.call` names it
  (by id or name, `Pipelines.CallTargets`). It keeps a real host: the pipeline list groups
  it there, and the host still says which site it belongs to
  (`Pipelines.SiteUpstream`).

  `Pipelines.Matcher.matches?/2` refuses it, the compiler gives it no
  clause and the host index leaves it out (`Pipelines.Evaluator`), and
  `Pipelines.Nesting` never lets one wrap or be wrapped.

  Switching a pipeline to private in the editor or the flow view sets its
  `path` label (`Pipelines.PathLabel.key/0`) to `[private]` once
  (`path_label/0`), so grouping by path gathers the private pipelines; the
  label is an ordinary label after that, and nothing keeps it. A tool or a
  draft sets no label by itself: the assistant's guidance and the pipeline
  guide tell a model to set `path` and a `host` label.

  Since it only ever runs as a call, a save does not warn that requests
  fail `no_response` (`Pipelines.FlowCheck`) or that nothing calls it yet
  (`Changes.ValidateSections`).
  """

  @path_label "[private]"

  @doc """
  What a model must know about private pipelines, as the pipeline guide
  says it (`Mcp.PipelineGuide`, topic private_pipelines). The assistant's
  system prompt says `prompt_line/0` instead.
  """
  @spec model_guidance() :: String.t()
  def model_guidance do
    "A pipeline that should run only when another pipeline calls it (with a Call step or Lua " <>
      "pipeline.call) must be private: set private: true (set_meta field private in a draft, or " <>
      "Private in the editor). A private pipeline matches no request, whatever its host and " <>
      "conditions. Give it a label host with the host of the pipelines that call it, so that it " <>
      "groups with them, and a label path with the value #{@path_label}. Do not imitate this " <>
      "with a fake host, an .invalid host, or a condition that can never match. Before building " <>
      "a helper pipeline, check that private is set."
  end

  @doc """
  The assistant's system prompt's sentence on private pipelines
  (`Assistant.PageContext`): a model that never reads the guide must still
  know a helper is private, a trap that fails silently; the rest is in the
  recipe it names, a whole helper and its caller with a passing test.
  """
  @spec prompt_line() :: String.t()
  def prompt_line do
    "A pipeline that runs only when another calls it (a Call step or Lua pipeline.call) must " <>
      "be private, never a fake or .invalid host or a condition that cannot match: copy " <>
      "get_pipeline_guide topic recipe:a_private_helper_and_its_call_step."
  end

  @doc "The `path` label a pipeline gets when it is switched to private."
  @spec path_label() :: String.t()
  def path_label, do: @path_label

  @doc """
  Whether a pipeline is private: a pipeline struct or a map with
  `:private` or `"private"` (a stored or compiled form).
  """
  @spec private?(map() | nil) :: boolean()
  def private?(%{} = pipeline),
    do: Map.get(pipeline, :private, Map.get(pipeline, "private")) == true

  def private?(_pipeline), do: false
end
