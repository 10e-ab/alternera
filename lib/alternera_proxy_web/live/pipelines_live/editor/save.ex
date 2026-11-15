defmodule AlterneraProxyWeb.PipelinesLive.Editor.Save do
  @moduledoc """
  What the pipeline editor (`PipelinesLive.Editor`) makes of its form and
  its draft when it saves, and the pipeline its preview runs:

    * the form's schemaless changeset (`build_changeset/2`), validated as
      the resource validates a save;
    * the form's params as the resource takes them (`prepare_params/2`),
      and the save outside an editing session that creates or updates the
      pipeline with them (`save_pipeline/3`); a create in a session ends
      in `created/4`;
    * a refused save on the socket (`assign_save_error/2`): each refusal
      under the node or panel it names, the rest as the form's error;
    * the pipeline as the preview runs it (`preview_pipeline/2`), built
      from the same params with the ids save gives.

  It logs through `Editor.log/2`, so a level the editor's tests set for
  the editor covers it; the host and the stored sections it reads through
  the editor too (`Editor.notify_host/2`, `Editor.previous_sections/1`).

  ## What a save writes

  Save writes `before`, `implementation`, `after`, `on_error`,
  `parameters` and `deadline_ms`, building the update from the pipeline
  as the page handed it in (`given_pipeline`), not from `@pipeline`: label
  and condition edits are made on `@pipeline` in place, and a changeset
  whose data already holds the new values sees no change to write.
  """

  import Phoenix.Component, only: [assign: 3]

  alias AlterneraProxy.HostPattern
  alias AlterneraProxy.Pipelines
  alias AlterneraProxy.Pipelines.ApiActions
  alias AlterneraProxy.Pipelines.Flow
  alias AlterneraProxy.Pipelines.Node
  alias AlterneraProxy.Pipelines.PreviewUpstream
  alias AlterneraProxy.Settings.Defaults
  alias AlterneraProxyWeb.PipelinesLive.Editor
  alias AlterneraProxyWeb.PipelinesLive.Editor.AccessFields
  alias AlterneraProxyWeb.PipelinesLive.Editor.Draft
  alias AlterneraProxyWeb.PipelinesLive.EditorTree

  @default_deadline_ms 10_000
  @over_limit_values ["refuse", "bypass"]
  @failure_log_level_values ["off", "debug", "info", "warning", "error"]

  @doc """
  Created: a new pipeline's session ends with its create. Kept open, the
  page opens the editor again on the stored pipeline (its own session);
  unread back, it closes as on Save and close. Either way the page shows
  the save's `warnings` (`{:pipeline_saved, action, warnings}`): the
  editor component that holds them now is replaced by the edit route's.
  """
  def created(socket, id, close?, warnings) do
    case Ash.get(AlterneraProxy.Pipelines.Pipeline, id, actor: socket.assigns.current_user) do
      {:ok, pipeline} ->
        keep_unsaved_outputs(socket, pipeline)

        Editor.notify_host(
          socket,
          {:pipeline_saved, if(close?, do: :created, else: {:created_open, pipeline}), warnings}
        )

      {:error, error} ->
        Editor.log(
          :error,
          "PipelinesLive.Editor: created pipeline #{id} could not be read back: #{inspect(error)}"
        )

        Editor.notify_host(socket, {:pipeline_saved, :created, warnings})
    end
  end

  @doc """
  The last save's warnings, shown by the page above the Save bar, go
  with a failed save, a discarded draft and *Take theirs*: what they
  warned about is no longer what the editor holds.
  """
  def clear_save_warnings(socket) do
    Editor.notify_host(socket, :pipeline_editor_save_warnings_cleared)
    socket
  end

  @doc "The pipeline as the preview runs it: the form's fields and the conditions, with the sections (the editor's, or `sections`) as stored and with the ids save gives."
  def preview_pipeline(socket, sections \\ nil) do
    %{pipeline: pipeline, form: form, tenant_id: tenant_id} = socket.assigns
    params = prepare_params(%{"conditions" => pipeline.conditions}, tenant_id)

    stored =
      (sections || socket.assigns.sections)
      |> Draft.stored_sections()
      |> EditorTree.with_ids(Editor.previous_sections(socket.assigns))
      |> Map.new(fn {name, nodes} -> {name, drop_typed_timeouts(nodes)} end)

    %{
      id: pipeline.id,
      name: Ecto.Changeset.get_field(form.source, :name),
      tenant_id: tenant_id,
      host_pattern: Ecto.Changeset.get_field(form.source, :host_pattern),
      private: Ecto.Changeset.get_field(form.source, :private) == true,
      conditions: params["conditions"],
      before: Map.get(stored, "before", []),
      implementation: Map.get(stored, "implementation", []),
      after: Map.get(stored, "after", []),
      on_error: Map.get(stored, "on_error", []),
      deadline_ms: deadline(Ecto.Changeset.get_field(form.source, :deadline_ms)),
      body_max_bytes: body_limit(Ecto.Changeset.get_field(form.source, :body_max_bytes)),
      over_limit: over_limit(Ecto.Changeset.get_field(form.source, :over_limit)),
      step_outputs: Map.get(socket.assigns, :step_outputs) || %{},
      # A preview run as a call binds the caller's values by it.
      parameters: Draft.stored_parameters(Map.get(pipeline, :parameters)),
      # The context its steps write (spec 063).
      context: Map.get(pipeline, :context) || []
    }
  end

  defp drop_typed_timeouts(nodes) do
    Node.map_tree(nodes, "", fn
      %{"timeout_ms" => ms} = node, _path when not is_integer(ms) ->
        Map.delete(node, "timeout_ms")

      node, _path ->
        node
    end)
  end

  defp deadline(ms) when is_integer(ms) and ms >= 1 and ms <= 600_000, do: ms
  defp deadline(_ms), do: @default_deadline_ms

  # 0 is no limit; any other non-negative whole number is the limit.
  defp body_limit(bytes) when is_integer(bytes) and bytes >= 0, do: bytes

  defp body_limit(_bytes), do: nil

  defp over_limit(value) when value in @over_limit_values, do: value
  defp over_limit(_value), do: "refuse"

  @doc "Save outside an editing session: creates the pipeline (`nil`) or updates the given one from the form's params."
  def save_pipeline(socket, nil, pipeline_params) do
    params = prepare_params(pipeline_params, socket.assigns.tenant_id)
    sections = params["sections"] || %{}

    result =
      AlterneraProxy.Pipelines.Pipeline
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: params["tenant_id"],
          name: params["name"],
          host_pattern: params["host_pattern"],
          description: params["description"],
          priority: params["priority"],
          enabled: params["enabled"],
          private: params["private"],
          deadline_ms: params["deadline_ms"],
          body_max_bytes: params["body_max_bytes"],
          over_limit: params["over_limit"] || "refuse",
          failure_log_level: params["failure_log_level"] || "debug",
          access_groups: AccessFields.parse_groups(params["access_groups"]),
          access_proxy_users: AccessFields.parse_ids(params["access_proxy_users"]),
          access_scopes: AccessFields.parse_scopes(params["access_scopes"]),
          conditions: params["conditions"] || [],
          before: Map.get(sections, "before", []),
          implementation: Map.get(sections, "implementation", []),
          after: Map.get(sections, "after", []),
          on_error: Map.get(sections, "on_error", []),
          labels: params["labels"] || %{},
          parameters: params["parameters"] || [],
          context: params["context"] || [],
          # The Connected Exchange box (a seed from an exchange starts
          # linked to it), never from the form.
          source_exchange_id: socket.assigns.linked_exchange_id
        },
        actor: socket.assigns.current_user
      )
      |> Ash.create()

    case result do
      {:ok, pipeline} ->
        keep_unsaved_outputs(socket, pipeline)
        # Clear the pipelines cache for this tenant so changes are reflected immediately
        Pipelines.clear_cache(params["tenant_id"])
        Editor.notify_host(socket, {:pipeline_saved, :created, record_warnings(pipeline)})
        {:noreply, socket}

      {:error, error} ->
        Editor.log(:error, "Failed to create pipeline: #{inspect(error)}")
        {:noreply, assign_save_error(socket, error)}
    end
  end

  def save_pipeline(socket, _id, pipeline_params) do
    params = prepare_params(pipeline_params, socket.assigns.tenant_id)
    sections = params["sections"] || %{}

    update_attrs = %{
      name: params["name"],
      host_pattern: params["host_pattern"],
      description: params["description"],
      priority: params["priority"],
      enabled: params["enabled"],
      private: params["private"],
      deadline_ms: params["deadline_ms"],
      # Always present: nil (the field cleared) unsets the limit.
      body_max_bytes: params["body_max_bytes"],
      over_limit: posted_or_stored(params, socket.assigns.given_pipeline, :over_limit, "refuse"),
      failure_log_level:
        posted_or_stored(params, socket.assigns.given_pipeline, :failure_log_level, "debug"),
      # Posted by the Access fields (hidden ones while they are disabled);
      # a submit without them keeps the stored block.
      access_groups: posted_access_groups(params, socket.assigns.given_pipeline),
      access_proxy_users: posted_access_users(params, socket.assigns.given_pipeline),
      access_scopes: posted_access_scopes(params, socket.assigns.given_pipeline),
      conditions: params["conditions"] || [],
      before: Map.get(sections, "before", []),
      implementation: Map.get(sections, "implementation", []),
      after: Map.get(sections, "after", []),
      on_error: Map.get(sections, "on_error", []),
      labels: params["labels"] || %{},
      parameters: params["parameters"] || [],
      context: params["context"] || [],
      # The Connected Exchange box; `ValidateSourceExchange` checks a new link.
      source_exchange_id: socket.assigns.linked_exchange_id
    }

    # The changeset starts from the pipeline as the page handed it in, not
    # from `@pipeline`: label and condition edits are made on `@pipeline`
    # in place, and Ash writes only what differs from the changeset's data,
    # so an edited `@pipeline` would make those edits look like no change.
    result =
      socket.assigns.given_pipeline
      |> Ash.Changeset.for_update(:update, update_attrs, actor: socket.assigns.current_user)
      |> Ash.update()

    case result do
      {:ok, updated_pipeline} ->
        # Clear the pipelines cache for this tenant so changes are reflected immediately
        Pipelines.clear_cache(params["tenant_id"])
        Editor.notify_host(socket, {:pipeline_saved, :updated, record_warnings(updated_pipeline)})
        {:noreply, socket}

      {:error, error} ->
        Editor.log(:error, "Failed to update pipeline: #{inspect(error)}")
        {:noreply, assign_save_error(socket, error)}
    end
  end

  # A select the form always posts; a submit without it (an API-shaped
  # params map) keeps the stored value, else the default.
  defp posted_or_stored(params, stored, field, default),
    do: params[Atom.to_string(field)] || Map.get(stored, field) || default

  defp posted_access_groups(params, stored) do
    case Map.fetch(params, "access_groups") do
      {:ok, posted} -> AccessFields.parse_groups(posted)
      :error -> Map.get(stored, :access_groups) || []
    end
  end

  defp posted_access_scopes(params, stored) do
    case Map.fetch(params, "access_scopes") do
      {:ok, posted} -> AccessFields.parse_scopes(posted)
      :error -> Map.get(stored, :access_scopes) || []
    end
  end

  defp posted_access_users(params, stored) do
    current = Map.get(stored, :access_proxy_users) || []

    case Map.fetch(params, "access_proxy_users") do
      {:ok, posted} -> AccessFields.parse_ids(posted, current)
      :error -> current
    end
  end

  # An upstream call made before the pipeline existed goes onto it now. A
  # failure is logged and does not undo the create: the call can be made
  # again on the saved pipeline.
  defp keep_unsaved_outputs(socket, pipeline) do
    %{current_user: user, tenant_id: tenant_id, unsaved_outputs: outputs} = socket.assigns

    case Map.get(outputs, PreviewUpstream.key()) do
      nil ->
        :ok

      entry ->
        case ApiActions.keep_upstream_output(pipeline.id, entry, %{actor: user, tenant: tenant_id}) do
          {:ok, _pipeline} ->
            :ok

          {:error, error} ->
            Editor.log(
              :error,
              "PipelinesLive.Editor: failed to keep the upstream call on new pipeline " <>
                "#{pipeline.id}: #{inspect(error)}"
            )

            :ok
        end
    end
  end

  # A save without an editing session (`save_pipeline/3`): the warnings
  # `Pipelines.Changes.ValidateDeclarations` put on the stored record.
  defp record_warnings(record), do: Map.get(record.__metadata__ || %{}, :warnings, [])

  @doc "A refused or failed save on the socket: each refusal under the node or panel it names (`step_errors`, `parameter_errors`, `context_errors`), the rest as the form's error, the save's warnings cleared."
  def assign_save_error(socket, %Ash.Error.Invalid{errors: errors}) do
    info = Draft.node_info(socket.assigns.sections, Editor.previous_sections(socket.assigns))

    {step_errors, other} =
      Enum.reduce(errors, {%{}, []}, fn error, {by_node, rest} ->
        case node_error(error, info) do
          {key, message} -> {Map.update(by_node, key, [message], &(&1 ++ [message])), rest}
          nil -> {by_node, rest ++ [error]}
        end
      end)

    form_error =
      cond do
        other != [] -> format_error(%Ash.Error.Invalid{errors: other})
        step_errors != %{} -> "The pipeline was not saved: a step needs attention."
        true -> nil
      end

    parameter_errors =
      for %{field: :parameters, message: message} when is_binary(message) <- errors,
          do: message

    context_errors =
      for %{field: :context, message: message} when is_binary(message) <- errors,
          do: message

    socket
    |> assign(:step_errors, step_errors)
    |> assign(:form_error, form_error)
    |> assign(:parameter_errors, parameter_errors)
    |> assign(:context_errors, context_errors)
    |> clear_save_warnings()
  end

  def assign_save_error(socket, error) do
    socket
    |> clear_save_warnings()
    |> assign(:step_errors, %{})
    |> assign(:parameter_errors, [])
    |> assign(:context_errors, [])
    |> assign(:form_error, format_error(error))
  end

  @section_fields Flow.keys()

  defp node_error(%{field: field, message: message}, info)
       when field in @section_fields and is_binary(message) do
    with {_section, label, text} <- Pipelines.Validation.locate(message),
         {key, _info} <-
           Enum.find(info, fn {_key, %{id: id}} -> id == label end) ||
             Enum.find(info, fn {_key, %{path: path}} -> path == label end) do
      {key, text}
    else
      _ -> nil
    end
  end

  defp node_error(_error, _info), do: nil

  @doc "The schemaless changeset the editor's form is built from: the pipeline's match fields, cast and validated as Save validates them."
  def build_changeset(pipeline, params \\ %{}) do
    # Simple changeset for form validation
    types = %{
      name: :string,
      description: :string,
      host_pattern: :string,
      priority: :integer,
      deadline_ms: :integer,
      body_max_bytes: :integer,
      over_limit: :string,
      failure_log_level: :string,
      access_groups: {:array, :string},
      access_proxy_users: {:array, :string},
      access_scopes: {:array, :string},
      enabled: :boolean,
      private: :boolean,
      conditions: :map
    }

    pipeline =
      pipeline
      |> Map.put(:deadline_ms, Map.get(pipeline, :deadline_ms) || @default_deadline_ms)
      |> Map.put(:body_max_bytes, Map.get(pipeline, :body_max_bytes))
      |> Map.put(:over_limit, Map.get(pipeline, :over_limit) || "refuse")
      |> Map.put(:failure_log_level, Map.get(pipeline, :failure_log_level) || "debug")
      |> Map.put(:access_groups, Map.get(pipeline, :access_groups) || [])
      |> Map.put(:access_proxy_users, Map.get(pipeline, :access_proxy_users) || [])
      |> Map.put(:access_scopes, Map.get(pipeline, :access_scopes) || [])

    {pipeline, types}
    |> Ecto.Changeset.cast(access_params(params, pipeline), Map.keys(types))
    |> Ecto.Changeset.validate_required([:name, :host_pattern, :priority])
    |> Ecto.Changeset.validate_change(:host_pattern, fn :host_pattern, pattern ->
      case HostPattern.validate_match_host(pattern) do
        :ok -> []
        {:error, reason} -> [host_pattern: HostPattern.match_host_message(pattern, reason)]
      end
    end)
    |> Ecto.Changeset.validate_number(:priority, greater_than: 0, less_than_or_equal_to: 1000)
    |> Ecto.Changeset.validate_number(:deadline_ms,
      greater_than: 0,
      less_than_or_equal_to: 600_000
    )
    |> Ecto.Changeset.validate_number(:body_max_bytes, greater_than_or_equal_to: 0)
    |> Ecto.Changeset.validate_inclusion(:over_limit, @over_limit_values)
    |> Ecto.Changeset.validate_inclusion(:failure_log_level, @failure_log_level_values)
    |> validate_bypass_limit()
    |> validate_access()
  end

  # The access block's fields as they post (`AccessFields`): the groups as
  # comma-separated text, the proxy users' ids after a blank, in the order
  # the pipeline has them.
  defp access_params(params, pipeline) do
    params
    |> then(fn params ->
      case Map.fetch(params, "access_groups") do
        {:ok, posted} -> Map.put(params, "access_groups", AccessFields.parse_groups(posted))
        :error -> params
      end
    end)
    |> then(fn params ->
      case Map.fetch(params, "access_scopes") do
        {:ok, posted} -> Map.put(params, "access_scopes", AccessFields.parse_scopes(posted))
        :error -> params
      end
    end)
    |> then(fn params ->
      case Map.fetch(params, "access_proxy_users") do
        {:ok, posted} ->
          Map.put(
            params,
            "access_proxy_users",
            AccessFields.parse_ids(posted, pipeline.access_proxy_users)
          )

        :error ->
          params
      end
    end)
  end

  @access_group ~r/^[a-z0-9][a-z0-9._-]{0,63}$/
  # RFC 6749 scope-token, as the resource constrains it.
  @access_scope ~r/^[\x21\x23-\x5B\x5D-\x7E]{1,128}$/

  # The resource's constraints on the block, checked here too so the fields
  # show them before Save.
  defp validate_access(changeset) do
    changeset
    |> Ecto.Changeset.validate_change(:access_groups, fn :access_groups, groups ->
      case Enum.reject(groups, &Regex.match?(@access_group, &1)) do
        [] ->
          []

        bad ->
          [
            access_groups:
              "#{Enum.map_join(bad, ", ", &inspect/1)}: a group name is lower-case letters, " <>
                "digits, '.', '_' and '-', starting with a letter or digit, up to 64 characters"
          ]
      end
    end)
    |> Ecto.Changeset.validate_length(:access_groups,
      max: 32,
      message: "at most %{count} groups"
    )
    |> Ecto.Changeset.validate_length(:access_proxy_users,
      max: 100,
      message: "at most %{count} proxy users"
    )
    |> Ecto.Changeset.validate_change(:access_scopes, fn :access_scopes, scopes ->
      case Enum.reject(scopes, &Regex.match?(@access_scope, &1)) do
        [] ->
          []

        bad ->
          [
            access_scopes:
              "#{Enum.map_join(bad, ", ", &inspect/1)}: a scope is 1 to 128 printable " <>
                "characters, with no space, quote or backslash"
          ]
      end
    end)
    |> Ecto.Changeset.validate_length(:access_scopes,
      max: 32,
      message: "at most %{count} scopes"
    )
  end

  # Bypass sends the held body on untouched, so it is held in memory: a
  # limit above the in-memory hold, or 0 (the instance's ceiling), must
  # refuse.
  defp validate_bypass_limit(changeset) do
    limit = Ecto.Changeset.get_field(changeset, :body_max_bytes)

    if Ecto.Changeset.get_field(changeset, :over_limit) == "bypass" and is_integer(limit) and
         (limit == 0 or limit > in_memory_hold_max_bytes()) do
      Ecto.Changeset.add_error(
        changeset,
        :over_limit,
        "must be refuse for a limit of 0 or above 16 MiB"
      )
    else
      changeset
    end
  end

  # The largest body limit that may bypass: past it a body is spooled while
  # the steps run, and only refuse is accepted (the resource's rule, checked
  # here too so the select shows it before Save). A call, not a module
  # attribute, so an edit to `Settings.Defaults` does not recompile this file.
  defp in_memory_hold_max_bytes, do: Defaults.in_memory_hold_max_bytes()

  defp prepare_params(params, tenant_id) do
    # The checkbox sends "on" when checked, nothing when unchecked (but the form ensures it's always present)
    enabled_value = Map.get(params, "enabled") in ["on", "true", true]

    params
    |> Map.put("tenant_id", tenant_id)
    |> Map.put("enabled", enabled_value)
    |> Map.put("private", Map.get(params, "private") in ["on", "true", true])
    |> Map.update("priority", 100, fn p ->
      case p do
        p when is_binary(p) -> String.to_integer(p)
        p when is_integer(p) -> p
        _ -> 100
      end
    end)
    |> Map.update("deadline_ms", @default_deadline_ms, &parse_deadline/1)
    |> Map.update("body_max_bytes", nil, &parse_body_limit/1)
    |> Map.update("conditions", %{}, &convert_map_to_list/1)
    |> Map.update("labels", %{}, &prepare_labels/1)
  end

  # The Deadline field as typed: a whole number, else as typed for the
  # resource to refuse by name; blank is the default.
  defp parse_deadline(value) when is_integer(value), do: value

  defp parse_deadline(value) when is_binary(value) do
    case String.trim(value) do
      "" ->
        @default_deadline_ms

      trimmed ->
        case Integer.parse(trimmed) do
          {ms, ""} -> ms
          _ -> value
        end
    end
  end

  defp parse_deadline(_value), do: @default_deadline_ms

  # The Body limit field as typed: a whole number, else as typed for the
  # resource to refuse by name; blank is no limit (nil, which unsets it).
  defp parse_body_limit(value) when is_integer(value), do: value

  defp parse_body_limit(value) when is_binary(value) do
    case String.trim(value) do
      "" ->
        nil

      trimmed ->
        case Integer.parse(trimmed) do
          {bytes, ""} -> bytes
          _ -> value
        end
    end
  end

  defp parse_body_limit(_value), do: nil

  defp prepare_labels(labels) when is_map(labels) do
    labels
    |> Enum.reject(fn {key, _value} -> is_nil(key) or key == "" end)
    |> Enum.map(fn {key, value} -> {to_string(key), to_string(value || "")} end)
    |> Map.new()
  end

  defp prepare_labels(_), do: %{}

  @doc """
  The match conditions as the resource stores them, a list: the condition
  editor's map by key as its values, a list as it is, JSON text decoded;
  anything else is none.
  """
  def convert_map_to_list(value) when is_map(value) do
    # Convert map to list of values for Ash
    Map.values(value)
  end

  def convert_map_to_list(value) when is_list(value), do: value

  def convert_map_to_list(value) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, parsed} when is_map(parsed) -> Map.values(parsed)
      {:ok, parsed} when is_list(parsed) -> parsed
      _ -> []
    end
  end

  def convert_map_to_list(_), do: []

  @doc """
  An error as the form shows it: each of an `Ash.Error.Invalid`'s errors as
  "Field: message", a string as it is, anything else inspected.
  """
  def format_error(%Ash.Error.Invalid{errors: errors}) do
    Enum.map_join(errors, ", ", fn
      %{field: field, message: message} when not is_nil(field) ->
        "#{Phoenix.Naming.humanize(to_string(field))}: #{message}"

      %{message: message} ->
        message

      error ->
        inspect(error)
    end)
  end

  def format_error(error) when is_binary(error), do: error
  def format_error(error), do: inspect(error)
end
