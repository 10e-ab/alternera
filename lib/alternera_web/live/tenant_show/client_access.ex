defmodule AlterneraWeb.TenantShow.ClientAccess do
  @moduledoc """
  Which of the tenant's pipelines a client may run, on the Clients tab's
  "Pipelines it can run" modal: the reverse of a pipeline's access block
  (`Alternera.Pipelines.Access`, edited in `PipelinesLive.Editor.AccessFields`).

  For each enabled pipeline that requests reach (a private one runs only
  as a call, and a called pipeline's block is never checked:
  `Alternera.Pipelines.Private`, `Access`) it takes every block a request
  for it meets,
  the blocks of the pipelines that may wrap it (`Nesting.wrappers/2`) and
  its own (`AccessFields.blocks/2`), and asks whether the client passes
  their groups and clients. A wrapper that takes only some of the
  pipeline's requests (`:may_match`) refuses the client only for those, so
  such a pipeline is listed as one it can run "unless" that wrapper takes
  the request. Scopes are reported, not decided: a client carries them only
  in the token it signs in with, which may come from the tenant's token
  endpoint (`token_scopes`) or from a trusted issuer.

  An API that checks access (`ApiDefinition.access_check`) decides its
  operations itself (`ApiDefinitions.Access`): a pipeline it covers whole
  (`Access.coverage/2`) is left out of the blocks above and counted as
  the API's, and each such API lists the operations the client can call,
  through the scopes it holds there (its groups or itself named under a
  scope) or that its token may carry (`token_scopes`), and those it is
  refused.

  Read when the modal opens, never per row of the list.
  """

  use AlterneraWeb, :html

  require Logger

  alias Alternera.Pipelines.ApiDefinitions.Access, as: ApiAccess
  alias Alternera.Pipelines.ApiDefinitions.AccessTable
  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.Nesting
  alias Alternera.Pipelines.Pipeline
  alias AlterneraWeb.PipelinesLive.Editor.AccessFields

  @type row :: %{
          id: String.t(),
          name: String.t(),
          via: [String.t()],
          scopes: [String.t()],
          missing_scopes: [String.t()],
          unless: [String.t()]
        }

  @type api :: %{
          id: String.t(),
          name: String.t(),
          callable: [%{method: String.t(), path: String.t(), via: String.t()}],
          with_token: [%{method: String.t(), path: String.t(), scopes: [String.t()]}],
          refused: [%{method: String.t(), path: String.t()}],
          open: non_neg_integer()
        }

  @type t :: %{
          allowed: [row()],
          refused: [%{id: String.t(), name: String.t(), by: [String.t()]}],
          open: non_neg_integer(),
          apis: [api()],
          api_covered: non_neg_integer(),
          active?: boolean()
        }

  @doc """
  What `client` may run among the pipelines of `tenant_id` that `actor` may
  read: `{:ok, t()}`, or `:error` when they could not be read (logged).
  """
  @spec load(map(), String.t(), term()) :: {:ok, t()} | :error
  def load(client, tenant_id, actor) do
    with {:ok, pipelines} <- read_pipelines(tenant_id, actor),
         {:ok, apis} <- read_apis(tenant_id) do
      {:ok, evaluate(client, pipelines, apis)}
    end
  end

  # The saved APIs that check access, as the pipelines are read saved.
  defp read_apis(tenant_id) do
    case AccessTable.entries(tenant_id, :saved) do
      {:ok, entries} -> {:ok, entries}
      # Logged by `AccessTable`.
      :error -> :error
    end
  end

  @doc """
  What `client` may run among `pipelines`, and call of the APIs that check
  access `apis` (`AccessTable.entries/2`), as the module doc says.
  """
  @spec evaluate(map(), [map()], [ApiAccess.entry()]) :: t()
  def evaluate(client, pipelines, apis \\ []) do
    {covered, enabled} =
      pipelines
      |> Enum.filter(&(&1.enabled != false and Map.get(&1, :private) != true))
      |> Enum.sort_by(&sort_key/1)
      |> Enum.split_with(fn pipeline ->
        case ApiAccess.coverage(apis, pipeline) do
          {:all, entry} -> ApiAccess.decides?(entry, pipeline)
          _other -> false
        end
      end)

    rows =
      Enum.map(enabled, fn pipeline ->
        {pipeline, AccessFields.blocks(pipeline, Nesting.wrappers(pipeline, pipelines))}
      end)

    {open, restricted} = Enum.split_with(rows, fn {_pipeline, blocks} -> blocks == [] end)

    {allowed, refused} =
      restricted
      |> Enum.map(fn {pipeline, blocks} -> judge(client, pipeline, blocks) end)
      |> Enum.split_with(&match?({:allowed, _row}, &1))

    %{
      allowed: Enum.map(allowed, &elem(&1, 1)),
      refused: Enum.map(refused, &elem(&1, 1)),
      open: length(open),
      apis: Enum.map(apis, &api(client, &1)),
      api_covered: length(covered),
      # An inactive client cannot sign in, so no block lets it in now.
      active?: Map.get(client, :active) != false
    }
  end

  defp sort_key(pipeline), do: String.downcase(pipeline.name || "")

  # One API's operations as the client meets them.
  defp api(client, entry) do
    auth = %{client_id: to_string(client.id), groups: client.groups || [], scopes: []}
    held = ApiAccess.held(entry.holders, auth)
    token = MapSet.new(Map.get(client, :token_scopes) || [])

    rows =
      Enum.map(entry.operations, fn operation ->
        case operation.requires do
          :open ->
            {:open, operation}

          lists ->
            cond do
              found = Enum.find(lists, &Enum.all?(&1, fn s -> MapSet.member?(held, s) end)) ->
                {:callable, Map.put(operation, :via, via_scopes(found, entry.holders, client))}

              found =
                  Enum.find(
                    lists,
                    &Enum.all?(&1, fn s -> MapSet.member?(MapSet.union(held, token), s) end)
                  ) ->
                {:with_token, Map.put(operation, :scopes, found -- MapSet.to_list(held))}

              true ->
                {:refused, operation}
            end
        end
      end)

    pick = fn kind -> for {^kind, row} <- rows, do: row end

    %{
      id: entry.id,
      name: entry.name,
      callable: pick.(:callable),
      with_token: pick.(:with_token),
      refused: pick.(:refused),
      open: length(pick.(:open))
    }
  end

  # Why the client holds a requirement's scopes: named, or a group. A
  # requirement with none (`{bearerAuth: []}`) asks only that it sign in.
  defp via_scopes([], _holders, _client),
    do: "signing in (any client may; its pipelines' access blocks still apply)"

  defp via_scopes(scopes, holders, client) do
    Enum.map_join(scopes, ", ", fn scope ->
      who = Map.get(holders, scope, %{})

      if to_string(client.id) in List.wrap(who["clients"]) do
        "#{scope} (named)"
      else
        groups = Enum.filter(client.groups || [], &(&1 in List.wrap(who["groups"])))
        "#{scope} (group #{Enum.join(groups, ", ")})"
      end
    end)
  end

  defp judge(client, pipeline, blocks) do
    # A wrapper that takes only some requests refuses the client only for
    # those; any other block it fails refuses it outright.
    {failed_some, failed_all} =
      blocks
      |> Enum.reject(&lets_in?(&1.block, client))
      |> Enum.split_with(&(&1.class == :may_match))

    id = to_string(pipeline.id)

    if failed_all == [] do
      scopes = blocks |> Enum.flat_map(& &1.block.access_scopes) |> Enum.uniq()

      {:allowed,
       %{
         id: id,
         name: pipeline.name,
         via:
           blocks
           |> Enum.filter(&lets_in?(&1.block, client))
           |> Enum.flat_map(&via(&1, client))
           |> Enum.uniq(),
         scopes: scopes,
         missing_scopes: scopes -- (Map.get(client, :token_scopes) || []),
         unless: Enum.map(failed_some, & &1.name)
       }}
    else
      {:refused, %{id: id, name: pipeline.name, by: Enum.map(failed_all, &block_name/1)}}
    end
  end

  defp lets_in?(%{access_groups: [], access_clients: []}, _client), do: true

  defp lets_in?(block, client) do
    to_string(client.id) in block.access_clients or
      Enum.any?(client.groups || [], &(&1 in block.access_groups))
  end

  # Why the client passes one block: named in it, or in one of its groups.
  defp via(%{block: %{access_groups: [], access_clients: []}}, _client), do: []

  defp via(%{block: block} = entry, client) do
    where = if entry.class == :own, do: "", else: " (#{entry.name})"

    if to_string(client.id) in block.access_clients do
      ["named" <> where]
    else
      groups = Enum.filter(client.groups || [], &(&1 in block.access_groups))
      ["group #{Enum.join(groups, ", ")}" <> where]
    end
  end

  defp block_name(%{class: :own}), do: "its own block"
  defp block_name(%{name: name}), do: "wrapper #{name}"

  defp read_pipelines(tenant_id, actor) do
    Pipeline
    |> Ash.Query.select(
      [
        :id,
        :name,
        :tenant_id,
        :host_pattern,
        :priority,
        :enabled,
        :private,
        :conditions,
        :context,
        :parameters,
        :access_groups,
        :access_clients,
        :access_scopes
      ] ++ Flow.keys()
    )
    |> Ash.read(actor: actor, tenant: tenant_id)
    |> case do
      {:ok, pipelines} ->
        {:ok, pipelines}

      {:error, error} ->
        Logger.error(
          "Failed to read the pipelines of tenant #{tenant_id} for a client's access: " <>
            inspect(error)
        )

        :error
    end
  end

  @doc "The modal's body: what `access` (`load/3`) says the client may run."
  attr :id, :string, required: true
  attr :access, :any, required: true, doc: "`load/3`'s answer"

  def access_panel(%{access: :error} = assigns) do
    ~H"""
    <.callout id={@id <> "-error"} kind={:error} size={:sm}>
      The tenant's pipelines could not be read.
    </.callout>
    """
  end

  def access_panel(%{access: {:ok, access}} = assigns) do
    assigns = assign(assigns, access: access)

    ~H"""
    <div id={@id} class="space-y-4 text-sm">
      <.callout :if={not @access.active?} id={@id <> "-inactive"} kind={:warning} size={:sm}>
        This client is inactive, so it cannot sign in and no access block lets it in.
        The lists below say what it could run once it is active again.
      </.callout>
      <section
        :for={api <- Map.get(@access, :apis, [])}
        id={@id <> "-api-" <> api.id}
        class="space-y-1"
      >
        <h3 class="text-sm font-medium text-gray-700 dark:text-gray-300">
          <.icon name="hero-shield-check" class="h-4 w-4 align-[-2px] text-sky-600 dark:text-sky-400" />
          API {api.name}: can call {length(api.callable) + api.open} of {length(api.callable) +
            length(api.with_token) + length(api.refused) + api.open} operations
        </h3>
        <ul class="space-y-0.5 text-xs text-gray-700 dark:text-gray-300">
          <li :for={op <- api.callable}>
            <span class="font-mono">{op.method} {op.path}</span>
            <span class="text-gray-500 dark:text-gray-400">through {op.via}</span>
          </li>
          <li :for={op <- api.with_token}>
            <span class="font-mono">{op.method} {op.path}</span>
            <span class="text-gray-500 dark:text-gray-400">
              only with a token carrying <span class="font-mono">{Enum.join(op.scopes, " ")}</span>
            </span>
          </li>
          <li :if={api.open > 0} class="text-gray-500 dark:text-gray-400">
            {api.open} open {if(api.open == 1, do: "operation", else: "operations")}: the API lets
            anyone through, and the access blocks of the pipelines that serve them still apply.
          </li>
          <li :if={api.refused != []} class="text-gray-500 dark:text-gray-400">
            Refused: {Enum.map_join(api.refused, ", ", &"#{&1.method} #{&1.path}")}.
          </li>
        </ul>
      </section>

      <p id={@id <> "-open"} class="text-gray-700 dark:text-gray-300">
        {open_text(@access.open)}
      </p>
      <p
        :if={Map.get(@access, :api_covered, 0) > 0}
        id={@id <> "-api-covered"}
        class="text-xs text-gray-500 dark:text-gray-400"
      >
        {@access.api_covered} {if(@access.api_covered == 1, do: "pipeline is", else: "pipelines are")} left out below: an API that checks access covers them and decides who may call them.
      </p>

      <section id={@id <> "-allowed"}>
        <h3 class="mb-1 text-sm font-medium text-gray-700 dark:text-gray-300">
          Let in by an access block ({length(@access.allowed)})
        </h3>
        <p :if={@access.allowed == []} class="text-xs text-gray-500 dark:text-gray-400">
          No pipeline's access block names this client or one of its groups.
        </p>
        <table :if={@access.allowed != []} class="alternera-table alternera-table-compact text-xs">
          <thead>
            <tr>
              <th>Pipeline</th>
              <th>Through</th>
              <th>Scopes its token needs</th>
            </tr>
          </thead>
          <tbody>
            <tr :for={row <- @access.allowed} id={@id <> "-allowed-" <> row.id}>
              <td>
                <.link
                  navigate={~p"/pipelines/#{row.id}/flow"}
                  class="text-blue-700 hover:underline dark:text-blue-300"
                >
                  {row.name}
                </.link>
                <p :if={row.unless != []} class="text-gray-500 dark:text-gray-400">
                  Refused when {Enum.join(row.unless, ", ")} wraps the request.
                </p>
              </td>
              <td>{if(row.via == [], do: "any signed-in client", else: Enum.join(row.via, "; "))}</td>
              <td>
                <span :if={row.scopes == []} class="text-gray-500 dark:text-gray-400">none</span>
                <span :if={row.scopes != []} class="font-mono">{Enum.join(row.scopes, " ")}</span>
                <p
                  :if={row.missing_scopes != [] and row.scopes != []}
                  class="text-amber-700 dark:text-amber-400"
                >
                  The token endpoint does not grant {Enum.join(row.missing_scopes, " ")}.
                </p>
              </td>
            </tr>
          </tbody>
        </table>
      </section>

      <section :if={@access.refused != []} id={@id <> "-refused"}>
        <h3 class="mb-1 text-sm font-medium text-gray-700 dark:text-gray-300">
          Refused ({length(@access.refused)})
        </h3>
        <ul class="space-y-0.5 text-xs text-gray-700 dark:text-gray-300">
          <li :for={row <- @access.refused} id={@id <> "-refused-" <> row.id}>
            <.link
              navigate={~p"/pipelines/#{row.id}/flow"}
              class="text-blue-700 hover:underline dark:text-blue-300"
            >
              {row.name}
            </.link>
            <span class="text-gray-500 dark:text-gray-400">
              : not let in by {Enum.join(row.by, " and ")}
            </span>
          </li>
        </ul>
      </section>

      <p class="text-xs text-gray-500 dark:text-gray-400">
        Only enabled pipelines that requests reach are counted: a private pipeline runs only
        when another calls it, and its block is not checked then. Whether a request reaches a pipeline at all is
        its match's, and a site the client may not use refuses it before any pipeline.
      </p>
    </div>
    """
  end

  def access_panel(assigns), do: ~H""

  defp open_text(0), do: "Every enabled pipeline has an access block."

  defp open_text(1),
    do: "1 enabled pipeline has no access block, its own or a wrapper's: any client may run it."

  defp open_text(count),
    do:
      "#{count} enabled pipelines have no access block, their own or a wrapper's: " <>
        "any client may run them."
end
