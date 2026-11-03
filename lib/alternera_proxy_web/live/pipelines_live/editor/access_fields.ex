defmodule AlterneraProxyWeb.PipelinesLive.Editor.AccessFields do
  @moduledoc """
  A pipeline's access block (`AlterneraProxy.Pipelines.Access`) as the
  pipeline editors edit it: the editor's Details column
  (`Editor.DetailsColumn`) and the flow's pipeline settings
  (`FlowPipelinePanel`). Both post the fields as `pipeline[access_groups]`
  (the group names, comma-separated), `pipeline[access_scopes]` (the scopes,
  space- or comma-separated) and `pipeline[access_proxy_users][]` (the ids
  of the proxy users ticked, after a hidden `""` so that none ticked still
  posts the field).

  Setting a block is licensed client auth (`:client_auth`); without the
  licence the fields show disabled with a notice, and the block can only be
  cleared, so a lapsed installation can still save a pipeline that has one.
  Disabled fields do not post, so hidden fields carry the values shown,
  in the order they are stored: a save then writes back what is stored,
  which the resource's gate does not count as a change.

  Pure helpers here read what the fields post (`parse_groups/1`,
  `parse_scopes/1`, `parse_ids/2`) and the tenant's proxy users they offer (`roster/2`).
  """

  use Phoenix.Component

  import AlterneraProxyWeb.Components.Callout, only: [callout: 1]
  import AlterneraProxyWeb.Components.Icon, only: [icon: 1]

  require Logger

  alias AlterneraProxy.Accounts.ProxyUser
  alias AlterneraProxyWeb.PipelinesLive.EditingPresence

  @help "Empty: anyone may run this pipeline. Otherwise a caller outside it is answered 403, " <>
          "and no other pipeline runs instead."

  @doc "The help line under the block's heading."
  def help, do: @help

  @doc "Whether the client auth licence covers setting a block."
  @spec licensed?() :: boolean()
  def licensed?, do: AlterneraProxy.Licensing.feature_enabled?(:client_auth)

  @doc """
  The tenant's proxy users the fields offer (`%{id, label, username}`, by
  display name, inactive ones marked) and the groups they are in. Read
  through the resource, so its read policy applies: a member who may not
  see proxy users is offered none, and a stored id shows as itself.
  """
  @spec roster(String.t() | nil, term()) :: %{users: [map()], groups: [String.t()]}
  def roster(nil, _actor), do: %{users: [], groups: []}
  def roster(_tenant_id, nil), do: %{users: [], groups: []}

  def roster(tenant_id, actor) do
    case ProxyUser.read(actor: actor, tenant: tenant_id) do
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
                username: user.username
              }
            end),
          groups: users |> Enum.flat_map(&(&1.groups || [])) |> Enum.uniq() |> Enum.sort()
        }

      {:error, error} ->
        Logger.error(
          "Failed to load the proxy users of tenant #{tenant_id} for a pipeline's access block: " <>
            inspect(error)
        )

        %{users: [], groups: []}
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
  The proxy user ids as posted, blanks dropped, those already in `current`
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

  @doc "The group names as the text field shows them."
  @spec groups_text([String.t()] | nil) :: String.t()
  def groups_text(groups) when is_list(groups), do: Enum.join(groups, ", ")
  def groups_text(_none), do: ""

  @doc "The scopes as the text field shows them."
  @spec scopes_text([String.t()] | nil) :: String.t()
  def scopes_text(scopes) when is_list(scopes), do: Enum.join(scopes, " ")
  def scopes_text(_none), do: ""

  @doc """
  The block's fields. `variant` is `"editor"` for the Details column (its
  heading and inputs) or `"flow"` for the flow's settings panel.
  """
  attr :dom_prefix, :string, required: true, doc: "put before every DOM id here"
  attr :groups, :list, required: true
  attr :proxy_users, :list, required: true
  attr :scopes, :list, default: []
  attr :roster, :map, required: true, doc: "`roster/2`"
  attr :licensed, :boolean, required: true
  attr :read_only, :boolean, default: false
  attr :clear_event, :string, required: true
  attr :target, :any, default: nil
  attr :collab, :map, default: nil
  attr :errors, :list, default: []
  attr :variant, :string, default: "editor", values: ~w(editor flow)

  def fields(assigns) do
    known = MapSet.new(assigns.roster.users, & &1.id)

    assigns =
      assign(assigns,
        disabled: assigns.read_only or not assigns.licensed,
        restricted?: assigns.groups != [] or assigns.proxy_users != [] or assigns.scopes != [],
        # A stored id the roster does not name (a deleted user, or one this
        # member may not see) stays listed, ticked, so it can be removed.
        unknown: Enum.reject(assigns.proxy_users, &MapSet.member?(known, &1)),
        input_class:
          if(assigns.variant == "flow", do: "alternera-input-xs", else: "alternera-input-sm")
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
        id={@dom_prefix <> "pipeline-access-help"}
        class="mb-2 text-xs text-gray-500 dark:text-gray-400"
      >
        {help()}
      </p>

      <.callout
        :if={not @licensed}
        id={@dom_prefix <> "pipeline-access-unlicensed"}
        kind={:info}
        size={:sm}
        class="mb-2"
      >
        Setting who may run a pipeline needs the client auth licence. A stored block stays in force and can be cleared.
      </.callout>

      <div class="relative space-y-1">
        <label
          for={@dom_prefix <> "pipeline_access_groups"}
          class="block text-xs font-medium text-gray-700 dark:text-gray-300"
        >
          Groups
        </label>
        <input
          type="text"
          id={@dom_prefix <> "pipeline_access_groups"}
          name="pipeline[access_groups]"
          value={groups_text(@groups)}
          disabled={@disabled}
          data-editing-node="meta"
          data-editing-field="access_groups"
          phx-debounce="400"
          autocomplete="off"
          placeholder="e.g., billing, partners"
          aria-describedby={@dom_prefix <> "pipeline_access_groups-hint"}
          class={[@input_class, "w-full font-mono"]}
        />
        <input
          :if={@disabled}
          type="hidden"
          name="pipeline[access_groups]"
          value={groups_text(@groups)}
        />
        <EditingPresence.in_field :if={@collab} collab={@collab} node="meta" field="access_groups" />
        <p
          id={@dom_prefix <> "pipeline_access_groups-hint"}
          class="text-xs text-gray-500 dark:text-gray-400"
        >
          Comma-separated. A caller signed in as a proxy user in one of them may run it.
          <span :if={@roster.groups != []} id={@dom_prefix <> "pipeline-access-known-groups"}>
            Proxy users' groups: <span class="font-mono">{Enum.join(@roster.groups, ", ")}</span>.
          </span>
        </p>
      </div>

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
          Space- or comma-separated. A caller must carry every scope listed, as well as pass
          the groups and proxy users when those are set. Callers get scopes only from the token
          (JWT) they signed in with.
        </p>
      </div>

      <fieldset
        id={@dom_prefix <> "pipeline-access-proxy-users"}
        data-editing-node="meta"
        data-editing-field="access_proxy_users"
        class="relative mt-3 min-w-0 border-0 p-0 m-0"
      >
        <legend class="block text-xs font-medium text-gray-700 dark:text-gray-300 mb-1">
          Proxy users
        </legend>
        <%!-- None ticked still posts the field. --%>
        <input type="hidden" name="pipeline[access_proxy_users][]" value="" />
        <input
          :for={id <- if(@disabled, do: @proxy_users, else: [])}
          type="hidden"
          name="pipeline[access_proxy_users][]"
          value={id}
        />
        <p
          :if={@roster.users == [] and @unknown == []}
          id={@dom_prefix <> "pipeline-access-no-users"}
          class="text-xs text-gray-500 dark:text-gray-400"
        >
          This tenant has no proxy users.
        </p>
        <div class="max-h-40 space-y-1 overflow-y-auto">
          <label
            :for={user <- @roster.users}
            class="flex items-center gap-2 text-xs text-gray-700 dark:text-gray-300"
            title={user.username}
          >
            <input
              type="checkbox"
              id={@dom_prefix <> "pipeline-access-user-#{user.id}"}
              name={if(@disabled, do: nil, else: "pipeline[access_proxy_users][]")}
              value={user.id}
              checked={user.id in @proxy_users}
              disabled={@disabled}
              class="alternera-check"
            />
            <span class="truncate">{user.label}</span>
          </label>
          <label
            :for={id <- @unknown}
            class="flex items-center gap-2 text-xs text-gray-700 dark:text-gray-300"
            title="No proxy user of this tenant you can see has this id"
          >
            <input
              type="checkbox"
              id={@dom_prefix <> "pipeline-access-user-#{id}"}
              name={if(@disabled, do: nil, else: "pipeline[access_proxy_users][]")}
              value={id}
              checked
              disabled={@disabled}
              class="alternera-check"
            />
            <span class="truncate font-mono">{id}</span>
          </label>
        </div>
        <EditingPresence.in_field
          :if={@collab}
          collab={@collab}
          node="meta"
          field="access_proxy_users"
        />
      </fieldset>

      <p
        :for={message <- @errors}
        class="mt-1 text-xs text-red-600 dark:text-red-400"
        id={@dom_prefix <> "pipeline-access-error"}
      >
        {message}
      </p>

      <button
        :if={not @licensed and not @read_only and @restricted?}
        type="button"
        id={@dom_prefix <> "pipeline-access-clear"}
        phx-click={@clear_event}
        phx-target={@target}
        class="alternera-btn alternera-btn-danger-outline alternera-btn-xs mt-2"
      >
        <.icon name="hero-x-mark" class="w-3 h-3 mr-1" /> Clear access
      </button>
    </section>
    """
  end
end
