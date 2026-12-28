defmodule Alternera.Alerts do
  @moduledoc """
  Alerts (plan 072 phase 6): what has gone wrong or is about to, on which
  system, who has it, and how it ended.

    * `Alert` belongs to a system. It is raised by Alternera's own watching
      (`Alerts.Watcher`, the same rules for every system), by a pipeline's
      step "Raise an alert" (`Plugins.RaiseAlert`), or by a person or the
      assistant. There are no severity levels. It is open, quiet for a
      while, or over; a watched alert ends by itself when its condition
      ends, a pipeline's when the step says so, any by hand.
    * `AlertEvent` is its timeline: raised, raised again, told, taken,
      quiet, a note, over.
    * `WatchRule` keeps a tenant's numbers, who is told and how urgent for
      a watched rule (`Alerts.Rules`); `WatchRuleSystem` a system that
      differs; `OwnRule` a tenant's own rule on the calls to a system.
    * `DraftRule` is a change to an own rule kept with a request's draft of
      its pipeline until it goes live (`Alerts.DraftRules`).
    * `CallMinute` is the history of the live call counts
      (`Alternera.CallCounts`, written by `Alerts.Live`).

  `Alerts.Book` holds the operations the pages, the MCP tools, the step
  and the watcher share. Who is told follows from people's parts in the
  system (`Landscape.People`): they are recorded on the alert; sending
  mail waits for plan 072 phase 8.
  """

  use Boundary,
    top_level?: true,
    deps: [Alternera, Alternera.Landscape, Alternera.Pipelines],
    exports: :all

  use Ash.Domain,
    otp_app: :alternera,
    extensions: [AshJsonApi.Domain]

  resources do
    resource Alternera.Alerts.Alert
    resource Alternera.Alerts.AlertEvent
    resource Alternera.Alerts.WatchRule
    resource Alternera.Alerts.WatchRuleSystem
    resource Alternera.Alerts.OwnRule
    resource Alternera.Alerts.DraftRule
    resource Alternera.Alerts.CallMinute
    resource Alternera.Alerts.Entry
  end
end
