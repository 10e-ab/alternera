defmodule Alternera.Pipelines.GitTest do
  @moduledoc """
  `Pipelines.Git`: which repositories and branch names it takes, and a run
  against a bare repository on disk (tests allow `file`, installations do
  not).
  """

  use ExUnit.Case, async: true

  alias Alternera.Pipelines.Git
  alias Alternera.Vault

  @moduletag :tmp_dir

  describe "protocol/1 and repository_error/1" do
    test "reads the protocol git would use" do
      assert Git.protocol("https://git.example.com/a.git") == "https"
      assert Git.protocol("ssh://git@git.example.com/a.git") == "ssh"
      assert Git.protocol("git@git.example.com:team/a.git") == "ssh"
      assert Git.protocol("ext::sh -c touch% /tmp/x") == "ext"
      assert Git.protocol("FILE:///srv/a.git") == "file"
      assert Git.protocol("/srv/a.git") == "file"
      assert Git.protocol("./a:b") == "file"
    end

    test "refuses what an installation must not run" do
      on_installation = fn fun ->
        previous = Application.get_env(:alternera, :git_allowed_protocols)
        Application.delete_env(:alternera, :git_allowed_protocols)

        try do
          fun.()
        after
          Application.put_env(:alternera, :git_allowed_protocols, previous)
        end
      end

      on_installation.(fn ->
        assert Git.repository_error("git@git.example.com:team/a.git") == nil
        assert Git.repository_error("https://git.example.com/a.git") == nil
        assert Git.repository_error("/etc") =~ "uses file"
        assert Git.repository_error("file:///etc") =~ "uses file"
        assert Git.repository_error("ext::sh -c id") =~ "spaces"
        assert Git.repository_error("ext::sh") =~ "uses ext"
        assert Git.repository_error("http://git.example.com/a.git") =~ "uses http"
      end)

      assert Git.repository_error("--upload-pack=touch") =~ "'-'"
      assert Git.repository_error("") == "is needed"
      assert Git.repository_error(nil) == "is needed"
    end
  end

  describe "the repository's host" do
    test "endpoint/1 reads the host and port git connects to" do
      assert Git.endpoint("https://git.example.com/a.git") ==
               {:ok, %{host: "git.example.com", port: 443}}

      assert Git.endpoint("ssh://git@git.example.com:2222/a.git") ==
               {:ok, %{host: "git.example.com", port: 2222}}

      assert Git.endpoint("git@git.example.com:team/a.git") ==
               {:ok, %{host: "git.example.com", port: 22}}

      assert Git.endpoint("git@[fe80::1]:a.git") == {:ok, %{host: "fe80::1", port: 22}}
      assert Git.endpoint("file:///srv/a.git") == :local
    end

    test "an address the installation does not let a tenant reach is refused on save" do
      assert Git.repository_error("git@10.0.0.5:team/a.git") =~ "loopback or private"
      assert Git.repository_error("https://169.254.169.254/latest") =~ "never allowed"
      assert Git.repository_error("ssh://git@[::1]/a.git") =~ "IPv6"
      assert Git.repository_error("git@[fe80::1]:a.git") =~ "IPv6"
      assert Git.repository_error("https://git.example.com/a.git") == nil
    end

    test "a run connects to the checked address over https" do
      # localhost is allowed in tests; nothing listens on port 1, so git's
      # own failure shows the pinned dial ran (a bad option would say so).
      assert {:error, https} =
               Git.branches(%{repository: "https://localhost:1/a.git", auth: :none})

      assert https =~ "Failed to connect to localhost port 1"
      refute https =~ "unknown option"
    end

    # CI's image has git but no ssh client.
    @tag skip: if(System.find_executable("ssh"), do: false, else: "no ssh client installed")
    test "a run connects to the checked address over ssh" do
      assert {:error, ssh} =
               Git.branches(%{repository: "ssh://git@localhost:1/a.git", auth: :none})

      # ssh dialed the pinned 127.0.0.1; the message names the host back.
      assert ssh =~ "connect to host localhost port 1"
      refute ssh =~ "127.0.0.1"
      refute ssh =~ "Bad configuration option"
    end
  end

  test "branch_name?/1 takes git's safe names only" do
    for good <- ["main", "release/prod", "env-qa_1", "v1.2"] do
      assert Git.branch_name?(good), good
    end

    for bad <- [
          "",
          "-x",
          "a..b",
          "a/",
          "/a",
          "a//b",
          ".hidden",
          "a/.b",
          "x.lock",
          "a.",
          "a b",
          "a~1",
          "a:b",
          "a\\b"
        ] do
      refute Git.branch_name?(bad), bad
    end
  end

  describe "a run" do
    setup %{tmp_dir: dir} do
      bare = Path.join(dir, "releases.git")
      work = Path.join(dir, "work")

      git!(dir, ["init", "--bare", "--initial-branch=main", bare])
      git!(dir, ["clone", bare, work])
      File.write!(Path.join(work, "release.yaml"), "x: 1\n")
      git!(work, ["add", "release.yaml"])
      git!(work, ["-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-m", "one"])
      git!(work, ["push", "origin", "HEAD:main", "HEAD:release/qa"])

      %{repository: "file://" <> bare}
    end

    test "lists the branches", %{repository: repository} do
      assert {:ok, %{branches: ["main", "release/qa"], known_hosts: nil}} =
               Git.branches(%{repository: repository, auth: :none})
    end

    test "names git's failure", %{tmp_dir: dir} do
      assert {:error, message} =
               Git.branches(%{repository: "file://" <> Path.join(dir, "none.git"), auth: :none})

      assert message =~ "none.git"
    end

    test "runs in a directory of its own, removed afterwards", %{repository: repository} do
      assert {:ok, output, nil} =
               Git.run(%{repository: repository, auth: :none}, ["-c", "alias.here=!pwd", "here"])

      dir = String.trim(output)
      assert Path.basename(dir) =~ ~r/\Aalternera-git-/
      refute File.exists?(dir)
    end

    test "an ssh key that is not stored, or cannot be read, is named", %{repository: repository} do
      assert {:error, "No SSH key is stored."} =
               Git.branches(%{repository: repository, auth: :ssh_key, credential_encrypted: nil})

      assert {:error, message} =
               Git.branches(%{
                 repository: repository,
                 auth: :token,
                 credential_encrypted: "not a ciphertext"
               })

      assert message =~ "cannot be read"
    end

    test "a stored credential is used and never reaches the output", %{repository: repository} do
      connection = %{
        repository: repository,
        auth: :token,
        username: "deploy",
        credential_encrypted: Vault.encrypt!("s3cret-token")
      }

      assert {:ok, output, nil} =
               Git.run(connection, ["config", "--get-all", "credential.helper"])

      refute output =~ "s3cret-token"
      assert output =~ "ALTERNERA_GIT_TOKEN"
    end

    test "the machine's own configuration takes no part", %{repository: repository} do
      assert {:ok, output, nil} =
               Git.run(%{repository: repository, auth: :none}, [
                 "config",
                 "--list",
                 "--show-origin"
               ])

      refute output =~ "file:/etc/gitconfig"
      refute output =~ ".gitconfig"
    end
  end

  defp git!(dir, args) do
    {output, 0} =
      System.cmd("git", args,
        cd: dir,
        stderr_to_stdout: true,
        env: [{"GIT_CONFIG_NOSYSTEM", "1"}, {"GIT_CONFIG_GLOBAL", "/dev/null"}]
      )

    output
  end

  describe "what the far end sends" do
    # What a repository holds is its owner's choice, and the memory and the
    # disk are the installation's.
    setup %{tmp_dir: dir} do
      work = Path.join(dir, "theirs")
      File.mkdir_p!(Path.join(work, "pipelines"))
      git!(dir, ["init", "-q", "-b", "main", work])
      File.write!(Path.join(work, "release.yaml"), "a: 1\n")
      File.write!(Path.join(work, "pipelines/p.yaml"), "b: 2\n")
      File.write!(Path.join(work, "README.md"), "theirs\n")
      File.mkdir_p!(Path.join(work, "docs"))
      File.write!(Path.join(work, "docs/large.bin"), :crypto.strong_rand_bytes(3_000_000))
      git!(work, ["add", "-A"])
      git!(work, ["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "one"])
      bare = Path.join(dir, "far.git")
      git!(dir, ["clone", "-q", "--bare", work, bare])
      %{far: %{repository: "file://" <> bare, auth: :none}, bare: bare}
    end

    test "a command's output is read up to a limit", %{far: far} do
      assert {:error, message} =
               Git.run(far, ["ls-remote", "--heads", far.repository], max_output_bytes: 20)

      assert message =~ "more than"
    end

    test "a file git writes has a limit", %{far: far} do
      Git.session(far, fn %{dir: dir, git: git} ->
        repo = Path.join(dir, "r")
        {:ok, _} = git.(["init", "-q", repo], [])
        fetch = ["fetch", "-q", "--depth", "1", far.repository, "refs/heads/main"]

        assert {:error, _message} = git.(fetch, cd: repo, max_file_bytes: 1_000_000)
        assert {:ok, _output} = git.(fetch, cd: repo)
        {:ok, nil}
      end)
    end

    test "only the release's files are written to disk", %{far: far} do
      parent = self()

      Git.session(far, fn %{dir: dir, git: git} ->
        repo = Path.join(dir, "r")
        {:ok, _} = git.(["init", "-q", repo], [])
        {:ok, _sha} = Git.fetch_tip(git, repo, far.repository, "refs/heads/main")
        send(parent, {:held, File.ls!(repo)})
        {:ok, nil}
      end)

      assert_received {:held, [".git"]}
      assert {:ok, %{files: files}} = Git.read_branch(far, "main")
      assert files == [{"pipelines/p.yaml", "b: 2\n"}, {"release.yaml", "a: 1\n"}]
    end

    test "a release over the limit is refused by the sizes git lists", %{far: far} do
      assert {:error, message} = Git.read_branch(far, "main", limit_bytes: 8)
      assert message =~ "The release is over"
    end

    test "a release written beside other files leaves them as they were", %{far: far, bare: bare} do
      files = [{"release.yaml", "a: 2\n"}, {"schemas/s.json", "{}"}]
      commit = %{message: "Release", author: "Ann"}

      assert {:ok, %{changed: true, commit: sha}} = Git.write_branch(far, "main", files, commit)
      assert {:ok, %{changed: false, commit: ^sha}} = Git.write_branch(far, "main", files, commit)

      {listing, 0} = System.cmd("git", ["-C", bare, "ls-tree", "-r", "--name-only", "main"])

      assert String.split(listing, "\n", trim: true) ==
               ["README.md", "docs/large.bin", "release.yaml", "schemas/s.json"]

      assert {:ok, %{changed: true}} = Git.write_branch(far, "new/one", files, commit)
    end
  end
end
