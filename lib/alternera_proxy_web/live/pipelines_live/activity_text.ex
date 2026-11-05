defmodule AlterneraProxyWeb.PipelinesLive.ActivityText do
  @moduledoc """
  One line of the pipeline editor's Activity panel, from an entry of the
  editing session's log (`Editing.Session`): who did what, and where.

  An entry carries what and where, never a value (settings can hold
  secrets), so neither does the line.
  """

  # Each type's line from who (`by`), where (`target`, `to` = " to
  # <target>" when there is one) and the field's name.
  @lines %{
    "insert_node" => "{by} added a step{to}",
    "remove_node" => "{by} removed {target}",
    "move_node" => "{by} moved {target}",
    "set_node" => "{by} changed the {field} of {target}",
    "set_settings" => "{by} changed the settings of {target}",
    "drop_steps" => "{by} removed the steps of {target}",
    "add_branch" => "{by} added a branch to {target}",
    "remove_branch" => "{by} removed a branch of {target}",
    "set_branch" => "{by} changed a branch of {target}",
    "move_branch" => "{by} moved a branch of {target}",
    "add_otherwise" => "{by} added an otherwise to {target}",
    "remove_otherwise" => "{by} removed the otherwise of {target}",
    "add_catch" => "{by} added a catch to {target}",
    "remove_catch" => "{by} removed a catch of {target}",
    "set_catch" => "{by} changed a catch of {target}",
    "set_cache" => "{by} changed the {field} of {target}",
    "set_guard" => "{by} changed the {field} of {target}",
    "add_condition" => "{by} added a condition{to}",
    "remove_condition" => "{by} removed a condition",
    "set_condition" => "{by} changed a condition",
    "replace_condition" => "{by} changed a condition",
    "set_meta" => "{by} set {raw_field}",
    "set_label" => "{by} set the label {target}",
    "remove_label" => "{by} removed the label {target}",
    "set_parameters" => "{by} changed the parameters",
    # A rename saved in another pipeline and carried into this draft
    # (`Editing.RenameApply`): `target` that pipeline's name.
    "rename_input" => "{by} renamed the input {name} to {new_name}, a parameter of {target}",
    "rename_inner" =>
      "{by} renamed the inner parameter {name} to {new_name}, a parameter of {target}",
    "rename_context" => "{by} renamed the context {name} to {new_name}, declared by {target}",
    "rename_store" => "{by} renamed the store {name} to {new_name}, as {target} did",
    "rename" => "{by} renamed {name} to {new_name} in {target}",
    "set_linked_exchange" => "{by} changed the connected exchange",
    "save" => "Saved by {by}",
    "take theirs" => "Taken from the stored pipeline by {by}",
    "discard" => "Unsaved changes discarded by {by}",
    "diverged" => "Saved outside this session by {by}",
    "resynced" => "Re-synced with another instance",
    "followed the stored pipeline" => "Followed the stored pipeline",
    "followed the stored test" => "Followed the stored test",
    # A test's (`Testing.TestDocument`).
    "set_field" => "{by} set {raw_field}",
    "add_header" => "{by} added a response header",
    "remove_header" => "{by} removed a response header",
    "set_header" => "{by} changed a response header",
    "set_entry" => "{by} set the {list} {name}",
    "remove_entry" => "{by} removed the {list} {name}",
    "rename_entry" => "{by} renamed the {list} {name} to {new_name}"
  }

  @doc "The line for a log entry."
  @spec describe(map()) :: String.t()
  def describe(entry) do
    parts = %{
      "by" => entry["by"] || "Someone",
      "target" => to_string(entry["target"]),
      "to" => to(entry["target"]),
      "field" => field_name(entry["field"]),
      "raw_field" => to_string(entry["field"]),
      "name" => to_string(entry["name"]),
      "new_name" => to_string(entry["to"]),
      "list" => list_name(entry["target"])
    }

    line = Map.get(@lines, entry["type"], "{by} changed the pipeline")
    Enum.reduce(parts, line, fn {name, text}, line -> String.replace(line, "{#{name}}", text) end)
  end

  @doc """
  The log with back-to-back repeats merged: entries by the same person,
  of the same type, on the same target and field, become one, the latest,
  with `count`. Oldest first, as the log.
  """
  @spec condense([map()]) :: [%{entry: map(), count: pos_integer()}]
  def condense(entries) do
    entries
    |> Enum.chunk_while(
      nil,
      fn entry, acc ->
        case acc do
          %{entry: last, count: count} = group when last != nil ->
            if same?(last, entry),
              do: {:cont, %{group | entry: entry, count: count + 1}},
              else: {:cont, group, %{entry: entry, count: 1}}

          nil ->
            {:cont, %{entry: entry, count: 1}}
        end
      end,
      fn
        nil -> {:cont, nil}
        group -> {:cont, group, nil}
      end
    )
  end

  defp same?(a, b) do
    a["type"] not in ["save", "take theirs", "discard", "diverged", "resynced"] and
      Map.take(a, ["by", "type", "target", "field"]) ==
        Map.take(b, ["by", "type", "target", "field"])
  end

  defp to(nil), do: ""
  defp to(target), do: " to #{target}"

  defp list_name("request_headers"), do: "request header"
  defp list_name("query_params"), do: "query parameter"
  defp list_name(list), do: to_string(list)

  defp field_name("step_id"), do: "id"
  defp field_name("timeout_ms"), do: "timeout"
  defp field_name("on_error"), do: "error handling"
  defp field_name("skip_lookup_when"), do: "skip-lookup conditions"
  defp field_name("store_when"), do: "keep conditions"
  defp field_name("wait_ms"), do: "wait"
  defp field_name("response"), do: "response rules"
  defp field_name("per_ms"), do: "period"
  defp field_name("max_concurrent"), do: "concurrency"
  defp field_name("max_wait_ms"), do: "maximum wait"
  defp field_name("open_ms"), do: "open time"
  defp field_name("trial_calls"), do: "trial calls"
  defp field_name("on"), do: "failure outcomes"
  defp field_name(field), do: to_string(field)
end
