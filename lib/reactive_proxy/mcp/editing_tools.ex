defmodule ReactiveProxy.Mcp.EditingTools do
  @moduledoc """
  MCP tools that put an agent in a pipeline's shared editing draft
  (`ReactiveProxy.Editing.Session`) as a lease client: join, read what the
  others did, apply operations, save, leave.

  ## The token

  `join_editing_session` returns a `token`: url-safe Base64 (no padding) of
  `tenant_id|kind|document_id|client_id`. It carries no secret; every call
  checks that its tenant is the caller's, that its client id is a lease
  client (`mcp:...`) and that the session still has that client. A token
  whose session or client is gone (left, lease run out, session closed) is
  `editing_session_gone`; the agent joins again.

  Results are JSON-safe: atoms become strings, a refused operation
  `{:invalid, msg}` becomes `%{"invalid" => msg}`.
  """

  use Ash.Resource, domain: ReactiveProxy.Mcp, authorizers: [Ash.Policy.Authorizer]

  alias ReactiveProxy.Editing.Session
  alias ReactiveProxy.Editing.Sessions
  alias ReactiveProxy.Mcp.ErrorLog
  alias ReactiveProxy.Pipelines.Pipeline

  actions do
    action :list_editing_sessions, :map do
      description "Pipeline drafts people or agents are editing now."

      argument :kind, :string do
        description ~s|Document kind; only "pipeline" for now|
      end

      run fn input, context ->
        with {:ok, tenant_id} <- tenant(context),
             :ok <- check_kind(input.arguments[:kind]) do
          sessions =
            tenant_id
            |> Sessions.list()
            |> Enum.filter(&(&1.kind == :pipeline))

          {:ok, jsonify(%{sessions: sessions, count: length(sessions)})}
        else
          {:error, message} -> {:error, message}
        end
      end
    end

    action :join_editing_session, :map do
      description "Join a pipeline's shared draft."

      argument :kind, :string, description: ~s|Document kind; "pipeline" (default)|

      argument :document_id, :string do
        description "The pipeline's id; omit to start a draft of a new pipeline"
      end

      argument :watch, :boolean do
        description "true to only read (any member); false (default) to edit"
        default false
      end

      run fn input, context ->
        with {:ok, tenant_id} <- tenant(context),
             :ok <- check_kind(input.arguments[:kind]) do
          join(tenant_id, context.actor, input.arguments)
        else
          {:error, message} -> {:error, message}
        end
      end
    end

    action :get_editing_changes, :map do
      description "What changed in a joined draft after `since_rev`."

      argument :token, :string, allow_nil?: false, description: "From join_editing_session"
      argument :since_rev, :integer, allow_nil?: false, description: "The rev you have"

      run fn input, context ->
        with_session(context, input.arguments.token, "get editing changes", fn pid, client_id ->
          case Session.changes_since(pid, client_id, input.arguments.since_rev) do
            {:ok, changes} ->
              {:ok, jsonify(Map.put(changes, :resync, false))}

            {:resync, snapshot} ->
              {:ok, jsonify(%{resync: true, snapshot: snapshot})}

            {:error, reason} ->
              session_error("get editing changes", reason)
          end
        end)
      end
    end

    action :apply_editing_ops, :map do
      description "Apply operations to a joined draft."

      argument :token, :string, allow_nil?: false, description: "From join_editing_session"

      argument :ops, {:array, :map},
        allow_nil?: false,
        description: "Operations, at most 100, applied in order"

      argument :base_rev, :integer,
        allow_nil?: false,
        description: "The rev you last saw; `others` is what happened after it"

      run fn input, context ->
        with_session(context, input.arguments.token, "apply editing ops", fn pid, client_id ->
          case Session.apply_many(pid, client_id, input.arguments.ops, input.arguments.base_rev) do
            {:ok, result} -> {:ok, jsonify(result)}
            {:error, reason} -> session_error("apply editing ops", reason)
          end
        end)
      end
    end

    action :commit_editing_session, :map do
      description "Save a joined draft as the pipeline."

      argument :token, :string, allow_nil?: false, description: "From join_editing_session"

      argument :close, :boolean do
        description "true to leave after saving"
        default false
      end

      run fn input, context ->
        with_session(context, input.arguments.token, "commit editing session", fn pid,
                                                                                  client_id ->
          close = input.arguments[:close] == true

          case Session.commit(pid, client_id, close: close) do
            {:ok, info} ->
              {:ok, jsonify(Map.put(info, :committed, true))}

            {:error, {:base_moved, info}} ->
              {:ok, jsonify(%{committed: false, base_moved: base_moved(context.tenant, info)})}

            {:error, reason} ->
              session_error("commit editing session", reason)
          end
        end)
      end
    end

    action :leave_editing_session, :map do
      description "Leave a joined draft."

      argument :token, :string, allow_nil?: false, description: "From join_editing_session"

      run fn input, context ->
        with_session(context, input.arguments.token, "leave editing session", fn pid, client_id ->
          :ok = Session.leave(pid, client_id)
          {:ok, %{"ok" => true}}
        end)
      end
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    # Reading and watching are for any member; editing is refused by the
    # session itself for a key below tenant_admin (`:denied`).
    policy action([
             :list_editing_sessions,
             :join_editing_session,
             :get_editing_changes,
             :apply_editing_ops,
             :commit_editing_session,
             :leave_editing_session
           ]) do
      authorize_if {ReactiveProxy.Checks.ApiKeyRole,
                    roles: [:tenant_admin, :test_admin, :log_viewer]}
    end
  end

  # ── join ────────────────────────────────────────────────────────────────

  defp join(tenant_id, actor, args) do
    mode = if args[:watch] == true, do: :watch, else: :edit

    key =
      case args[:document_id] do
        id when is_binary(id) and id != "" -> Sessions.key(tenant_id, :pipeline, id)
        _ -> Sessions.new_key(tenant_id, :pipeline)
      end

    with :ok <- known_pipeline(key, actor),
         {:ok, pid} <- open(key),
         {:ok, client_id, snapshot} <- do_join(pid, actor, mode) do
      {_tenant, kind, document_id} = key

      result =
        snapshot
        |> Map.drop([:key, :kind])
        |> Map.merge(%{token: encode_token(tenant_id, kind, document_id, client_id), mode: mode})

      {:ok, jsonify(result)}
    end
  end

  # An existing pipeline's id must be one of the tenant's: a session for a
  # foreign or invented id would otherwise be started and fail to load.
  defp known_pipeline({tenant_id, :pipeline, "new:" <> _}, _actor) when is_binary(tenant_id),
    do: :ok

  defp known_pipeline({tenant_id, :pipeline, id}, actor) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} ->
        case Ash.get(Pipeline, uuid, actor: actor, tenant: tenant_id, not_found_error?: false) do
          {:ok, %Pipeline{}} ->
            :ok

          {:ok, nil} ->
            {:error, "not_found: no pipeline #{id} in this tenant"}

          {:error, error} ->
            ErrorLog.log("find pipeline to join", error)
            {:error, "Failed to find the pipeline: #{inspect(error)}"}
        end

      :error ->
        {:error, "not_found: #{inspect(id)} is not a pipeline id"}
    end
  end

  defp open(key) do
    case Sessions.open(key) do
      {:ok, pid} ->
        {:ok, pid}

      {:error, reason} ->
        ErrorLog.log("open editing session", reason)
        {:error, "Could not open the editing session: #{inspect(reason)}"}
    end
  end

  defp do_join(pid, actor, mode) do
    case Session.join(pid, actor, lease: true, mode: mode) do
      {:ok, client_id, snapshot} ->
        {:ok, client_id, snapshot}

      {:error, {:editor_cap, names}} ->
        ErrorLog.log("join editing session", {:editor_cap, names})

        {:error,
         "editor_cap: #{Enum.join(names, ", ")} is editing this draft and the licence allows " <>
           "one editor at a time. Join with watch: true to read along, or wait"}

      {:error, :denied} ->
        ErrorLog.log("join editing session", :denied)

        {:error,
         "denied: this API key may not edit pipelines (it needs the tenant_admin role); " <>
           "join with watch: true to read"}

      {:error, reason} ->
        ErrorLog.log("join editing session", reason)
        {:error, "Could not join the editing session: #{inspect(reason)}"}
    end
  end

  # ── token and session ───────────────────────────────────────────────────

  defp encode_token(tenant_id, kind, document_id, client_id) do
    Base.url_encode64("#{tenant_id}|#{kind}|#{document_id}|#{client_id}", padding: false)
  end

  defp decode_token(token) do
    with {:ok, raw} <- Base.url_decode64(token, padding: false),
         [tenant_id, "pipeline", document_id, "mcp:" <> _ = client_id] <-
           String.split(raw, "|", parts: 4) do
      {:ok, {tenant_id, :pipeline, document_id}, client_id}
    else
      _ -> :error
    end
  end

  defp with_session(context, token, operation, fun) do
    with {:ok, tenant_id} <- tenant(context),
         {:ok, key, client_id} <- resolve(token, tenant_id, operation) do
      try do
        fun.(Sessions.lookup(key), client_id)
      catch
        :exit, reason ->
          ErrorLog.log(operation, {:session_exit, reason})
          gone()
      end
    end
  end

  # The session behind the token, when it runs and still has the client.
  defp resolve(token, tenant_id, operation) do
    with {:ok, {^tenant_id, _kind, _id} = key, client_id} <- decode_token(token),
         pid when is_pid(pid) <- Sessions.lookup(key),
         true <- joined?(pid, client_id) do
      {:ok, key, client_id}
    else
      _ ->
        ErrorLog.log(operation, :editing_session_gone)
        gone()
    end
  end

  defp joined?(pid, client_id) do
    pid |> Session.snapshot() |> Map.fetch!(:clients) |> Enum.any?(&(&1.id == client_id))
  catch
    :exit, _ -> false
  end

  defp gone do
    {:error,
     "editing_session_gone: the session or your place in it is gone (left, idle too long, or " <>
       "closed). Call join_editing_session again"}
  end

  defp session_error(operation, reason) do
    ErrorLog.log(operation, reason)

    case reason do
      :rate_limited ->
        {:error, "rate_limited: more than 20 calls a second; slow down"}

      :too_many ->
        {:error, "too_many: at most 100 operations in one call"}

      reason when reason in [:not_joined, :unknown] ->
        gone()

      :watching ->
        {:error, "watching: you joined with watch: true; join again to edit"}

      :denied ->
        {:error, "denied: this API key may not edit pipelines"}

      %{__exception__: true} = error ->
        {:error, "validation: #{Exception.message(error)}"}

      other ->
        {:error, "#{operation} failed: #{inspect(other)}"}
    end
  end

  # What the outside save did: the version row's changes.
  defp base_moved(tenant_id, info) do
    diff =
      with id when not is_nil(id) <- Map.get(info, :version_id),
           {:ok, version} <-
             Ash.get(Pipeline.Version, id, authorize?: false, tenant: tenant_id) do
        version.changes
      else
        nil ->
          nil

        {:error, error} ->
          ErrorLog.log("read the version behind base_moved", error)
          nil
      end

    Map.put(info, :diff, diff)
  end

  defp tenant(%{tenant: tenant_id}) when is_binary(tenant_id), do: {:ok, tenant_id}
  defp tenant(_context), do: {:error, "No tenant selected; use switch_tenant first"}

  defp check_kind(kind) when kind in [nil, "pipeline"], do: :ok

  defp check_kind(kind),
    do: {:error, "Unsupported kind #{inspect(kind)}; only \"pipeline\" can be edited together"}

  # ── JSON-safe results ───────────────────────────────────────────────────

  defp jsonify(%DateTime{} = value), do: DateTime.to_iso8601(value)
  defp jsonify(%NaiveDateTime{} = value), do: NaiveDateTime.to_iso8601(value)
  defp jsonify(%Date{} = value), do: Date.to_iso8601(value)
  defp jsonify(%Decimal{} = value), do: Decimal.to_string(value)
  defp jsonify(%{__struct__: _} = value), do: value |> Map.from_struct() |> jsonify()
  defp jsonify(%{} = map), do: Map.new(map, fn {k, v} -> {to_string(k), jsonify(v)} end)
  defp jsonify(list) when is_list(list), do: Enum.map(list, &jsonify/1)
  defp jsonify({:invalid, message}), do: %{"invalid" => jsonify(message)}
  defp jsonify({:editor_cap, names}), do: %{"editor_cap" => jsonify(names)}
  defp jsonify(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> jsonify()
  defp jsonify(value) when is_nil(value) or is_boolean(value), do: value
  defp jsonify(value) when is_atom(value), do: Atom.to_string(value)
  defp jsonify(value) when is_pid(value) or is_reference(value), do: inspect(value)
  defp jsonify(value), do: value
end
