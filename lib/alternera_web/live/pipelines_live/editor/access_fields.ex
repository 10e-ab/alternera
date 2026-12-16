defmodule AlterneraWeb.PipelinesLive.Editor.AccessFields do
  @moduledoc """
  A pipeline's access block (`Alternera.Pipelines.Access`) as the
  pipeline editors edit it: the editor's Details column
  (`Editor.DetailsColumn`) and the flow's pipeline settings
  (`FlowPipelinePanel`). Both post the fields as `pipeline[access_groups]`
  (the group names, comma-separated), `pipeline[access_scopes]` (the scopes,
  space- or comma-separated) and `pipeline[access_clients][]` (the ids
  of the clients ticked, after a hidden `""` so that none ticked still
  posts the field).

  Read-only fields are disabled, and disabled fields do not post, so hidden
  fields carry the values shown, in the order they are stored.

  Pure helpers here read what the fields post (`parse_groups/1`,
  `parse_scopes/1`, `parse_ids/2`) and the tenant's clients they offer (`roster/2`).
  """

  use Phoenix.Component

  import AlterneraWeb.Components.Callout, only: [callout: 1]
  import AlterneraWeb.CoreComponents, only: [icon: 1]

  require Logger

  alias Alternera.Accounts.Client
  alias Alternera.Pipelines.Access
  alias AlterneraWeb.PipelinesLive.EditingPresence
  alias AlterneraWeb.Workbench
  alias AlterneraWeb.Workbench.ApiDefinitionItem

  @help "Empty: anyone may run this pipeline. Otherwise a client outside it is answered 403, " <>
          "and no other pipeline runs instead. A Call step that runs this pipeline does not " <>
          "check it: the calling pipeline was checked."

  @doc "The help line under the block's heading."
  def help, do: @help

  @doc """
  The tenant's clients the fields offer (`%{id, label, username, groups,
  active?}`, by display name, inactive ones marked), the groups they are
  in, and whether those are all of the tenant's clients (`complete?`).
  Read through the resource, so its read policy applies: a member who may
  not see clients is offered none, and a stored id shows as itself. With
  some clients hidden, `complete?` is false and nothing is counted or
  warned about from the roster (`passing/2`, `group_choice/2`).
  """
  @spec roster(String.t() | nil, term()) :: %{
          users: [map()],
          groups: [String.t()],
          complete?: boolean()
        }
  def roster(nil, _actor), do: unread()
  def roster(_tenant_id, nil), do: unread()

  def roster(tenant_id, actor) do
    case Client.read(actor: actor, tenant: tenant_id) do
      {:ok, users} ->
        users = Enum.sort_by(users, &String.downcase(&1.display_name || ""))

        %{
          users:
            Enum.map(users, fn user ->
              %{
                id: user.id,
                label:
                  if(user.active == false,
                    do: "#{user.display_name} (inactive)",
                    else: user.display_name
                  ),
                username: user.username,
                groups: user.groups || [],
                active?: user.active != false
              }
            end),
          groups: users |> Enum.flat_map(&(&1.groups || [])) |> Enum.uniq() |> Enum.sort(),
          complete?: all_clients?(tenant_id, length(users))
        }

      {:error, error} ->
        Logger.error(
          "Failed to load the clients of tenant #{tenant_id} for a pipeline's access block: " <>
            inspect(error)
        )

        unread()
    end
  end

  defp unread, do: %{users: [], groups: [], complete?: false}

  # Whether the member saw every client of the tenant: the read policy
  # filters the read rather than refusing it, so only a count past the
  # policy tells a tenant without clients from clients the member may not
  # see.
  defp all_clients?(tenant_id, seen) do
    case Ash.count(Client, tenant: tenant_id, authorize?: false) do
      {:ok, total} ->
        seen >= total

      {:error, error} ->
        Logger.error("Failed to count the clients of tenant #{tenant_id}: #{inspect(error)}")
        false
    end
  end

  @doc """
  The group names as posted: a comma-separated text (or a list), each
  name trimmed and lower-cased, blanks and repeats dropped. The resource
  checks each name.
  """
  @spec parse_groups(term()) :: [String.t()]
  def parse_groups(text) when is_binary(text), do: text |> String.split(",") |> parse_groups()

  def parse_groups(list) when is_list(list) do
    list
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&(&1 |> String.trim() |> String.downcase()))
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  def parse_groups(_other), do: []

  @doc """
  The scopes as posted: a text split on spaces and commas (or a list),
  blanks and repeats dropped. A scope is case-sensitive (RFC 6749), so
  nothing is rewritten; the resource checks each one.
  """
  @spec parse_scopes(term()) :: [String.t()]
  def parse_scopes(text) when is_binary(text),
    do: text |> String.split(~r/[\s,]+/) |> parse_scopes()

  def parse_scopes(list) when is_list(list) do
    list
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  def parse_scopes(_other), do: []

  @doc """
  The client ids as posted, blanks dropped, those already in `current`
  kept in its order and the others after them, so ticking nothing new
  writes no change.
  """
  @spec parse_ids(term(), [String.t()]) :: [String.t()]
  def parse_ids(posted, current \\ [])

  def parse_ids(posted, current) when is_list(posted) do
    posted = posted |> Enum.filter(&(is_binary(&1) and &1 != "")) |> Enum.uniq()
    current = Enum.filter(current || [], &is_binary/1)
    Enum.filter(current, &(&1 in posted)) ++ Enum.reject(posted, &(&1 in current))
  end

  def parse_ids(_posted, _current), do: []

  @doc "The scopes as the text field shows them."
  @spec scopes_text([String.t()] | nil) :: String.t()
  def scopes_text(scopes) when is_list(scopes), do: Enum.join(scopes, " ")
  def scopes_text(_none), do: ""

  @doc """
  The mark of a pipeline an API that checks access covers
  (`AccessTable.coverage/2`): all of its requests (the API decides, its
  own block steps aside) or some of them (the rest meet its own block).
  Nothing without one.
  """
  attr :id, :string, required: true
  attr :coverage, :any, required: true
  attr :tenant_id, :string, default: nil

  def api_note(%{coverage: {kind, entry}} = assigns) do
    assigns = assign(assigns, kind: kind, entry: entry)

    ~H"""
    <.callout
      id={@id}
      kind={:info}
      size={:sm}
      icon="hero-shield-check"
      class="mb-2"
      data-api-coverage={@kind}
    >
      <span>
        <%= cond do %>
          <% @kind == :all and not Map.get(@entry, :live?, true) -> %>
            Covered by the API <.api_link id={@id <> "-link"} entry={@entry} tenant_id={@tenant_id} />
            once the releases in force hold its access, Live's and those of environments with
            releases of their own: until then the block below decides who may run this
            pipeline.
          <% @kind == :all and Map.get(@entry, :decides?, true) -> %>
            Covered by the API
            <.api_link id={@id <> "-link"} entry={@entry} tenant_id={@tenant_id} />:
            it decides who may call each of its operations before this pipeline runs, so this
            pipeline needs no access block of its own.
          <% @kind == :all -> %>
            Covered by the API
            <.api_link id={@id <> "-link"} entry={@entry} tenant_id={@tenant_id} />,
            which checks every request first. Some operations this pipeline takes are open or
            let any signed-in client in, so the block below still applies to them.
          <% true -> %>
            Partly covered by the API
            <.api_link id={@id <> "-link"} entry={@entry} tenant_id={@tenant_id} />:
            requests under <span class="font-mono">{@entry.base_path || "/"}</span> at its
            hosts that hold a scope are decided by the API; the block below decides the rest.
        <% end %>
        <span
          :if={@kind == :all and Map.get(@entry, :documented?) == false}
          id={@id <> "-undocumented"}
          class="mt-1 block text-amber-700 dark:text-amber-400"
        >
          <.icon name="hero-exclamation-triangle-mini" class="h-3.5 w-3.5 align-[-2px]" />
          Its path is none of the API's operations, so the API refuses every request this
          pipeline would take. Add the operation to the document, or turn the check off.
        </span>
      </span>
    </.callout>
    """
  end

  def api_note(assigns), do: ~H""

  @doc """
  Whether `coverage` (`AccessTable.coverage/2`) makes the pipeline's own
  block unused: an API decides every request it takes, for Live traffic
  too. Its fields are then hidden and kept as stored.
  """
  @spec covered_whole?(term()) :: boolean()
  def covered_whole?({:all, entry}),
    do: Map.get(entry, :decides?, true) and Map.get(entry, :live?, true)

  def covered_whole?(_coverage), do: false

  # The API's name, opening it in the Workbench where it is on (its Access
  # sub-tab says who may call what), else plain.
  attr :id, :string, required: true
  attr :entry, :map, required: true
  attr :tenant_id, :string, default: nil

  defp api_link(assigns) do
    assigns = assign(assigns, :workbench?, Workbench.enabled?() and is_binary(assigns.tenant_id))

    ~H"""
    <button
      :if={@workbench?}
      type="button"
      id={@id}
      data-workbench-open={ApiDefinitionItem.key(@tenant_id, @entry.id)}
      class="font-medium text-blue-700 hover:underline dark:text-blue-300"
    >
      {@entry.name}
    </button><span :if={not @workbench?} id={@id} class="font-medium">{@entry.name}</span>
    """
  end

  @doc false
  def own_block_text(groups, clients, scopes, roster) do
    names = Map.new(roster.users, &{&1.id, &1.label})

    [
      groups != [] && "groups " <> Enum.join(groups, ", "),
      clients != [] && "clients " <> Enum.map_join(clients, ", ", &Map.get(names, &1, &1)),
      scopes != [] && "scopes " <> Enum.join(scopes, " ")
    ]
    |> Enum.filter(& &1)
    |> Enum.join("; ")
  end

  @doc """
  Says when the saved block is not what clients meet yet: with release
  control on, the active release holds an older revision with another block,
  or no release holds the pipeline at all (`Releases.live_access/1`, read by
  the editor that shows this). Nothing when the saved block is in force.
  """
  attr :id, :string, required: true
  attr :live, :any, required: true, doc: "`Releases.live_access/1`"
  attr :roster, :map, required: true, doc: "`roster/2`, for the users' names"

  def live_note(%{live: {:revision, number, block}} = assigns) do
    assigns = assign(assigns, number: number, who: block_text(block, assigns.roster))

    ~H"""
    <.callout id={@id} kind={:info} size={:sm} class="mb-2">
      <:title>Saved, not live yet</:title>
      The active release runs revision {@number}, which lets in {@who}. This block takes
      effect when a release that holds it is activated.
    </.callout>
    """
  end

  def live_note(%{live: :not_released} = assigns) do
    ~H"""
    <.callout id={@id} kind={:info} size={:sm} class="mb-2">
      <:title>Saved, not live yet</:title>
      No active release holds this pipeline, so it does not run at all until one is activated.
    </.callout>
    """
  end

  def live_note(%{live: :error} = assigns) do
    ~H"""
    <.callout id={@id} kind={:warning} size={:sm} class="mb-2">
      The live revision of this pipeline could not be read, so this block may not be in force yet.
    </.callout>
    """
  end

  def live_note(assigns), do: ~H""

  # The live block in words: its groups, clients and scopes, or anyone.
  defp block_text(block, roster) do
    by_id = Map.new(roster.users, &{to_string(&1.id), &1.label})

    parts =
      [
        {"group", block.access_groups},
        {"client", Enum.map(block.access_clients, &Map.get(by_id, &1, &1))}
      ]
      |> Enum.reject(fn {_kind, names} -> names == [] end)
      |> Enum.map(fn {kind, names} -> plural(kind, names) <> " " <> Enum.join(names, ", ") end)

    who = if parts == [], do: "anyone signed in", else: Enum.join(parts, " or ")

    cond do
      parts == [] and block.access_scopes == [] -> "anyone"
      block.access_scopes == [] -> who
      true -> who <> " with scopes " <> Enum.join(block.access_scopes, " ")
    end
  end

  defp plural(kind, [_one]), do: kind
  defp plural(kind, _many), do: kind <> "s"

  @doc """
  The block's fields. `variant` is `"editor"` for the Details column (its
  heading and inputs) or `"flow"` for the flow's settings panel.
  """
  attr :dom_prefix, :string, required: true, doc: "put before every DOM id here"
  attr :groups, :list, required: true
  attr :clients, :list, required: true
  attr :scopes, :list, default: []
  attr :roster, :map, required: true, doc: "`roster/2`"
  attr :read_only, :boolean, default: false
  attr :target, :any, default: nil
  attr :collab, :map, default: nil
  attr :errors, :list, default: []
  attr :variant, :string, default: "editor", values: ~w(editor flow)
  attr :live, :any, default: :saved, doc: "`Releases.live_access/1`, for `live_note/1`"
  attr :tenant_id, :string, default: nil, doc: "for the link to the API"

  attr :api_coverage, :any,
    default: nil,
    doc: "`AccessTable.coverage/2`: an API that checks access covering the pipeline"

  attr :wrappers, :list,
    default: [],
    doc: "the pipelines that may wrap this one (`Nesting.wrappers/2`), for `summary/1`"

  def fields(assigns) do
    assigns =
      assign(assigns,
        disabled: assigns.read_only,
        input_class:
          if(assigns.variant == "flow", do: "alternera-input-xs", else: "alternera-input-sm"),
        blocks:
          blocks(
            %{
              access_groups: assigns.groups,
              access_clients: assigns.clients,
              access_scopes: assigns.scopes
            },
            assigns.wrappers
          ),
        client_choice: client_choice(assigns.clients, assigns.roster),
        group_choice: group_choice(assigns.groups, assigns.roster)
      )

    ~H"""
    <section
      id={@dom_prefix <> "pipeline-access"}
      class={[
        "relative",
        @variant == "editor" && "border-t border-gray-200 dark:border-gray-700 pt-4"
      ]}
    >
      <h3 class={
        if(@variant == "flow",
          do: "alternera-flow-details-heading",
          else: "text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
        )
      }>
        Access
      </h3>
      <p
        :if={not covered_whole?(@api_coverage)}
        id={@dom_prefix <> "pipeline-access-help"}
        class="mb-2 text-xs text-gray-500 dark:text-gray-400"
      >
        {help()}
      </p>
      <.api_note
        id={@dom_prefix <> "pipeline-access-api"}
        coverage={@api_coverage}
        tenant_id={@tenant_id}
      />
      <%= if covered_whole?(@api_coverage) do %>
        <%!-- The API decides: the stored block is kept, unused. --%>
        <input type="hidden" name="pipeline[access_groups][]" value="" />
        <input :for={g <- @groups} type="hidden" name="pipeline[access_groups][]" value={g} />
        <input type="hidden" name="pipeline[access_clients][]" value="" />
        <input :for={c <- @clients} type="hidden" name="pipeline[access_clients][]" value={c} />
        <input type="hidden" name="pipeline[access_scopes]" value={scopes_text(@scopes)} />
        <p
          :if={@groups != [] or @clients != [] or @scopes != []}
          id={@dom_prefix <> "pipeline-access-unused"}
          class="mt-2 text-xs text-gray-500 dark:text-gray-400"
        >
          Its own block ({own_block_text(@groups, @clients, @scopes, @roster)}) is kept but
          not used while the API covers it.
        </p>
      <% else %>
        <.live_note id={@dom_prefix <> "pipeline-access-live"} live={@live} roster={@roster} />

        <.summary
          id={@dom_prefix <> "pipeline-access-summary"}
          blocks={@blocks}
          roster={@roster}
        />

        <.picker
          id={@dom_prefix <> "pipeline-access-groups"}
          name="pipeline[access_groups][]"
          field="access_groups"
          legend="Groups"
          noun="group"
          chosen={@group_choice.chosen}
          options={@group_choice.options}
          warnings={@group_choice.warnings}
          none="No group."
          addable
          disabled={@disabled}
          input_class={@input_class}
          collab={@collab}
          hint="A client in one of these groups may run it."
        />

        <.picker
          id={@dom_prefix <> "pipeline-access-clients"}
          name="pipeline[access_clients][]"
          field="access_clients"
          legend="Clients"
          noun="client"
          chosen={@client_choice.chosen}
          options={@client_choice.options}
          warnings={@client_choice.warnings}
          none={
            if(@roster.users == [] and Map.get(@roster, :complete?, true),
              do: "This tenant has no clients.",
              else: "No client."
            )
          }
          disabled={@disabled}
          input_class={@input_class}
          collab={@collab}
          hint="These clients may run it, whatever their groups."
        />

        <div class="relative mt-3 space-y-1">
          <label
            for={@dom_prefix <> "pipeline_access_scopes"}
            class="block text-xs font-medium text-gray-700 dark:text-gray-300"
          >
            Scopes
          </label>
          <input
            type="text"
            id={@dom_prefix <> "pipeline_access_scopes"}
            name="pipeline[access_scopes]"
            value={scopes_text(@scopes)}
            disabled={@disabled}
            data-editing-node="meta"
            data-editing-field="access_scopes"
            phx-debounce="400"
            autocomplete="off"
            placeholder="e.g., orders:read orders:write"
            aria-describedby={@dom_prefix <> "pipeline_access_scopes-hint"}
            class={[@input_class, "w-full font-mono"]}
          />
          <input
            :if={@disabled}
            type="hidden"
            name="pipeline[access_scopes]"
            value={scopes_text(@scopes)}
          />
          <EditingPresence.in_field :if={@collab} collab={@collab} node="meta" field="access_scopes" />
          <p
            id={@dom_prefix <> "pipeline_access_scopes-hint"}
            class="text-xs text-gray-500 dark:text-gray-400"
          >
            Space- or comma-separated. A client must carry every scope listed, as well as pass
            the groups or clients when those are set. Clients get scopes only from the token
            (JWT) they signed in with.
          </p>
        </div>
      <% end %>

      <p
        :for={message <- @errors}
        class="mt-1 text-xs text-red-600 dark:text-red-400"
        id={@dom_prefix <> "pipeline-access-error"}
      >
        {message}
      </p>
    </section>
    """
  end

  # -- the blocks a request meets --------------------------------------------

  @doc """
  The access blocks a request for this pipeline meets, outermost first:
  those of the pipelines that may wrap it (`Nesting.wrappers/2` entries,
  `%{pipeline, class}`) that have one, then its own when it has one. Each is
  `%{name, class, block}`, `class` `:matches` or `:may_match` for a
  wrapper (it takes every request this pipeline takes, or some of them)
  and `:own` for the pipeline's own. A request must pass every one
  (`Runner.cascade_step/2` checks each pipeline it enters).
  """
  @spec blocks(map(), [map()]) :: [map()]
  def blocks(own, wrappers) do
    around =
      for %{pipeline: pipeline, class: class} <- wrappers, Access.restricted?(pipeline) do
        %{name: Map.get(pipeline, :name), class: class, block: block_of(pipeline)}
      end

    if Access.restricted?(own),
      do: around ++ [%{name: nil, class: :own, block: block_of(own)}],
      else: around
  end

  defp block_of(pipeline) do
    %{
      access_groups: list_of(pipeline, :access_groups),
      access_clients: list_of(pipeline, :access_clients),
      access_scopes: list_of(pipeline, :access_scopes)
    }
  end

  defp list_of(pipeline, key) do
    case Map.get(pipeline, key) do
      list when is_list(list) -> list
      _none -> []
    end
  end

  @doc """
  How many of the roster's active clients pass the groups and clients of
  every block in `blocks` (`blocks/2`), as `{passing, active}`; nil when
  no block names groups or clients, so every signed-in client passes them,
  and `:hidden` when the member may not see every client (the roster is
  not `complete?`), so a count would say what the member sees, not who
  passes. Scopes are not counted: a client carries them only in the token
  it signs in with.
  """
  @spec passing([map()], map()) :: {non_neg_integer(), non_neg_integer()} | :hidden | nil
  def passing(blocks, roster) do
    naming =
      Enum.filter(blocks, &(&1.block.access_groups != [] or &1.block.access_clients != []))

    cond do
      naming == [] ->
        nil

      not Map.get(roster, :complete?, true) ->
        :hidden

      true ->
        active = Enum.filter(roster.users, & &1.active?)
        lets_in = Enum.count(active, fn user -> Enum.all?(naming, &names?(&1.block, user)) end)
        {lets_in, length(active)}
    end
  end

  defp names?(block, user) do
    user.id in block.access_clients or Enum.any?(user.groups, &(&1 in block.access_groups))
  end

  @doc """
  Who may run the pipeline, in words: every access block a request for it
  meets (`blocks/2`), its wrappers' and its own, and how many of the
  tenant's clients they let in (`passing/2`).
  """
  attr :id, :string, required: true
  attr :blocks, :list, required: true, doc: "`blocks/2`"
  attr :roster, :map, required: true, doc: "`roster/2`"

  def summary(assigns) do
    assigns =
      assign(assigns,
        passing: passing(assigns.blocks, assigns.roster),
        scopes?: Enum.any?(assigns.blocks, &(&1.block.access_scopes != []))
      )

    ~H"""
    <div id={@id} class="mb-3 space-y-1 text-xs text-gray-700 dark:text-gray-300">
      <p :if={@blocks == []} id={@id <> "-anyone"}>
        <span class="font-medium">Who can run it:</span>
        anyone. Neither this pipeline nor a pipeline around it has an access block.
      </p>
      <%= if @blocks != [] do %>
        <p class="font-medium">Who can run it</p>
        <ul class="list-disc space-y-0.5 pl-4">
          <li :for={{entry, index} <- Enum.with_index(@blocks)} id={@id <> "-block-#{index}"}>
            <%= if entry.class == :own do %>
              Its own block lets in {block_text(entry.block, @roster)}.
            <% else %>
              <span class="font-medium">{entry.name}</span>
              {if(entry.class == :matches,
                do: "wraps every request it takes",
                else: "wraps some of its requests"
              )} and lets in {block_text(entry.block, @roster)}.
            <% end %>
          </li>
        </ul>
        <p :if={length(@blocks) > 1}>A client must pass every one of these blocks.</p>
        <%= case @passing do %>
          <% {0, _active} -> %>
            <.callout id={@id <> "-nobody"} kind={:warning} size={:sm}>
              No active client of this tenant passes {if(length(@blocks) > 1,
                do: "these blocks",
                else: "this block"
              )}: every client is refused, unless a token's own groups let it in.
            </.callout>
          <% {lets_in, active} -> %>
            <p id={@id <> "-count"}>
              {lets_in} of the tenant's {active} active {if(active == 1,
                do: "client passes",
                else: "clients pass"
              )} the groups and clients{if(@scopes?,
                do: ", and then only with the scopes in their token",
                else: ""
              )}.
            </p>
          <% :hidden -> %>
            <p id={@id <> "-hidden"} class="text-gray-500 dark:text-gray-400">
              You cannot see every client of this tenant, so how many pass is not counted.
            </p>
          <% nil -> %>
        <% end %>
      <% end %>
    </div>
    """
  end

  # -- the pickers -------------------------------------------------------------

  @doc false
  # The Clients picker's chips and offers: the clients chosen (a stored id
  # the roster does not name stays, marked, so it can be removed: a deleted
  # client, or one this member may not see) and the others to add.
  def client_choice(clients, roster) do
    by_id = Map.new(roster.users, &{&1.id, &1})

    chosen =
      Enum.map(clients, fn id ->
        case Map.fetch(by_id, id) do
          {:ok, user} ->
            %{
              value: id,
              label: user.label,
              title: user.username,
              warning: if(user.active?, do: nil, else: :inactive),
              mono?: false
            }

          :error ->
            %{
              value: id,
              label: id,
              title: "No client of this tenant you can see has this id",
              warning: :unknown,
              mono?: true
            }
        end
      end)

    options =
      for user <- roster.users, user.id not in clients do
        %{
          value: user.id,
          label: user.label,
          hint: user.username,
          search: String.downcase("#{user.label} #{user.username}")
        }
      end

    warnings =
      Enum.flat_map([:inactive, :unknown], fn kind ->
        case for(%{warning: ^kind, label: label} <- chosen, do: label) do
          [] -> []
          labels -> [client_warning(kind, labels)]
        end
      end)

    %{chosen: chosen, options: options, warnings: warnings}
  end

  defp client_warning(:inactive, labels),
    do: "Inactive, so cannot sign in: #{Enum.join(labels, ", ")}."

  defp client_warning(:unknown, ids),
    do: "No client you can see has the id #{Enum.join(ids, ", ")}: remove it if it was deleted."

  @doc false
  # The Groups picker's chips and offers: the groups chosen, one no active
  # client is in marked (a typo there locks everyone out), and the groups
  # the tenant's clients are in to add, each with how many are in it. A
  # member who may not see every client (`roster/2`'s `complete?`) is told
  # no counts and no warnings: they would describe the clients it sees.
  def group_choice(groups, roster) do
    # Counts only when the roster holds every client; nil otherwise.
    counts =
      if Map.get(roster, :complete?, true) do
        roster.users
        |> Enum.filter(& &1.active?)
        |> Enum.flat_map(& &1.groups)
        |> Enum.frequencies()
      end

    chosen =
      Enum.map(groups, fn group ->
        count = group_count(counts, group)

        %{
          value: group,
          label: group,
          title: count && clients_text(count),
          warning: if(count == 0, do: :empty, else: nil),
          mono?: true
        }
      end)

    options =
      for group <- roster.groups, group not in groups do
        count = group_count(counts, group)
        %{value: group, label: group, hint: (count && clients_text(count)) || "", search: group}
      end

    %{
      chosen: chosen,
      options: options,
      warnings: empty_groups_warning(for %{warning: :empty, label: label} <- chosen, do: label)
    }
  end

  defp group_count(nil, _group), do: nil
  defp group_count(counts, group), do: Map.get(counts, group, 0)

  defp empty_groups_warning([]), do: []

  defp empty_groups_warning(empty) do
    them = if(length(empty) == 1, do: "it", else: "them")

    [
      "No active client is in #{Enum.join(empty, ", ")}, so nobody gets in through " <>
        "#{them} unless a token's own groups name #{them}."
    ]
  end

  defp clients_text(1), do: "1 client"
  defp clients_text(count), do: "#{count} clients"

  # How many offers show before any search: a short list is shown whole, a
  # long one only as the search narrows it (`AccessPicker`).
  @show_all 8

  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :field, :string, required: true
  attr :legend, :string, required: true
  attr :noun, :string, required: true
  attr :chosen, :list, required: true
  attr :options, :list, required: true
  attr :warnings, :list, required: true
  attr :none, :string, required: true
  attr :hint, :string, required: true
  attr :addable, :boolean, default: false
  attr :disabled, :boolean, required: true
  attr :input_class, :string, required: true
  attr :collab, :map, default: nil

  # Chosen values are checked checkboxes drawn as chips (unticking one
  # removes it); the offers are unchecked ones under a search box that the
  # `AccessPicker` hook filters in the browser. Each tick posts the form,
  # so the chosen and offered lists are always the server's.
  def picker(assigns) do
    assigns =
      assign(assigns,
        show_all: @show_all,
        shown_all?: length(assigns.options) <= @show_all
      )

    ~H"""
    <fieldset
      id={@id}
      data-editing-node="meta"
      data-editing-field={@field}
      class="relative mt-3 min-w-0 border-0 p-0"
    >
      <legend class="mb-1 block text-xs font-medium text-gray-700 dark:text-gray-300">
        {@legend}
      </legend>
      <%!-- None chosen still posts the field. --%>
      <input type="hidden" name={@name} value="" />
      <input
        :for={c <- if(@disabled, do: @chosen, else: [])}
        type="hidden"
        name={@name}
        value={c.value}
      />
      <div id={@id <> "-chosen"} class="flex flex-wrap gap-1" data-picker-chosen>
        <span :if={@chosen == []} class="text-xs text-gray-500 dark:text-gray-400">{@none}</span>
        <label
          :for={{c, index} <- Enum.with_index(@chosen)}
          id={@id <> "-chip-#{index}"}
          title={c.title}
          class={[
            "alternera-pill inline-flex max-w-full items-center gap-1",
            if(c.warning, do: "alternera-pill-amber", else: "alternera-pill-gray"),
            not @disabled &&
              "cursor-pointer has-[:focus-visible]:ring-2 has-[:focus-visible]:ring-blue-500"
          ]}
        >
          <input
            type="checkbox"
            id={@id <> "-chosen-#{index}"}
            name={if(@disabled, do: nil, else: @name)}
            value={c.value}
            checked
            disabled={@disabled}
            aria-label={"Remove " <> c.label}
            class="sr-only"
          />
          <.icon :if={c.warning} name="hero-exclamation-triangle-mini" class="h-3 w-3 shrink-0" />
          <span class={["truncate", c.mono? && "font-mono"]}>{c.label}</span>
          <.icon :if={not @disabled} name="hero-x-mark-mini" class="h-3 w-3 shrink-0" />
        </label>
      </div>
      <p
        :for={{warning, index} <- Enum.with_index(@warnings)}
        id={@id <> "-warning-#{index}"}
        class="mt-1 text-xs text-amber-700 dark:text-amber-400"
      >
        {warning}
      </p>
      <div
        :if={not @disabled}
        id={@id <> "-picker"}
        phx-hook="AccessPicker"
        data-show-all={@show_all}
        data-noun={@noun}
        data-name={@name}
        data-addable={@addable && "true"}
        class="mt-1.5"
      >
        <div id={@id <> "-search-box"} phx-update="ignore">
          <input
            type="search"
            id={@id <> "-search"}
            data-picker-search
            autocomplete="off"
            placeholder={if(@addable, do: "Find or add a #{@noun}…", else: "Find a #{@noun}…")}
            aria-label={if(@addable, do: "Find or add a #{@noun}", else: "Find a #{@noun}")}
            aria-describedby={@id <> "-status"}
            class={[@input_class, "w-full"]}
          />
        </div>
        <div
          role="group"
          aria-label={"#{@legend} to add"}
          class="mt-1 max-h-40 space-y-0.5 overflow-y-auto"
        >
          <label
            :for={{o, index} <- Enum.with_index(@options)}
            id={@id <> "-option-#{index}"}
            data-picker-option
            data-search={o.search}
            data-value={o.value}
            class={[
              "flex cursor-pointer items-center gap-2 rounded px-1 py-0.5 text-xs text-gray-700 hover:bg-gray-100 dark:text-gray-300 dark:hover:bg-gray-700/60",
              not @shown_all? && "hidden"
            ]}
          >
            <input
              type="checkbox"
              id={@id <> "-add-#{index}"}
              name={@name}
              value={o.value}
              class="alternera-check"
            />
            <span class="truncate">{o.label}</span>
            <span class="ml-auto truncate font-mono text-gray-500 dark:text-gray-400">{o.hint}</span>
          </label>
          <button
            :if={@addable}
            type="button"
            id={@id <> "-add-new"}
            data-picker-add
            class="hidden w-full rounded px-1 py-0.5 text-left text-xs text-blue-700 hover:bg-gray-100 dark:text-blue-300 dark:hover:bg-gray-700/60"
          >
            Add {@noun} <span class="font-mono" data-picker-add-name></span>
          </button>
        </div>
        <p
          id={@id <> "-status"}
          data-picker-status
          aria-live="polite"
          class="mt-1 text-xs text-gray-500 dark:text-gray-400"
        >
          {if(@shown_all?,
            do: "",
            else: "Type to find one of #{length(@options)} #{@noun}s."
          )}
        </p>
      </div>
      <p class="mt-1 text-xs text-gray-500 dark:text-gray-400">{@hint}</p>
      <EditingPresence.in_field :if={@collab} collab={@collab} node="meta" field={@field} />
    </fieldset>
    """
  end
end
