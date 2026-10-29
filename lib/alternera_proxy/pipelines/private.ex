defmodule AlterneraProxy.Pipelines.Private do
  @moduledoc """
  Private pipelines: a pipeline with `private: true` matches no request,
  whatever its host and conditions. Traffic never reaches it; it runs only
  when another pipeline's Call step names it (by id or name,
  `Pipelines.CallTargets`). It keeps a real host: the pipeline list groups
  it there, and the host still says which site it belongs to
  (`Pipelines.SiteUpstream`).

  `Pipelines.Matcher.matches?/2` refuses it, the compiler gives it no
  clause and the host index leaves it out (`Pipelines.Evaluator`), and
  `Pipelines.Nesting` never lets one wrap or be wrapped.

  Switching a pipeline to private in the editor or the flow view sets its
  `path` label (`Pipelines.PathLabel.key/0`) to `[private]` once
  (`path_label/0`), so grouping by path gathers the private pipelines; the
  label is an ordinary label after that, and nothing keeps it.
  """

  @path_label "[private]"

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
