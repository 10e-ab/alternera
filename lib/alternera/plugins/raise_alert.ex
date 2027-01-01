defmodule Alternera.Plugins.RaiseAlert do
  @moduledoc """
  Raises an alert from a pipeline (plan 072 phase 6), where the pipeline
  knows something Alternera's own watching cannot:

      %{"title" => "Orders are not reaching the ERP",
        "summary" => "Order ${var.order_id} failed three times."}
      %{"title" => "Orders are not reaching the ERP", "action" => "end"}

  The alert is about the pipeline and the system the exchange calls (its
  upstream's host, as `Landscape.Matcher` gives it to a system, or the
  host itself when nobody has named it), with nothing to fill in.
  `also_about` adds systems by key and `leave_out` leaves out systems by
  key or hosts, both comma separated. `title` is a plain template: the
  alert's sentence, and what makes it the same alert (`key`, unless one is
  given): raising it while the pipeline's alert with that key is open adds
  an event instead of a second alert (`Alerts.Book.raise_alert/4`).
  `summary` is a plain template too. `action` `end` closes the open alert
  with that title, which is how a pipeline's alert "closes by itself": a
  later run that succeeds ends it. `closes_when` says so in words on the
  alert. `kept` and `lost`, plain templates, say what the pipeline holds
  back to send again and what is gone ("23 orders", "Nothing"); they go
  into the alert's `data` and show under In short on its page. Raising it
  again replaces them, and an `end` step that sets them updates them as
  it closes the alert ("0 orders").

  It writes nothing and never fails the exchange: an alert that cannot be
  raised is logged and the step passes. While the database is offline
  (`Proxy.DatabaseHealth`) none can be, and the step does not wait to find
  out: the log and the step's summary say so. A dry run, a preview and a
  pipeline test raise nothing (`previews: :skip`), and a draft's run (a
  token's call, a send from the app) neither raises nor ends one, in the
  pipelines it calls or is wrapped by too: the step's summary says so.
  """

  use Alternera.Plugin,
    id: "raise_alert",
    docs: "raise_alert/docs/user.md",
    name: "Raise an alert",
    description:
      "Raises an alert about the pipeline and the system it calls, in a sentence, or ends the open one with the same sentence; the people with a part in them are told.",
    previews: :skip,
    any_phase: true,
    exchange: true,
    settings: :cast

  require Logger

  alias Alternera.Alerts.{About, Book}
  alias Alternera.CallCounts
  alias Alternera.Landscape.Systems
  alias Alternera.Pipelines.OutboundCall
  alias Alternera.Plugin.Inputs
  alias Alternera.Proxy.DatabaseHealth
  alias Alternera.Proxy.DatabaseHealth.Waiting
  alias Alternera.Proxy.Simulated
  alias Alternera.SystemActor
  alias Alternera.TenantFeatures

  @target %{in: :upstream, name: "url"}
  @draft "nothing raised or ended: a draft ran"
  @offline "nothing raised or ended: the database is offline"

  @impl true
  def settings_opts(%{values: values}) do
    # An empty title is accepted: a Configuration step may fill it, and
    # the runner runs no step that lacks a required field.
    if values["action"] in [nil, "raise", "end"],
      do: {:ok, opts(values)},
      else: {:error, ["action must be raise or end"]}
  end

  defp opts(values) do
    %{
      also_about: list(values["also_about"]),
      leave_out: list(values["leave_out"]),
      action: values["action"] || "raise",
      key: values["key"],
      closes_when: values["closes_when"],
      summary?: is_binary(values["summary"]),
      kept?: is_binary(values["kept"]),
      lost?: is_binary(values["lost"])
    }
  end

  @doc """
  The systems each of `steps`' Raise an alert steps names as text, read as
  the step reads them: `%{also_about: [key], leave_out: [key or name]}` per
  step. `steps` is a pipeline's steps at any depth, flattened. A rename
  does not change these names (`Plugins.RaiseAlert.NameUses`).
  """
  @spec named_systems([map()]) :: [%{also_about: [String.t()], leave_out: [String.t()]}]
  def named_systems(steps) do
    for %{"plugin" => "raise_alert", "settings" => %{} = settings} <- steps do
      %{also_about: list(settings["also_about"]), leave_out: list(settings["leave_out"])}
    end
  end

  defp list(text) when is_binary(text),
    do:
      text
      |> String.split(",", trim: true)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

  defp list(_value), do: []

  # It reads where the exchange goes, to know which system it calls.
  @impl true
  def signature(_settings, derived),
    do: %{derived | reads: derived.reads ++ [%{location: @target, at: []}]}

  # A tenant that does not use Alerts gets none, and the step passes. A
  # draft's run is somebody trying it: nobody is told, and the live
  # pipeline's open alert stays open.
  @impl true
  def call(inputs, opts, context) do
    cond do
      TenantFeatures.off?(context[:tenant_id], :alerts) -> {:ok, []}
      # Nor does a simulated exchange: nothing is wrong with the system.
      simulated?(context) -> {:ok, []}
      OutboundCall.draft_run?(context) -> {:ok, [], %{reason: @draft}}
      DatabaseHealth.offline?() -> database_offline(opts, context)
      true -> act_or_leave(inputs, opts, context)
    end
  end

  # In the seconds before the database is known to be offline.
  defp act_or_leave(inputs, opts, context) do
    case Waiting.ask_patiently(fn -> act_on(inputs, opts, context) end) do
      {:answer, answer} -> answer
      {:failed, reason} -> database_offline(opts, context, ": " <> reason)
    end
  end

  defp database_offline(opts, context, why \\ "") do
    Logger.error(
      "Raise an alert: the database is offline, so pipeline #{context[:pipeline_name]} could not " <>
        "#{if opts.action == "end", do: "end", else: "raise"} its alert#{why}"
    )

    {:ok, [], %{reason: @offline}}
  end

  defp simulated?(%{exchange_request: %{auth_info: auth_info}}),
    do: Simulated.of(auth_info) != nil

  defp simulated?(_context), do: false

  defp act_on(inputs, opts, context) do
    title = Inputs.resolve(inputs, ["title"])
    summary = if opts.summary?, do: Inputs.resolve(inputs, ["summary"])

    figures =
      [{"kept", opts.kept?}, {"lost", opts.lost?}]
      |> Enum.filter(&elem(&1, 1))
      |> Map.new(fn {key, _set} -> {key, inputs |> Inputs.resolve([key]) |> to_string()} end)
      |> Map.reject(fn {_key, value} -> String.trim(value) == "" end)

    tenant_id = context[:tenant_id]

    target =
      case Inputs.read(inputs, @target) do
        {:ok, url} when is_binary(url) -> url
        _missing -> nil
      end

    with true <- is_binary(tenant_id) || {:error, "no tenant"},
         [_ | _] = about <- about(tenant_id, context, target, opts) do
      act(
        opts.action,
        tenant_id,
        about,
        context,
        %{
          "title" => title,
          "summary" => summary,
          "key" => opts.key || title,
          "closes_when" => opts.closes_when,
          "raised_by_kind" => :pipeline,
          "raised_by" => context[:pipeline_name] || "a pipeline"
        }
        # An alert's data is never nil: without figures it is left alone.
        |> then(&if(figures == %{}, do: &1, else: Map.put(&1, "data", figures)))
      )
    else
      [] ->
        Logger.error(
          "Raise an alert: the alert \"#{title}\" is about nothing: no pipeline and no system"
        )

      error ->
        Logger.error("Raise an alert: #{inspect(error)}")
    end

    {:ok, []}
  end

  @doc """
  What the alert is about: the pipeline first, then the system the
  exchange calls (or its host, when nobody has named it), then the
  systems `also_about` names, less what `leave_out` names.
  """
  def about(tenant_id, context, target, opts) do
    actor = SystemActor.new()

    pipeline =
      if is_binary(context[:pipeline_id]),
        do: [About.pipeline(context[:pipeline_id], context[:pipeline_name] || "a pipeline")],
        else: []

    added =
      Enum.flat_map(opts.also_about, fn key ->
        case Systems.get(tenant_id, actor, key) do
          {:ok, %{} = system} ->
            [Map.put(About.system(system), "key", system.key)]

          other ->
            Logger.error(
              "Raise an alert: system #{inspect(key)} in also_about not found: #{inspect(other)}"
            )

            []
        end
      end)

    leave_out = MapSet.new(opts.leave_out)

    (pipeline ++ called(tenant_id, target) ++ added)
    |> Enum.reject(
      &(&1["kind"] in ["system", "host"] and
          (MapSet.member?(leave_out, &1["key"] || "") or MapSet.member?(leave_out, &1["name"]) or
             MapSet.member?(leave_out, &1["ref"])))
    )
    |> Enum.map(&Map.delete(&1, "key"))
    |> About.distinct()
  end

  # The system the exchange calls, by its upstream's host.
  defp called(_tenant_id, nil), do: []

  defp called(tenant_id, target) do
    {host, port} = CallCounts.host_port(target)

    case {host, CallCounts.live(tenant_id)} do
      {nil, _live} ->
        []

      {host, %{index: index}} ->
        case CallCounts.system_for(index, host, port) do
          nil -> [About.host(host)]
          id -> system_thing(tenant_id, id, host)
        end

      {host, nil} ->
        [About.host(host)]
    end
  end

  defp system_thing(tenant_id, id, host) do
    case Systems.get(tenant_id, SystemActor.new(), id) do
      {:ok, %{} = system} -> [Map.put(About.system(system), "key", system.key)]
      _other -> [About.host(host)]
    end
  end

  defp act("end", tenant_id, about, context, attrs) do
    how = "Closed by its pipeline #{context[:pipeline_name] || ""}" |> String.trim()

    with {:ok, %{} = alert} <- Book.end_by_key(tenant_id, about, attrs["key"], how),
         %{} = figures <- attrs["data"],
         {:ok, _} <- Book.seen(alert, %{"data" => Map.merge(alert.data || %{}, figures)}) do
      :ok
    else
      {:error, error} -> Logger.error("Raise an alert: ending failed: #{inspect(error)}")
      _nothing_open_or_no_figures -> :ok
    end
  end

  defp act(_raise, tenant_id, about, _context, attrs) do
    case Book.raise_alert(tenant_id, about, SystemActor.new(), attrs) do
      {:ok, _alert, _how} -> :ok
      {:error, error} -> Logger.error("Raise an alert: raising failed: #{inspect(error)}")
    end
  end

  @impl true
  def settings_schema do
    [
      %{
        key: "also_about",
        type: :string,
        required: false,
        trim: true,
        max_length: 500,
        description:
          "Systems the alert is also about, by key, comma separated. It is always about the pipeline and the system the exchange calls."
      },
      %{
        key: "leave_out",
        type: :string,
        required: false,
        trim: true,
        max_length: 500,
        description:
          "Systems (by key) or hosts the alert is not about, comma separated: for a system the exchange calls that is not the trouble."
      },
      %{
        key: "title",
        type: :string,
        role: :template,
        secrecy: :plain,
        template_label: "sentence",
        required: true,
        max_length: 300,
        description:
          "What is happening, in a sentence (a template; never a secret). The same sentence from the same pipeline is the same alert."
      },
      %{
        key: "summary",
        type: :string,
        role: :template,
        secrecy: :plain,
        template_label: "summary",
        required: false,
        max_length: 2000,
        description:
          "The detail: what is affected, the error, the order (a template; never a secret)."
      },
      %{
        key: "kept",
        type: :string,
        role: :template,
        secrecy: :plain,
        template_label: "kept",
        required: false,
        max_length: 200,
        description:
          "What the pipeline holds back to send again, shown on the alert as Kept (\"${var.kept} orders\"; a template; never a secret)."
      },
      %{
        key: "lost",
        type: :string,
        role: :template,
        secrecy: :plain,
        template_label: "lost",
        required: false,
        max_length: 200,
        description:
          "What is gone for good, shown on the alert as Lost (\"Nothing\"; a template; never a secret)."
      },
      %{
        key: "action",
        type: :enum,
        required: false,
        values: ["raise", "end"],
        description:
          "`raise` (the default) raises the alert; `end` closes the open one with the same sentence."
      },
      %{
        key: "key",
        type: :string,
        required: false,
        trim: true,
        max_length: 200,
        description: "What makes it the same alert, when it is not the sentence."
      },
      %{
        key: "closes_when",
        type: :string,
        required: false,
        max_length: 300,
        description:
          "When it is over, in words, shown on the alert (\"Closes when an order goes through\")."
      }
    ]
  end

  @impl true
  def describe(%{"action" => "end", "title" => title}) when is_binary(title),
    do: "Ends the alert \"#{title}\""

  def describe(%{"title" => title}) when is_binary(title), do: "Raises the alert \"#{title}\""
  def describe(_settings), do: "Raises an alert"
end
