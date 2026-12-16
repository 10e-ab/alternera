defmodule Alternera.Assistant.Folders do
  @moduledoc """
  The folders the coding agent works in (spec 057, D3): an installation
  setting of the coding agent backend, `backends["claude_code"]` keys
  `"working_dir"` and `"extra_dirs"`, set by a super admin on the
  installation's Assistant card. A folder gives the agent its built-in file
  and command tools on the proxy's machine (`Assistant.Agent.Claude`), so
  `ConversationServer` uses them only in a super admin's conversations; every
  write and command still waits for a permission card.

  `normalize/1` gives "no folder" one shape (blank is nil, blank and repeated
  extra folders dropped); `problem/1` says why a path cannot be used, or
  nil. The paths come only from that card; nothing a page or a tool result
  says is ever checked or used here.
  """

  alias Alternera.Accounts.ApiKey
  alias Alternera.Assistant.Backends
  alias Alternera.Assistant.ToolScope

  @doc "The working folder and extra folders as stored, `{nil, []}` when unset."
  @spec configured() :: {String.t() | nil, [String.t()]}
  def configured do
    config = Backends.config("claude_code")
    {working_dir, extra_dirs} = normalize({config["working_dir"], config["extra_dirs"]})
    {working_dir, if(working_dir, do: extra_dirs, else: [])}
  end

  @doc """
  Whether `user`'s conversations on the coding agent hold the built-in file
  and command tools: a super admin, with a working folder set. Such a
  conversation reads nothing a tenant's admins wrote at the system
  prompt's authority (the tenant's system prompt, its notes, its tool
  descriptions): `ConversationServer` gives it the shipped prompt, and the
  MCP endpoint the shipped tool descriptions.
  """
  @spec host_tools?(term()) :: boolean()
  def host_tools?(%{is_super_admin: true}), do: elem(configured(), 0) != nil
  def host_tools?(_user), do: false

  @doc """
  Whether an MCP request by `actor` must read the shipped context only (tool
  descriptions, the pipeline guide, recipes and migration guides) and none
  of the tenant's edits of it: a conversation key (`ToolScope`) whose user
  holds the file and command tools (`host_tools?/1`). Any conversation of
  such a user counts, an API backend's too, since the key does not say
  which backend its conversation runs on; there it only means the shipped
  text.
  """
  @spec shipped_context_only?(term()) :: boolean()
  def shipped_context_only?(actor) do
    ToolScope.conversation_key?(ApiKey.from_actor(actor)) and host_tools?(actor)
  end

  @doc "Trims a working folder (blank: nil) and extra folders (blanks and repeats dropped)."
  @spec normalize({term(), term()}) :: {String.t() | nil, [String.t()]}
  def normalize({working_dir, extra_dirs}), do: {trim(working_dir), trim_list(extra_dirs)}

  @doc """
  Why `path` cannot be a folder the agent works in, or nil: it must be an
  absolute path to an existing directory the proxy's OS user can list.
  """
  @spec problem(String.t()) :: String.t() | nil
  def problem(path) when is_binary(path) do
    cond do
      Path.type(path) != :absolute -> "must be an absolute path"
      not File.exists?(path) -> "does not exist"
      not File.dir?(path) -> "is not a folder"
      true -> unreadable(path)
    end
  end

  defp unreadable(path) do
    case File.ls(path) do
      {:ok, _entries} -> nil
      {:error, reason} -> "cannot be read (#{:file.format_error(reason)})"
    end
  end

  defp trim(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp trim(_value), do: nil

  defp trim_list(values) when is_list(values) do
    values
    |> Enum.map(&trim/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp trim_list(_values), do: []
end
