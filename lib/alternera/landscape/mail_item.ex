defmodule Alternera.Landscape.MailItem do
  @moduledoc """
  One thing a person is to be told by mail later, or was reminded of
  (`Landscape.PersonMail`).

    * A mail the person takes in the morning summary waits here, unsent
      (`sent_at` nil), until the summary goes at 07:00 on the next working
      day (`Workers.MorningMailWorker`); the summary marks it sent.
    * A reminder of what has waited three days is kept here as sent, so
      that the next one waits three days more.

  Read and written by the system alone: the person's settings are on
  `Landscape.Person`, and nobody else lists what a person is sent.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Landscape,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  @kinds [
    :waiting,
    :reminder,
    :conversation,
    :alert_decided,
    :alert_told,
    :alert_over,
    :request_done
  ]

  @doc "The kinds of mail a person can be sent, as `Landscape.PersonMail` names them."
  def kinds, do: @kinds

  postgres do
    table "person_mail_items"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete
      reference :person, on_delete: :delete
    end

    custom_indexes do
      index [:sent_at, :person_id]
      index [:person_id, :kind, :inserted_at]
    end
  end

  actions do
    defaults [:read, :destroy]

    create :create do
      primary? true
      accept [:person_id, :kind, :subject, :text, :link, :sent_at]
    end

    update :sent do
      description "The summary that held it went out."
      accept []
      change set_attribute(:sent_at, &DateTime.utc_now/0)
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end
  end

  # Global: the morning's run reads every tenant's items at once.
  multitenancy do
    strategy :attribute
    attribute :tenant_id
    global? true
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :kind, :atom do
      allow_nil? false
      public? true
      constraints one_of: @kinds
    end

    attribute :subject, :string do
      allow_nil? false
      public? true
      constraints max_length: 500
      description "One line: what it is, as the summary lists it."
    end

    attribute :text, :string do
      allow_nil? true
      public? true
      constraints max_length: 4000, trim?: false, allow_empty?: true
      description "A few lines under it, as the mail at once would have said them."
    end

    attribute :link, :string do
      allow_nil? true
      public? true
      constraints max_length: 2000
      description "Where to see it in Alternera, as a full address."
    end

    attribute :sent_at, :utc_datetime_usec do
      allow_nil? true
      public? true
    end

    create_timestamp :inserted_at
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      allow_nil? false
      public? true
    end

    belongs_to :person, Alternera.Landscape.Person do
      allow_nil? false
      public? true
    end
  end
end
