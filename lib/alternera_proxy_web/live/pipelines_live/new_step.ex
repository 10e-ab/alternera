defmodule AlterneraProxyWeb.PipelinesLive.NewStep do
  @moduledoc """
  What a step added from a picker starts as, in the editor
  (`Editor.Events`) and the flow (`FlowEditing`): the settings its plugin
  starts with on its side, and the stored node of a new container.
  """

  alias AlterneraProxy.Plugins.Script.Starter
  alias AlterneraProxyWeb.PipelinesLive.Editor.Draft
  alias AlterneraProxyWeb.PipelinesLive.Plugins.RequestEditor

  @doc """
  The settings a step of plugin `id` starts with on `side` (`"request"`,
  `"answer"`, `"response"`, `"on_error"`). A Script starts with a script
  that returns its side's body as it is (the editor puts the starter of
  its input in place of it when there is one); a Request names the proxy
  user when `granted` holds exactly one.
  """
  @spec initial_settings(String.t(), String.t(), list()) :: map()
  def initial_settings("request", _side, granted), do: RequestEditor.initial_settings(granted)
  def initial_settings(id, side, _granted), do: initial_settings(id, side)

  defp initial_settings("rewrite", _side), do: %{"rewrites" => []}
  defp initial_settings("transform", _side), do: %{"actions" => []}
  defp initial_settings("map", _side), do: %{"fields" => []}

  defp initial_settings("script", side) do
    %{
      "language" => "lua",
      "mode" => "full_body",
      "source" => Starter.default_source(Draft.side_atom(side))
    }
  end

  defp initial_settings("respond", _side), do: %{"status" => 200}
  defp initial_settings("return", _side), do: %{"value" => ""}
  defp initial_settings("validate", _side), do: %{"schema" => %{"type" => "object"}}

  # A Store step starts as a get that works as it stands: a missing key
  # gives the empty default instead of failing the request.
  defp initial_settings("store", _side),
    do: %{"operation" => "get", "store" => "default", "key" => "${path}", "default" => ""}

  defp initial_settings(_id, _side), do: %{}

  @doc """
  A new container as the pipeline stores it, without an id (the draft
  gives it one): a choice with one branch and no condition, a try with
  one catch of any error after which the steps go on, a cache with every
  setting its default. None
  holds a step yet.
  """
  @spec container(String.t()) :: map()
  def container("choice"),
    do: %{"type" => "choice", "branches" => [%{"when" => [], "steps" => []}]}

  # A catch as `add_catch` makes one: any error, no condition, and the
  # steps after the try run (a catch without `then` is refused on save).
  def container("try"),
    do: %{
      "type" => "try",
      "steps" => [],
      "catches" => [%{"errors" => [], "when" => [], "steps" => [], "then" => "continue"}]
    }

  def container("cache"), do: %{"type" => "cache", "steps" => []}
end
