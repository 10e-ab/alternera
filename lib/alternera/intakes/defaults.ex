defmodule Alternera.Intakes.Defaults do
  @moduledoc """
  The intake types the product ships (spec 071, FR-006): a new integration,
  a new API consumer and a change to an existing flow. No type for product
  configuration requests ships; an admin builds one when the need is known.

  The definitions live here, in code. A tenant gets its own copy of each
  the first time its intake types are listed (`Intakes.Types.ensure_defaults/1`),
  marked with `default_key`, and from then on edits apply to that copy
  only. A copy the tenant archived or renamed is still its copy: the
  shipped one does not come back.

  The fields of "New integration" follow what integration intake forms ask
  in practice: requester's side, business purpose and what should happen
  (the lines Hand over checks the result against), the providing and
  consuming systems, direction and initiating side, trigger, frequency and
  volume, data objects and their classification, format and protocol,
  authentication, environments, error handling, desired date, priority and
  dependencies.

  Each field's section is the tab of the request's page it is on
  (`Intakes.Form.sections/0`): who asks, why, what and by when on The
  request; the systems, flows, APIs and volumes on Systems and data; how
  it connects, where it runs and what it breaks on Technical details.
  """

  @environments ["Test", "Acceptance", "Production"]
  @priorities ["Low", "Medium", "High", "Critical"]

  @doc "The shipped types: `%{default_key:, key:, name:, description:, fields:}`."
  @spec all() :: [map()]
  def all, do: [new_integration(), new_api_consumer(), flow_change()]

  @doc "The shipped type with this `default_key`, or nil."
  @spec get(String.t()) :: map() | nil
  def get(default_key), do: Enum.find(all(), &(&1.default_key == default_key))

  defp new_integration do
    %{
      default_key: "new_integration",
      key: "new-integration",
      name: "New integration",
      description: "Connect two systems: what data moves, between which systems, when and how.",
      fields: [
        f("requesting_team", "Requesting team", "short_text", "The request",
          help: "The team or department that needs the integration."
        ),
        f("sponsor", "Sponsor", "short_text", "The request",
          help: "Who owns the need on the business side and decides on scope."
        ),
        f("business_purpose", "Business purpose", "long_text", "The request",
          required: true,
          help: "What the business gains, and what happens today without it."
        ),
        f("what_should_happen", "What should happen", "long_text", "The request",
          help:
            "Step by step, one line each: what happens when it works and when something fails. Hand over checks the result against each line."
        ),
        f("desired_date", "Desired date", "date", "The request"),
        f("priority", "Priority", "single_choice", "The request",
          required: true,
          options: @priorities
        ),
        f("dependencies", "Dependencies", "long_text", "The request",
          help: "Other projects, contracts or changes this waits for."
        ),
        f("providing_system", "Providing system", "system", "Systems and data",
          help:
            "The system the data comes from, when it is in the registry; name it under Business purpose otherwise."
        ),
        f("consuming_system", "Consuming system", "system", "Systems and data",
          help:
            "The system the data goes to, when it is in the registry; name it under Business purpose otherwise."
        ),
        f("direction", "Direction", "single_choice", "Systems and data",
          required: true,
          options: ["One way", "Both ways"]
        ),
        f("initiating_side", "Initiating side", "single_choice", "Systems and data",
          options: ["The providing system sends", "The consuming system fetches", "Not decided"]
        ),
        f("trigger", "Trigger", "single_choice", "Systems and data",
          required: true,
          options: ["Request", "Event", "Schedule", "Manual"],
          help:
            "What starts a transfer: a request to an API (the usual case), an event, a schedule or a person."
        ),
        f("schedule", "Schedule", "short_text", "Systems and data",
          required: true,
          help: "When it runs, for example every night at 02:00.",
          show_when: %{"field" => "trigger", "values" => ["Schedule"]}
        ),
        f("frequency_volume", "Frequency and volume", "short_text", "Systems and data",
          required: true,
          help: "How often and how much, for example 500 orders a day, peaks of 50 a minute."
        ),
        f("data_objects", "Data objects", "long_text", "Systems and data",
          required: true,
          help: "The records that move (orders, customers, invoices) and the fields that matter."
        ),
        f("data_classification", "Data classification", "single_choice", "Systems and data",
          required: true,
          options: [
            "Public",
            "Internal",
            "Confidential",
            "Personal data",
            "Sensitive personal data"
          ]
        ),
        f("format_protocol", "Format and protocol", "short_text", "Technical details",
          help: "For example JSON over HTTPS, XML over SFTP, a message queue."
        ),
        f("authentication", "Authentication", "short_text", "Technical details",
          help: "How each side proves who it is, when known."
        ),
        f("environments", "Environments", "multiple_choice", "Technical details",
          required: true,
          options: @environments
        ),
        f("error_handling", "Error handling", "long_text", "Technical details",
          help: "What should happen when a transfer fails: retry, alert whom, stop or skip."
        )
      ]
    }
  end

  defp new_api_consumer do
    %{
      default_key: "new_api_consumer",
      key: "new-api-consumer",
      name: "New API consumer",
      description: "Give a partner or an application access to one of the tenant's APIs.",
      fields: [
        f("consumer_name", "Consumer", "short_text", "The request",
          required: true,
          help: "The partner or application that will call the API."
        ),
        f("consumer_system", "Consumer's system", "system", "Systems and data",
          help: "The consumer's system, when it is in the registry."
        ),
        f("technical_contact", "Technical contact", "short_text", "The request",
          help: "Who to talk to on the consumer's side."
        ),
        f("business_purpose", "Business purpose", "long_text", "The request", required: true),
        f("what_should_happen", "What should happen", "long_text", "The request",
          help:
            "Step by step, one line each: what happens when it works and when something fails. Hand over checks the result against each line."
        ),
        f("api_definition", "API", "api_definition", "Systems and data",
          required: true,
          help: "The API the consumer needs."
        ),
        f("operations", "Operations needed", "long_text", "The request",
          help: "The operations or paths the consumer calls; all when blank."
        ),
        f("expected_volume", "Expected volume", "short_text", "Systems and data",
          help: "Calls per day and at peak."
        ),
        f("authentication", "Authentication", "single_choice", "Technical details",
          required: true,
          options: [
            "API key",
            "OAuth client credentials",
            "Client certificate",
            "JWT",
            "Not decided"
          ]
        ),
        f("environments", "Environments", "multiple_choice", "Technical details",
          required: true,
          options: @environments
        ),
        f("desired_date", "Desired date", "date", "The request"),
        f("priority", "Priority", "single_choice", "The request",
          required: true,
          options: @priorities
        )
      ]
    }
  end

  defp flow_change do
    %{
      default_key: "flow_change",
      key: "flow-change",
      name: "Change to an existing flow",
      description:
        "Change what an existing pipeline does: a new field, a new rule, a new target.",
      fields: [
        f("pipeline", "Flow to change", "pipeline", "Systems and data",
          required: true,
          help: "The pipeline the change is about."
        ),
        f("change_description", "What should change", "long_text", "The request", required: true),
        f("reason", "Why", "long_text", "The request", required: true),
        f("what_should_happen", "What should happen", "long_text", "The request",
          help:
            "Step by step, one line each: what happens when it works and when something fails. Hand over checks the result against each line."
        ),
        f("affected_system", "Affected system", "system", "Systems and data",
          help: "The system most affected, when one is."
        ),
        f("breaking", "Breaks current consumers", "yes_no", "Technical details",
          required: true,
          help: "Whether someone calling the flow today must change too."
        ),
        f("breaking_details", "Who must change, and how", "long_text", "Technical details",
          required: true,
          show_when: %{"field" => "breaking", "values" => ["true"]}
        ),
        f("environments", "Environments", "multiple_choice", "Technical details",
          required: true,
          options: @environments
        ),
        f("desired_date", "Desired date", "date", "The request"),
        f("priority", "Priority", "single_choice", "The request",
          required: true,
          options: @priorities
        )
      ]
    }
  end

  defp f(key, label, type, section, opts \\ []) do
    %{
      "key" => key,
      "label" => label,
      "type" => type,
      "section" => section,
      "help" => Keyword.get(opts, :help, ""),
      "required" => Keyword.get(opts, :required, false)
    }
    |> maybe_put("options", opts[:options])
    |> maybe_put("show_when", opts[:show_when])
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)
end
