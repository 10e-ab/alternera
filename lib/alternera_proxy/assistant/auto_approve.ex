defmodule AlterneraProxy.Assistant.AutoApprove do
  @moduledoc """
  Which of the proxy's card tools (`ToolScope.needs_card/0`) run without a
  permission card, by group (`ToolScope.card_groups/0`).

  Two settings decide, and both must say yes:

    * the tenant's ceiling, `TenantConfig`'s `auto_approve`: the groups a
      tenant admin lets members skip the card for. A tenant without a row
      allows every group; a stored row keeps the groups it was saved with,
      so a group added later starts off.
    * the member's own choice, the user's `assistant_auto_approve`: the
      groups they want to run without asking. Empty by default. It is one
      list across tenants; each tenant's ceiling narrows it.

  `ConversationServer` asks `allowed?/3` before it opens a card, the one
  place both kinds of backend reach: the coding agent's `assistant_permission`
  call (the CLI keeps its `ask` rules, so every permission mode gets here)
  and the API turn's own check. An allowed call is still written to the
  transcript as a permission row, with the reason. Only the proxy's own
  tools are covered: the agent's built-in tools and other MCP servers ask
  as before.

  The assistant can change neither setting (`Validations.NotByAssistant`).
  """

  require Logger

  alias AlterneraProxy.Accounts.User
  alias AlterneraProxy.Assistant.TenantConfig
  alias AlterneraProxy.Assistant.ToolScope
  alias AlterneraProxy.SystemActor

  @proxy_tool_prefix "mcp__alternera_proxy__"

  @labels [
    writes: "Saves that go live",
    deletes: "Deletes",
    settings: "Tenant settings",
    trust: "Trust, access and routing",
    outbound: "Requests sent from the proxy"
  ]

  @groups Keyword.keys(@labels)

  @doc "The groups, in order."
  @spec groups() :: [atom()]
  def groups, do: @groups

  @doc "`{group, label}` pairs, in order, for the settings pages."
  @spec labels() :: [{atom(), String.t()}]
  def labels, do: @labels

  @doc "The label of `group`."
  @spec label(atom()) :: String.t()
  def label(group), do: Keyword.fetch!(@labels, group)

  @doc """
  The groups `user` has chosen that the tenant allows: what runs without a
  card for them there.
  """
  @spec effective(map(), String.t()) :: [atom()]
  def effective(user, tenant_id) do
    ceiling = TenantConfig.get(tenant_id).auto_approve
    Enum.filter(chosen(user), &(&1 in ceiling))
  end

  @doc """
  Whether the call of `tool_name` (the agent's name,
  `mcp__alternera_proxy__<tool>`) runs without a card for `user_id` in
  `tenant_id`: `{:ok, group}` when it does, `:card` otherwise. The user is
  read afresh, so a change on the settings page counts from the next call.
  """
  @spec allowed?(String.t(), String.t(), String.t()) :: {:ok, atom()} | :card
  def allowed?(tool_name, user_id, tenant_id) do
    with {:ok, group} <- group_of(tool_name),
         {:ok, user} <- read_user(user_id),
         true <- group in effective(user, tenant_id) do
      {:ok, group}
    else
      _ -> :card
    end
  end

  @doc "The group of a proxy tool's agent name, or `:error`."
  @spec group_of(String.t()) :: {:ok, atom()} | :error
  def group_of(@proxy_tool_prefix <> name) do
    case Enum.find(ToolScope.needs_card(), &(Atom.to_string(&1) == name)) do
      nil -> :error
      tool -> {:ok, ToolScope.card_group(tool)}
    end
  end

  def group_of(_tool_name), do: :error

  @doc "Keeps the known groups of `values` (atoms or strings), in order."
  @spec clean([atom() | String.t()] | nil) :: [atom()]
  def clean(values) when is_list(values) do
    names = Enum.map(values, &to_string/1)
    Enum.filter(@groups, &(Atom.to_string(&1) in names))
  end

  def clean(_values), do: []

  defp chosen(user), do: clean(Map.get(user, :assistant_auto_approve))

  defp read_user(user_id) do
    case Ash.get(User, user_id, actor: SystemActor.new()) do
      {:ok, user} ->
        {:ok, user}

      {:error, error} ->
        Logger.error(
          "[Assistant] user #{user_id} not read for auto-approval, asking with a card: #{inspect(error)}"
        )

        :error
    end
  end
end
