defmodule ReactiveProxy.Pipelines.Changes.ValidateSections do
  @moduledoc """
  Checks a pipeline's sections (`on_receive`, `on_send`, `on_error`)
  on every write that changes one (UI, JSON:API, MCP, import), with
  `Pipelines.SectionsCheck`: every node at every depth, the plugins and
  their settings, the containers' shapes, branch and catch conditions,
  ids unique across the pipeline. A refused write carries one error per
  problem on the section's field, `"<section> step <id>: …"`.

  Accepted sections are stored normalized, every node with an id
  (`Pipelines.Step.assign_section_ids/2`: a stored identical step keeps
  its id, a new node gets `<plugin>-<n>`, `choice-<n>` or `try-<n>`).

  A call step must name a pipeline of the tenant that exists (enabled or
  not; a call to a disabled one fails with `not_found` when it runs). The
  pipeline's own id is allowed: recursion is bounded at run time
  (`Pipelines.Runner.max_call_depth/0`).

  A Request step must name a proxy user of the tenant that is active and
  granted to pipelines (FR-045a); a grant removed later fails the step
  with `not_found` when it runs.

  Only a write that changes a section is checked, so a pipeline holding a
  step its plugin no longer accepts stays editable and can be disabled.
  """
  use Ash.Resource.Change

  require Logger
  require Ash.Query

  alias ReactiveProxy.Accounts.ProxyUser
  alias ReactiveProxy.Pipelines.Node
  alias ReactiveProxy.Pipelines.Sections
  alias ReactiveProxy.Pipelines.SectionsCheck

  @import_key :pipeline_import

  @doc """
  The changeset context an import writes a pipeline with
  (`Ash.Changeset.for_create/4`, `for_update/4` `:context`), so a step
  naming a plugin that is not installed is kept rather than refused.
  """
  @spec import_context() :: map()
  def import_context, do: %{@import_key => true}

  @doc "The changeset context key `import_context/0` sets."
  @spec import_key() :: atom()
  def import_key, do: @import_key

  @impl true
  def change(changeset, _opts, _context) do
    changed =
      Enum.reduce(Sections.keys(), %{}, fn section, acc ->
        case Ash.Changeset.fetch_change(changeset, section) do
          {:ok, nodes} -> Map.put(acc, section, nodes || [])
          :error -> acc
        end
      end)

    if changed == %{}, do: changeset, else: validate(changeset, changed)
  end

  defp validate(changeset, changed) do
    stored = stored_sections(changeset)
    unchanged = Map.drop(stored, Map.keys(changed))
    import? = Map.get(changeset.context, @import_key) == true

    case SectionsCheck.check(changed, stored, import?: import?, unchanged: unchanged) do
      {:ok, normalized} ->
        changeset =
          Enum.reduce(normalized, changeset, fn {name, nodes}, acc ->
            Ash.Changeset.force_change_attribute(acc, String.to_existing_atom(name), nodes)
          end)

        changeset
        |> check_calls(normalized, import?)
        |> check_request_users(normalized, import?)

      {:error, errors} ->
        Logger.warning("Pipeline sections refused: #{Enum.map_join(errors, "; ", &elem(&1, 1))}")

        Enum.reduce(errors, changeset, fn {section, message}, acc ->
          Ash.Changeset.add_error(acc, field: section, message: message)
        end)
    end
  end

  defp stored_sections(%{data: %{} = data}) do
    Map.new(Sections.keys(), fn section ->
      {section,
       case Map.get(data, section) do
         list when is_list(list) -> list
         _ -> []
       end}
    end)
  end

  defp stored_sections(_changeset), do: %{}

  # Every call names a pipeline of the tenant. An import writes its
  # pipelines before every callee has landed and remaps the calls after
  # (`ExportImport.Importer.remap_calls/2`), so it is not checked there.
  defp check_calls(changeset, _normalized, true), do: changeset

  defp check_calls(changeset, normalized, _import?) do
    targets =
      normalized
      |> Enum.flat_map(fn {name, nodes} ->
        nodes
        |> Node.steps_in()
        |> Enum.filter(&(&1["plugin"] == "call"))
        |> Enum.map(&{name, &1})
      end)

    if targets == [] do
      changeset
    else
      tenant_id = Ash.Changeset.get_attribute(changeset, :tenant_id)
      own_id = Ash.Changeset.get_attribute(changeset, :id)
      known = known_pipeline_ids(tenant_id)

      Enum.reduce(targets, changeset, fn {name, step}, acc ->
        # Trimmed, as `Plugins.Call.init/1` trims it before the step runs.
        target =
          case get_in(step, ["settings", "pipeline_id"]) do
            id when is_binary(id) -> String.trim(id)
            other -> other
          end

        if target == own_id or MapSet.member?(known, target) do
          acc
        else
          Ash.Changeset.add_error(acc,
            field: String.to_existing_atom(name),
            message: "#{name} step #{step["id"]}: the called pipeline #{target} does not exist"
          )
        end
      end)
    end
  end

  # Every Request step names a granted proxy user of the tenant. An import
  # comes from another installation or tenant, whose users are not these:
  # its steps are kept, and fail `not_found` until edited.
  defp check_request_users(changeset, _normalized, true), do: changeset

  defp check_request_users(changeset, normalized, _import?) do
    steps =
      for {name, nodes} <- normalized,
          step <- Node.steps_in(nodes),
          step["plugin"] == "request",
          do: {name, step}

    if steps == [] do
      changeset
    else
      tenant_id = Ash.Changeset.get_attribute(changeset, :tenant_id)
      granted = MapSet.new(ProxyUser.granted_proxy_users(tenant_id), &to_string(&1.id))

      Enum.reduce(steps, changeset, fn {name, step}, acc ->
        user =
          case get_in(step, ["settings", "proxy_user_id"]) do
            id when is_binary(id) -> String.trim(id)
            other -> other
          end

        if MapSet.member?(granted, user) do
          acc
        else
          Ash.Changeset.add_error(acc,
            field: String.to_existing_atom(name),
            message:
              "#{name} step #{step["id"]}: the proxy user #{user} is not one of this tenant's " <>
                "active users that pipelines may act as"
          )
        end
      end)
    end
  end

  defp known_pipeline_ids(nil), do: MapSet.new()

  defp known_pipeline_ids(tenant_id) do
    ReactiveProxy.Pipelines.Pipeline
    |> Ash.Query.filter(tenant_id == ^tenant_id)
    |> Ash.Query.select([:id])
    |> Ash.read(actor: ReactiveProxy.SystemActor.new(), tenant: tenant_id, authorize?: false)
    |> case do
      {:ok, pipelines} ->
        MapSet.new(pipelines, &to_string(&1.id))

      {:error, error} ->
        Logger.error(
          "Could not read the pipelines of tenant #{tenant_id} to check calls: #{inspect(error)}"
        )

        MapSet.new()
    end
  end
end
