defmodule AlterneraProxy.Pipelines.StoredFileRefs do
  @moduledoc """
  The stored files a pipeline's steps pin (`Plugin.Provisional.Files`):
  a plugin whose settings pin uploaded files says which
  (`pinned_files/1`), and a save is refused when the tenant has not
  stored one of them, naming the digest. A plugin's `init/1` has no
  tenant, so the check is the application's. An import is checked the
  same way: an imported step that pins a file the tenant lacks fails the
  import, not the first request.
  """

  alias AlterneraProxy.Pipelines.Node
  alias AlterneraProxy.Pipelines.PluginRegistry
  alias AlterneraProxy.Pipelines.Refs.Walk
  alias AlterneraProxy.Plugin.Provisional.Files

  @doc """
  The refusals for `lists` (a pipeline's sections) in `tenant_id`:
  `[{section, message}]`. A `{plugin_id, digest}` in `lent` (a
  file an import's preview carries and its checks pass) is not refused.
  """
  @spec step_errors(map(), String.t() | nil, MapSet.t()) :: [{atom(), String.t()}]
  def step_errors(lists, tenant_id, lent \\ MapSet.new())

  def step_errors(_lists, nil, _lent), do: []

  def step_errors(lists, tenant_id, lent) do
    for %{node: node} = entry <- Walk.nodes(lists),
        Node.type(node) == :step,
        {:ok, module} <- [PluginRegistry.fetch(Walk.field(node, "plugin"))],
        function_exported?(module, :pinned_files, 1),
        settings = Walk.fetch_settings(node),
        is_map(settings),
        plugin_id = module.__plugin__().id,
        %{digest: digest} <- module.pinned_files(settings),
        not MapSet.member?(lent, {plugin_id, digest}),
        message <- missing(tenant_id, plugin_id, digest),
        do: {entry.section, "step #{entry.label}: #{message}"}
  end

  defp missing(tenant_id, plugin_id, digest) do
    case Files.info(tenant_id, plugin_id, digest) do
      {:ok, _info} ->
        []

      :not_found ->
        ["the module sha256:#{digest} is not stored for this tenant; upload it into the step"]

      {:error, message} ->
        ["the module sha256:#{digest} could not be looked up (#{message})"]
    end
  end
end
