defmodule Alternera.Work do
  @moduledoc """
  The work that follows a request (plan 072 phase 5): one task list for
  people and for the assistant, and the time each task took.

    * `Task`: something to do, coming from a request, a system or nothing,
      given to a user, to someone in People (who has no login), or to the
      assistant. A task for the assistant starts from its request: the
      assistant's conversation is kept on the task, and the time it worked
      is read from that conversation.
    * `TimeEntry`: time a person recorded on a task when finishing it.
    * `TaskEntry`: a comment on a task, or something that happened to it.

  `Work.Tasks` holds the operations the Work page, the request page, the
  MCP tools and the import share. Free in every installation.
  """

  use Boundary,
    top_level?: true,
    deps: [Alternera, Alternera.{Alerts, Conversations, Intakes, Landscape, Pipelines}],
    exports: :all

  use Ash.Domain,
    otp_app: :alternera,
    extensions: [AshJsonApi.Domain]

  resources do
    resource Alternera.Work.Task
    resource Alternera.Work.TimeEntry
    resource Alternera.Work.TaskEntry
    resource Alternera.Work.PipelineChange
  end
end
