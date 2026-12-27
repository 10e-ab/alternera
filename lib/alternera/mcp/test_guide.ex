defmodule Alternera.Mcp.TestGuide do
  @moduledoc """
  The part of `join_editing_session`'s description about tests: the test
  document an agent reads and the operations it may send
  (`Alternera.Testing.TestDocument`). The loop itself is the
  pipelines' (`PipelineGuide.editing/0`).

  `brief/0` is what `get_test_guide` returns: how to write a mock or a spy
  (the condition rows, a mock's answer and its `response_script`, a spy's
  assertions), written for a model to copy from as the Script brief is for
  a pipeline step. The text is `docs/test_brief.md`; its examples are run
  by `test/unit/mcp/test_brief_test.exs`, so they do what it says.
  """

  alias Alternera.Testing.TestDocument

  @brief_path Path.join(__DIR__, "docs/test_brief.md")
  @external_resource @brief_path
  @brief File.read!(@brief_path)

  @doc "How to write a mock or a spy, as markdown."
  @spec brief() :: String.t()
  def brief, do: @brief

  @doc "Working together on a test: the document and its operations."
  @spec editing() :: String.t()
  def editing do
    """
    #### Tests (kind "test")
    A test open in the editor works the same way; pass kind "test" to every editing
    tool and the test's id as document_id. update_test is refused with
    editing_session_open while people have the test open (force: true
    writes over their unsaved edits). The document holds the test's fields, "conditions"
    (a list, each with an "_eid"), "response_headers" (rows with "id",
    "name", "value", "enabled"; only enabled rows with a name are saved),
    "request_headers" and "query_params" (name => value) and "labels".
    Binary bodies are base64; a body over 64 KiB shows as
    {"truncated": true, "size": n} in results and stays as it is unless
    you set it.
    - set_field: field (#{Enum.join(TestDocument.fields(), ", ")}), value
    - add_condition: condition, index (optional); remove_condition: id;
      set_condition: id, field, value; replace_condition: id, condition
    - add_header: row ({"name", "value", "enabled"}), index (optional);
      remove_header: id; set_header: id, field (name, value or enabled), value
    - set_entry: list (#{Enum.join(TestDocument.entry_lists(), " or ")}), name, value;
      remove_entry: list, name; rename_entry: list, from, to
    - set_label: key, value; remove_label: key

    Example: answer 404 with a JSON body and a header:
    [{"type": "set_field", "field": "status_code", "value": 404},
     {"type": "set_field", "field": "response_text_body", "value": "{\\"error\\": \\"gone\\"}"},
     {"type": "add_header", "row": {"name": "content-type", "value": "application/json"}}]
    """
  end
end
