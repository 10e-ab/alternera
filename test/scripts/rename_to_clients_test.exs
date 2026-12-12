defmodule Alternera.Scripts.RenameToClientsTest do
  @moduledoc """
  `scripts/rename_to_clients.sh`, run against a scratch git repository, one
  stage at a time.

  `participants`: in the files of the editing and review sessions every
  "client" becomes a participant, but for the names that are another
  thing (`client_ip`, the DOM's `clientHeight`); in a file that only works
  with a session the bare word changes in code and not in prose about the
  HTTP client; elsewhere only the names that are a session's wherever they
  stand. A second run changes nothing.

  `entity`: the record a client signs in as takes the new name in every
  spelling, in file names and in prose (also where a line break splits the
  two words); in a file about a step or a trigger its id is the setting
  `as_client_id`; a header that only looks like the name is kept.

  `caller`: the names of what a client is counted, recorded and let in by
  change wherever they stand; the bare word changes only in a file that is
  about who sent the request and holds nothing of the generic meaning (a
  pipeline that calls another, the calling process); a quoted value and a
  generic file's `x.name` are left.

  The old names are assembled from pieces so the script, run over this
  repository, does not rewrite this file's fixtures.
  """
  use ExUnit.Case, async: true

  @moduletag :tmp_dir

  @script Path.expand("../../scripts/rename_to_clients.sh", __DIR__)

  @c "cli" <> "ent"
  @cap "Cli" <> "ent"

  @pu "proxy" <> "_user"
  @pucap "Proxy" <> "User"
  @words "proxy" <> " user"

  @ca "cal" <> "ler"
  @cacap "Cal" <> "ler"

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    out
  end

  defp write!(dir, path, content) do
    path = Path.join(dir, path)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
  end

  defp run!(dir, stage) do
    assert {out, 0} = System.cmd("bash", [@script, stage], cd: dir, stderr_to_stdout: true)
    out
  end

  defp read!(dir, path), do: File.read!(Path.join(dir, path))

  describe "participants" do
    setup %{tmp_dir: dir} do
      git!(dir, ["init", "--quiet"])

      write!(dir, "lib/alternera/editing/#{@c}.ex", """
      defmodule Alternera.Editing.#{@cap} do
        # One row per #{@c}.
        def row(#{@c}), do: {#{@c}.#{@c}_id, #{@c}.#{@c}_kind, #{@c}.#{@c}_ip}
        def identity, do: :unique_#{@c}
      end
      """)

      write!(dir, "lib/alternera/editing/session.ex", """
      defmodule Alternera.Editing.Session do
        def join(state, #{@c}_id), do: %{state | #{@c}s: [#{@c}_id | state.#{@c}s]}
        # Folds on the #{@c}-side.
      end
      """)

      write!(dir, "assets/js/hooks/editing_focus.js", """
      const height = control.#{@c}Height;
      this.known#{@cap}s.delete(#{@c}_id);
      """)

      write!(dir, "lib/alternera_web/live/editor.ex", """
      defmodule AlterneraWeb.Editor do
        alias Alternera.Editing.#{@cap}Token
        # What another #{@c} just did; the status the #{@c} gets back.
        def others(socket) do
          for #{@c} <- socket.assigns.editing_#{@c}s, #{@c}.id != socket.assigns.editing.#{@c}_id, do: #{@c}.name
        end

        def subtitle, do: "What the #{@c} gets back."
        def token(args), do: #{@cap}Token.document(args)
      end
      """)

      write!(dir, "lib/alternera/proxy/token.ex", """
      defmodule Alternera.Proxy.Token do
        def claims(#{@c}_id), do: %{"#{@c}_id" => #{@c}_id}
        def row(row), do: row.#{@c}_kind
      end
      """)

      write!(dir, "priv/repo/migrations/1_editing.exs", "create table(:editing_#{@c}s)\n")

      git!(dir, ["add", "."])
      :ok
    end

    test "a session's own files: every form, but for the other things", %{tmp_dir: dir} do
      run!(dir, "participants")

      refute File.exists?(Path.join(dir, "lib/alternera/editing/#{@c}.ex"))
      source = read!(dir, "lib/alternera/editing/participant.ex")

      assert source =~ "defmodule Alternera.Editing.Participant do"
      assert source =~ "# One row per participant."

      assert source =~
               "def row(participant), do: {participant.participant_id, " <>
                 "participant.participant_kind, participant.#{@c}_ip}"

      assert source =~ ":unique_participant"

      session = read!(dir, "lib/alternera/editing/session.ex")
      assert session =~ "def join(state, participant_id)"
      assert session =~ "participants: [participant_id | state.participants]"
      assert session =~ "# Folds on the #{@c}-side."

      assert read!(dir, "assets/js/hooks/editing_focus.js") == """
             const height = control.#{@c}Height;
             this.knownParticipants.delete(participant_id);
             """
    end

    test "a file that works with a session: code and session prose only", %{tmp_dir: dir} do
      run!(dir, "participants")

      source = read!(dir, "lib/alternera_web/live/editor.ex")

      assert source =~ "alias Alternera.Editing.ParticipantToken"
      assert source =~ "# What another participant just did; the status the #{@c} gets back."

      assert source =~
               "for participant <- socket.assigns.editing_participants, " <>
                 "participant.id != socket.assigns.editing.participant_id, do: participant.name"

      assert source =~ ~s|"What the #{@c} gets back."|
      assert source =~ "ParticipantToken.document(args)"
    end

    test "any other file keeps its own #{@c}_id, and history is left alone", %{tmp_dir: dir} do
      run!(dir, "participants")

      source = read!(dir, "lib/alternera/proxy/token.ex")
      assert source =~ ~s|def claims(#{@c}_id), do: %{"#{@c}_id" => #{@c}_id}|
      assert source =~ "row.participant_kind"

      assert read!(dir, "priv/repo/migrations/1_editing.exs") ==
               "create table(:editing_#{@c}s)\n"
    end

    test "a second run changes nothing", %{tmp_dir: dir} do
      run!(dir, "participants")
      git!(dir, ["add", "-A"])
      first = git!(dir, ["write-tree"])

      run!(dir, "participants")
      git!(dir, ["add", "-A"])

      assert git!(dir, ["write-tree"]) == first
    end
  end

  describe "entity" do
    setup %{tmp_dir: dir} do
      git!(dir, ["init", "--quiet"])

      write!(dir, "lib/alternera/accounts/#{@pu}.ex", """
      defmodule Alternera.Accounts.#{@pucap} do
        # A #{@words} signs in; an inactive #{@words} does not, and the proxy
        # user's keys go with it.
        def table, do: "#{@pu}s"
        def key(#{@pu}), do: #{@pu}.id
      end
      """)

      write!(dir, "lib/alternera/pipelines/triggers/run.ex", """
      defmodule Alternera.Pipelines.Triggers.Run do
        def as(trigger), do: {trigger.#{@pu}_id, trigger.#{@pu}_name}
      end
      """)

      write!(dir, "lib/alternera/export_import/exporter.ex", """
      defmodule Alternera.ExportImport.Exporter do
        def named(settings, #{@pu}_id), do: Map.put(settings, "#{@pu}_id", #{@pu}_id)
      end
      """)

      write!(dir, "test/alternera/plugins/request_test.exs", """
      assert Request.init(Map.delete(settings(), "#{@pu}_id")) == {:error, ["#{@pu}_id is required"]}
      create_#{@pu}(tenant, #{@pu}_id: id)
      """)

      write!(dir, "system_test/header_test.exs", ~s|H.set_header("X-Proxy-User", "matched")\n|)
      write!(dir, "priv/repo/migrations/1_users.exs", "create table(:#{@pu}s)\n")

      git!(dir, ["add", "."])
      :ok
    end

    test "the record: every spelling, its file and its prose", %{tmp_dir: dir} do
      run!(dir, "entity")

      refute File.exists?(Path.join(dir, "lib/alternera/accounts/#{@pu}.ex"))

      assert read!(dir, "lib/alternera/accounts/client.ex") == """
             defmodule Alternera.Accounts.Client do
               # A client signs in; an inactive client does not, and the
               # client's keys go with it.
               def table, do: "clients"
               def key(client), do: client.id
             end
             """
    end

    test "a step's or a trigger's setting is as_client_id", %{tmp_dir: dir} do
      run!(dir, "entity")

      assert read!(dir, "lib/alternera/pipelines/triggers/run.ex") =~
               "{trigger.as_client_id, trigger.as_client_name}"

      assert read!(dir, "lib/alternera/export_import/exporter.ex") =~
               ~s|def named(settings, client_id), do: Map.put(settings, "as_client_id", client_id)|

      assert read!(dir, "test/alternera/plugins/request_test.exs") == """
             assert Request.init(Map.delete(settings(), "as_client_id")) == {:error, ["as_client_id is required"]}
             create_client(tenant, client_id: id)
             """
    end

    test "a header of that name and history are left alone", %{tmp_dir: dir} do
      run!(dir, "entity")

      assert read!(dir, "system_test/header_test.exs") =~ ~s|"X-Proxy-User"|
      assert read!(dir, "priv/repo/migrations/1_users.exs") == "create table(:#{@pu}s)\n"
    end

    test "a second run changes nothing", %{tmp_dir: dir} do
      run!(dir, "entity")
      git!(dir, ["add", "-A"])
      first = git!(dir, ["write-tree"])

      run!(dir, "entity")
      git!(dir, ["add", "-A"])

      assert git!(dir, ["write-tree"]) == first
    end
  end

  describe "caller" do
    setup %{tmp_dir: dir} do
      git!(dir, ["init", "--quiet"])

      write!(dir, "lib/alternera/proxy/#{@ca}_limits.ex", """
      defmodule Alternera.Proxy.#{@cacap}Limits do
        # A #{@ca} over its usage plan is refused; each of the #{@ca}s counts alone.
        def check(auth_info, ip), do: count(Variables.#{@ca}_key(auth_info, ip))
        def field, do: "#{@ca}"
        def template, do: "${#{@ca}.key} ${#{@ca}.id}"
      end
      """)

      write!(dir, "lib/alternera/pipelines/graph.ex", """
      defmodule Alternera.Pipelines.Graph do
        # Every pipeline with its #{@ca}s, by #{@ca}s_of/1.
        def names(#{@ca}s), do: for(#{@ca} <- #{@ca}s, do: #{@ca}.name)
        def group, do: "#{@ca}_group"
      end
      """)

      write!(dir, "lib/alternera/plugins/assert_#{@ca}.ex", """
      defmodule Alternera.Plugins.Assert#{@cacap} do
        def header, do: "Alternera-#{@cacap}"
      end
      """)

      git!(dir, ["add", "."])
      :ok
    end

    test "a file about the sender: its names, its prose, not a quoted value", %{tmp_dir: dir} do
      run!(dir, "caller")

      assert read!(dir, "lib/alternera/proxy/client_limits.ex") == """
             defmodule Alternera.Proxy.ClientLimits do
               # A client over its usage plan is refused; each of the clients counts alone.
               def check(auth_info, ip), do: count(Variables.client_ref(auth_info, ip))
               def field, do: "#{@ca}"
               def template, do: "${client.ref} ${client.id}"
             end
             """
    end

    test "a file of the generic meaning keeps the word, but for the sender's names",
         %{tmp_dir: dir} do
      run!(dir, "caller")

      assert read!(dir, "lib/alternera/pipelines/graph.ex") == """
             defmodule Alternera.Pipelines.Graph do
               # Every pipeline with its #{@ca}s, by #{@ca}s_of/1.
               def names(#{@ca}s), do: for(#{@ca} <- #{@ca}s, do: #{@ca}.name)
               def group, do: "client_group"
             end
             """
    end

    test "the step takes its new name, file and header", %{tmp_dir: dir} do
      run!(dir, "caller")

      assert read!(dir, "lib/alternera/plugins/pass_client_identity.ex") == """
             defmodule Alternera.Plugins.PassClientIdentity do
               def header, do: "Alternera-Client"
             end
             """
    end

    test "a second run changes nothing", %{tmp_dir: dir} do
      run!(dir, "caller")
      git!(dir, ["add", "-A"])
      first = git!(dir, ["write-tree"])

      run!(dir, "caller")
      git!(dir, ["add", "-A"])

      assert git!(dir, ["write-tree"]) == first
    end
  end

  test "an unknown stage is refused", %{tmp_dir: dir} do
    git!(dir, ["init", "--quiet"])
    assert {out, 2} = System.cmd("bash", [@script, "everything"], cd: dir, stderr_to_stdout: true)
    assert out =~ "usage:"
  end
end
