defmodule AlterneraProxy.Pipelines.ReleaseApi do
  @moduledoc """
  Pipeline releases over the JSON:API and MCP. `PipelineRelease`'s generic
  actions and `Mcp.PipelinesTools` call this module, so the routes and the
  tools answer the same, and it calls `Pipelines.Releases` as the Releases tab
  does.

  Every function takes the action's arguments and its context (`:actor`,
  `:tenant`) and answers `{:ok, map}` or `{:error, exception}`, an exception
  the JSON:API renders.

    * **Roles.** As the tab: reading is for members of the tenant, every
      write for a tenant admin, and an API key needs that role too (the
      actions' policies, then the resources' through the actor).
    * **Release control.** Activating and a preview token need it on, as the
      tab offers them only then: without it a save is live already, and turning
      it off revokes the token anyway. `set_control/2` switches it, and
      whether a release needs released API definitions, as the tab's two
      switches do, so a tenant built by a script can end released; turning
      it on releases what is served first, so traffic does not change.
    * **Masking.** `export/2` holds recorded values, shown under the caller's
      `MaskingAccess.scope/2`. The token is shown once, by `new_preview_token/2`;
      only its hash is stored.
  """

  require Ash.Query
  require Logger

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.ErrorMessage
  alias AlterneraProxy.MaskingAccess
  alias AlterneraProxy.Pipelines.Hooks
  alias AlterneraProxy.Pipelines.PipelineRelease
  alias AlterneraProxy.Pipelines.Releases
  alias AlterneraProxy.Pipelines.Triggers.Transfer
  alias AlterneraProxy.Pipelines.VariableManifest
  alias Ash.Error.Changes.InvalidArgument

  @type result :: {:ok, map()} | {:error, term()}

  @doc "The tenant's releases, newest first, each with its state."
  @spec list(map(), map()) :: result()
  def list(_args, context) do
    with {:ok, releases} <- Releases.list(context.tenant, context.actor) do
      current = current_id(releases)
      views = Enum.map(releases, &view(&1, current))
      {:ok, %{releases: views, count: length(views)}}
    end
  end

  @doc """
  One release, with `variables`: each tenant variable its pipelines
  reference against the tenant now (`status` present, differs, missing or
  wrong_kind; a plain one with the value its file suggested and the value
  here), and `may_read_other_variables`, the steps that may read variables
  by a name nothing shows.
  """
  @spec get(map(), map()) :: result()
  def get(%{id: id}, context) do
    with {:ok, %{releases: releases}} <- list(%{}, context),
         {:ok, release} <- Releases.get(context.tenant, id, context.actor),
         {:ok, items, unseen} <- Releases.variable_check(release) do
      shown = Enum.find(releases, &(&1.id == id)) || view(release, nil)

      {:ok,
       Map.merge(shown, %{
         variables: Enum.map(items, &variable_view/1),
         may_read_other_variables: unseen
       })}
    end
  end

  defp variable_view(item) do
    %{
      name: item.name,
      kind: item.kind,
      status: item.status,
      suggested_value: item.suggestion,
      value_here: item.current,
      used_in: item.used_in
    }
  end

  @doc """
  A ready release of `pipeline_ids` at their current revisions (every pipeline
  without it), with their tests frozen. Nothing live changes.
  """
  @spec create(map(), map()) :: result()
  def create(args, context) do
    opts = args |> Map.take([:pipeline_ids, :version, :name, :note]) |> Map.to_list()

    with {:ok, release} <- Releases.create(context.tenant, context.actor, opts) do
      {:ok, view(release, nil)}
    end
  end

  @doc """
  Makes a ready release live, over what is live now. Refused while a tenant
  variable its pipelines reference is missing or of the other kind; the
  refusal names them (create them through the variables API, then try
  again), and `get/2` lists them as `variables`. Refused too while a trigger
  it holds has the name of one here of the other kind, naming each.
  """
  @spec activate(map(), map()) :: result()
  def activate(%{id: id}, context) do
    with {:ok, tenant} <- controlled_tenant(context) do
      case Releases.activate(tenant, id, context.actor) do
        {:ok, release} ->
          {:ok, view(release, release.id)}

        {:error, {:missing_variables, missing}} ->
          {:error,
           InvalidArgument.exception(
             field: :variables,
             message: "the release #{VariableManifest.missing_text(missing)}"
           )}

        {:error, {:trigger_kinds, clashes}} ->
          {:error,
           InvalidArgument.exception(
             field: :triggers,
             message: "the release cannot write its triggers: #{Transfer.clash_text(clashes)}"
           )}

        {:error, _error} = failed ->
          failed
      end
    end
  end

  @doc "Deletes a ready release."
  @spec discard(map(), map()) :: result()
  def discard(%{id: id}, context) do
    with {:ok, tenant} <- tenant(context),
         :ok <- Releases.discard(tenant, id, context.actor) do
      {:ok, %{id: id, deleted: true}}
    end
  end

  @doc """
  The release's file, masked for the caller, which an import lands as a
  ready release. `include_files: false` leaves out the bytes of the
  uploaded files its steps pin (WebAssembly modules) and names them by
  digest in `files_left_out`: an import then needs the tenant to store
  them already.
  """
  @spec export(map(), map()) :: result()
  def export(%{id: id} = args, context) do
    scope = MaskingAccess.scope(context.actor, context.tenant)
    include_files? = Map.get(args, :include_files, true) != false

    with {:ok, release} <- Releases.get(context.tenant, id, context.actor),
         {:ok, %{yaml: yaml, files_left_out: left_out}} <-
           Hooks.export_release_yaml(release, scope, include_files?) do
      {:ok, %{id: id, masked: scope != :unmasked, yaml: yaml, files_left_out: left_out}}
    end
  end

  @doc "A new preview token, replacing the one before. It is shown here and never again."
  @spec new_preview_token(map(), map()) :: result()
  def new_preview_token(args, context) do
    opts = args |> Map.take([:hours]) |> Map.reject(&is_nil(elem(&1, 1))) |> Map.to_list()

    with {:ok, tenant} <- controlled_tenant(context),
         {:ok, token, tenant} <- Releases.new_preview_token(tenant, context.actor, opts) do
      {:ok,
       %{
         token: token,
         expires_at: tenant.release_preview_expires_at,
         header: Releases.header(),
         query_param: Releases.query_param()
       }}
    end
  end

  @doc """
  Switches release control and whether a release needs released API
  definitions (`Releases.turn_on/2`, `turn_off/2`,
  `require_released_apis/3`), each only when given and different from now.
  The release that turning control on makes is checked for draft links
  when released definitions are required, so the order follows the
  request: a requirement being turned off goes first, one being turned on
  goes last, and that release pins what is served, drafts included.

  The two are separate writes. When the second fails after the first went
  through, the error says what was changed. Answers both switches as they
  are after, and `release`, the active release, while release control is on.
  """
  @spec set_control(map(), map()) :: result()
  def set_control(args, context) do
    control = Map.get(args, :release_control)
    required = Map.get(args, :require_released_apis)

    steps =
      if required == false,
        do: [{:required, required}, {:control, control}],
        else: [{:control, control}, {:required, required}]

    with {:ok, tenant} <- tenant(context),
         {:ok, tenant} <- switch_in_order(tenant, steps, [], context),
         {:ok, active} <- active_release(tenant, context) do
      {:ok,
       %{
         release_control: tenant.release_control,
         require_released_apis: tenant.release_requires_released_apis,
         release: active
       }}
    end
  end

  defp switch_in_order(tenant, [], _done, _context), do: {:ok, tenant}

  defp switch_in_order(tenant, [step | rest], done, context) do
    case switch(tenant, step, context) do
      {:ok, ^tenant} ->
        switch_in_order(tenant, rest, done, context)

      {:ok, switched} ->
        switch_in_order(switched, rest, [step | done], context)

      {:error, error} when done == [] ->
        {:error, error}

      {:error, error} ->
        Logger.error(
          "Release control of tenant #{tenant.id} changed only in part " <>
            "(#{Enum.map_join(done, ", ", &done_text/1)}): #{inspect(error)}"
        )

        {:error,
         InvalidArgument.exception(
           field: step_field(step),
           message:
             "#{Enum.map_join(done, " and ", &done_text/1)}, but then: " <>
               ErrorMessage.detailed(error)
         )}
    end
  end

  defp switch(%{release_control: same} = tenant, {:control, same}, _context), do: {:ok, tenant}
  defp switch(tenant, {_which, nil}, _context), do: {:ok, tenant}
  defp switch(tenant, {:control, true}, context), do: Releases.turn_on(tenant, context.actor)
  defp switch(tenant, {:control, false}, context), do: Releases.turn_off(tenant, context.actor)

  defp switch(%{release_requires_released_apis: same} = tenant, {:required, same}, _context),
    do: {:ok, tenant}

  defp switch(tenant, {:required, required}, context),
    do: Releases.require_released_apis(tenant, required, context.actor)

  defp step_field({:control, _on}), do: :release_control
  defp step_field({:required, _on}), do: :require_released_apis

  defp done_text({:control, true}), do: "release control was turned on"
  defp done_text({:control, false}), do: "release control was turned off"
  defp done_text({:required, true}), do: "released API definitions were required"
  defp done_text({:required, false}), do: "released API definitions were no longer required"

  # The release activated last, as `list/2` and the Releases tab call the
  # active one, read alone. By `activated_at`, not `number`: a ready
  # release activated after a newer one is the live one.
  defp active_release(%{release_control: false}, _context), do: {:ok, nil}

  defp active_release(tenant, context) do
    PipelineRelease
    |> Ash.Query.filter(not is_nil(activated_at))
    |> Ash.Query.sort(activated_at: :desc)
    |> Ash.Query.limit(1)
    |> Ash.read_one(actor: context.actor, tenant: tenant.id)
    |> case do
      {:ok, nil} ->
        {:ok, nil}

      {:ok, release} ->
        {:ok, view(release, release.id)}

      {:error, error} = failed ->
        Logger.error(
          "Could not read the active release of tenant #{tenant.id}: #{inspect(error)}"
        )

        failed
    end
  end

  @doc "Revokes the preview token."
  @spec revoke_preview_token(map(), map()) :: result()
  def revoke_preview_token(_args, context) do
    with {:ok, tenant} <- tenant(context),
         {:ok, _tenant} <- Releases.revoke_preview_token(tenant, context.actor) do
      {:ok, %{revoked: true}}
    end
  end

  defp tenant(context), do: Ash.get(Tenant, context.tenant, actor: context.actor)

  defp controlled_tenant(context) do
    case tenant(context) do
      {:ok, %{release_control: true} = tenant} ->
        {:ok, tenant}

      {:ok, _not_controlled} ->
        {:error,
         InvalidArgument.exception(
           field: :release_control,
           message:
             "needs release control, turned on on the Releases tab " <>
               "or with set_pipeline_release_control"
         )}

      {:error, _unread} = failed ->
        failed
    end
  end

  # The active release is the newest one activated, as the Releases tab says.
  # The release activated last, as the Releases tab reads it: the highest
  # number activated is not it once an older ready release is activated.
  defp current_id(releases) do
    releases
    |> Enum.filter(& &1.activated_at)
    |> Enum.max_by(& &1.activated_at, DateTime, fn -> nil end)
    |> case do
      nil -> nil
      release -> release.id
    end
  end

  defp view(release, current) do
    %{
      id: release.id,
      number: release.number,
      version: release.version,
      name: release.name,
      note: release.note,
      state: state(release, current),
      selection: release.selection,
      items: release.items,
      activated_at: release.activated_at,
      imported_from: release.imported_from,
      created_by_id: release.created_by_id,
      released_by_id: release.released_by_id,
      inserted_at: release.inserted_at
    }
  end

  defp state(%{activated_at: nil}, _current), do: "ready"
  defp state(%{id: current}, current), do: "active"
  defp state(_release, _current), do: "earlier"
end
