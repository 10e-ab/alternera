defmodule Alternera.Conversations do
  @moduledoc """
  The conversation and the documents of a request, a system and a person
  (plan 072 phase 4): what was said about them and what was handed over, each
  saying where it came from.

    * `Message`: a note, a question, a mail or chat someone pasted, or the
      assistant's own word, on exactly one of a request, a system or a
      person. The assistant may attach suggestions to a message on a
      request (an answer it would change); a person applies or dismisses
      each, and an applied one is kept as the answer's source
      (`Intake.answer_sources`).
    * `Document`: a file uploaded (its bytes kept here), a page written in
      place, or a document generated from a request (its brief), on one of
      the same three.

  What is on a request also shows on every system the request names, and a
  message a person wrote shows on that person's page. `Conversations.Threads`
  holds the operations the pages, the MCP tools and the import share, run
  as the acting user under the resources' policies.

  Free in every installation. The people in a conversation are told by mail
  (`Conversations.Mail`) where mail to people is licensed, within hourly
  limits (`Conversations.MailLimits`).
  """

  use Boundary,
    top_level?: true,
    deps: [Alternera, Alternera.{Intakes, Landscape}],
    exports: :all

  use Ash.Domain,
    otp_app: :alternera,
    extensions: [AshJsonApi.Domain]

  resources do
    resource Alternera.Conversations.Message
    resource Alternera.Conversations.Document
    resource Alternera.Conversations.SeenAddress
    resource Alternera.Conversations.MailCount
  end
end
