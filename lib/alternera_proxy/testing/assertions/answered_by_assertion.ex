defmodule AlterneraProxy.Testing.Assertions.AnsweredByAssertion do
  @moduledoc """
  Asserts which pipeline gave a pipeline test's answer (spec 067): the
  pipeline that answered itself (`"kind" => "answer"`), or the innermost
  one that forwarded the request upstream (`"kind" => "forward"`). The run
  puts it on the response as `:answered_by`.

      %{"type" => "answered_by", "operator" => "equals",
        "pipeline_id" => "…", "kind" => "forward"}
  """

  @behaviour AlterneraProxy.Testing.Assertions.Assertion

  @impl true
  def evaluate(config, _request, response) do
    expected_id = Map.get(config, "pipeline_id")
    expected_kind = Map.get(config, "kind")

    case Map.get(response || %{}, :answered_by) do
      %{pipeline_id: id, kind: kind} = by ->
        if to_string(id) == to_string(expected_id) and to_string(kind) == to_string(expected_kind),
          do: {:ok, %{actual: shown(by)}},
          else:
            {:error,
             "#{shown(by)}, expected #{expected_kind} by #{Map.get(config, "pipeline_name") || expected_id}"}

      _none ->
        {:error,
         "no pipeline answered or forwarded the request, expected #{expected_kind} by #{Map.get(config, "pipeline_name") || expected_id}"}
    end
  end

  defp shown(%{kind: kind} = by),
    do: "#{kind} by #{Map.get(by, :pipeline_name) || Map.get(by, :pipeline_id)}"

  @impl true
  def validate_config(%{"pipeline_id" => id, "kind" => kind})
      when is_binary(id) and kind in ["answer", "forward"],
      do: :ok

  def validate_config(_config),
    do: {:error, "pipeline_id and kind (answer or forward) are required"}

  @impl true
  def supported_operators, do: ["equals"]

  @impl true
  def type_label, do: "Answered by"

  @impl true
  def type_description, do: "Validates which pipeline answered or forwarded the request"
end
