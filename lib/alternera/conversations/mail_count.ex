defmodule Alternera.Conversations.MailCount do
  @moduledoc """
  One mail that counts against an hourly limit (`Conversations.MailLimits`):
  which limit and whose, hashed into `key`, and when.

  It names no message, request, system or tenant, so nothing a member can
  delete takes a count with it, and it holds no address to read. Kept an
  hour; `MailLimits.prune/0` deletes the older ones. Read and written by the
  system alone.
  """

  use Ash.Resource,
    otp_app: :alternera,
    domain: Alternera.Conversations,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "conversation_mail_counts"
    repo Alternera.Repo

    custom_indexes do
      index [:key, :inserted_at]
      index [:inserted_at]
    end
  end

  actions do
    defaults [:read, :destroy]

    create :count do
      primary? true
      accept [:key]
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end
  end

  attributes do
    uuid_v7_primary_key :id

    attribute :key, :string do
      allow_nil? false
      public? true
      constraints max_length: 64
    end

    create_timestamp :inserted_at
  end
end
