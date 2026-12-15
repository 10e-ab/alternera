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

  Read when the modal opens, never per row of the list.
  """

  use AlterneraWeb, :html

  require Logger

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

  @type t :: %{
          allowed: [row()],
          refused: [%{id: String.t(), name: String.t(), by: [String.t()]}],
          open: non_neg_integer(),
          active?: boolean()
        }

  @doc """
  What `client` may run among the pipelines of `tenant_id` that `actor` may
  read: `{:ok, t()}`, or `:error` when they could not be read (logged).
  """
  @spec load(map(), String.t(), term()) :: {:ok, t()} | :error
  def load(client, tenant_id, actor) do
    case read_pipelines(tenant_id, actor) do
      {:ok, pipelines} -> {:ok, evaluate(client, pipelines)}
      :error -> :error
    end
  end

  @doc "What `client` may run among `pipelines` (see the module doc)."
  @spec evaluate(map(), [map()]) :: t()
  def evaluate(client, pipelines) do
    enabled =
      pipelines
      |> Enum.filter(&(&1.enabled != false and Map.get(&1, :private) != true))
      |> Enum.sort_by(&sort_key/1)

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
      # An inactive client cannot sign in, so no block lets it in now.
      active?: Map.get(client, :active) != false
    }
  end

  defp sort_key(pipeline), do: String.downcase(pipeline.name || "")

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
      <p id={@id <> "-open"} class="text-gray-700 dark:text-gray-300">
        {open_text(@access.open)}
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
