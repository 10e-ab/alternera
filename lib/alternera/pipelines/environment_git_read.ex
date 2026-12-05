defmodule Alternera.Pipelines.EnvironmentGitRead do
  @moduledoc """
  What this installation last read from the git branch of one of its own
  environments (`Pipelines.EnvironmentGitPoll`): one row per environment
  that runs here, takes releases and has a branch, written by the poll
  alone (in SQL) and read by the Releases tab
  (`EnvironmentReleases.overview/1`).

  `commit` is the commit of `branch` the row speaks of (a row of another
  branch than the environment's now is shown nowhere and settles
  nothing) and `state` what came of it:

    * `:imported` — its release landed as ready (`release_id`), and was
      made live when the environment activates on arrival; `error` says
      why it was not, when that was refused; `replaced` names the
      pipelines edited here since the last import whose edits it saved
      over.
    * `:skipped` — nothing to import: this installation wrote the commit
      itself, or its release is the one imported last (`digest`, of the
      release's files). The last import's `replaced` stays on the row.
    * `:held` — an import would change at once what runs here (release
      control is off, or an environment here but Saved follows saves), the reason
      in `error`: nothing lands until neither holds.
    * `:failed` — the import was refused, with `error`; the same commit is
      tried again only when asked (`EnvironmentGitPoll.read_again/2`). A
      branch that could not be read leaves the row as it was and raises
      the notice alone.

  A remote environment's branch (one that runs on another installation)
  is read too, never imported on its own, so its column can show what is
  on it: its row is `:seen`, with `release_id` when this installation
  knows the release (wrote it, or took it in), else the `release_info`
  of `release.yaml`, a release made elsewhere (a hotfix made live on
  Prod and written back).

  The environment is a plain column (Pipelines does not depend on
  Testing): the database deletes the row with it.
  """

  use Ash.Resource,
    domain: Alternera.Pipelines,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "environment_git_reads"
    repo Alternera.Repo

    references do
      reference :tenant, on_delete: :delete, on_update: :update
      reference :release, on_delete: :nilify
    end
  end

  actions do
    defaults [:read]
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    policy action_type(:read) do
      authorize_if expr(exists(tenant.memberships, user_id == ^actor(:id) and disabled == false))
    end
  end

  multitenancy do
    strategy :attribute
    attribute :tenant_id
  end

  attributes do
    attribute :environment_id, :uuid do
      primary_key? true
      allow_nil? false
      public? true
      description "The environment whose branch was read."
    end

    attribute :tenant_id, :uuid do
      allow_nil? false
      public? true
    end

    attribute :branch, :string do
      allow_nil? false
      public? true
      description "The branch read, as the environment named it then."
    end

    attribute :commit, :string do
      allow_nil? false
      public? true
      description "The branch's commit this row speaks of."
    end

    attribute :state, :atom do
      allow_nil? false
      public? true
      constraints one_of: [:imported, :skipped, :held, :failed, :seen]

      description "What came of the commit: imported, skipped, held or failed; seen for a " <>
                    "remote environment's branch, which is read and never imported on its own."
    end

    attribute :digest, :string do
      public? true
      description "The SHA-256 of the release's files, of the commit imported last."
    end

    attribute :error, :string do
      public? true
      description "Why the import failed, or why its release was not made live."
    end

    attribute :replaced, {:array, :string} do
      allow_nil? false
      default []
      public? true

      description "The pipelines, by name, whose edits made here since the last import " <>
                    "the import saved over (kept in each pipeline's history)."
    end

    attribute :release_info, :map do
      public? true

      description "The release.yaml header of a release on a remote environment's branch " <>
                    "that this installation did not make: version, name, number and source."
    end

    attribute :read_at, :utc_datetime_usec do
      allow_nil? false
      public? true
      description "When the commit was dealt with."
    end
  end

  relationships do
    belongs_to :tenant, Alternera.Accounts.Tenant do
      attribute_writable? true
    end

    belongs_to :release, Alternera.Pipelines.PipelineRelease do
      attribute_writable? true
      public? true
      description "The ready release the commit landed as."
    end
  end
end
