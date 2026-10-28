defmodule AlterneraProxy.Assistant.AvailabilityTest do
  @moduledoc """
  `Assistant.Availability` (spec 057, R10, D5): detection of the coding agent
  (`detect/1`, which takes its inputs as options so no test touches global
  state), and `licensed?/0` and `enabled?/0`, which read the licence and the
  installation switch live.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Assistant.Availability
  alias AlterneraProxy.Licensing
  alias AlterneraProxy.SystemSettings

  @fake Path.expand("../../support/fake_agent/fake_agent.sh", __DIR__)

  @moduletag :tmp_dir

  describe "detect/1" do
    test "the fake agent is found, with its version" do
      detection = Availability.detect(executable: @fake)

      assert detection.found?
      assert detection.executable == @fake
      assert detection.version == "fake-agent 0.0.1"
      assert detection.reason == nil
    end

    test "a path that does not exist is not executable" do
      detection = Availability.detect(executable: "/nonexistent")

      refute detection.found?
      assert detection.executable == nil
      assert detection.version == nil
      assert detection.reason == :not_executable
    end

    test "a file without the execute bit is not executable", %{tmp_dir: dir} do
      file = Path.join(dir, "agent")
      File.write!(file, "#!/bin/sh\necho 1.0\n")
      File.chmod!(file, 0o644)

      assert Availability.detect(executable: file).reason == :not_executable
    end

    test "nothing configured and no claude on the PATH", %{tmp_dir: dir} do
      detection = Availability.detect(executable: nil, path: dir)

      refute detection.found?
      assert detection.reason == :not_on_path
    end

    test "nothing configured finds claude on the PATH", %{tmp_dir: dir} do
      exe = Path.join(dir, "claude")
      File.write!(exe, "#!/bin/sh\necho '9.9.9 (test)'\n")
      File.chmod!(exe, 0o755)

      detection = Availability.detect(executable: nil, path: dir)

      assert detection.found?
      assert detection.executable == exe
      assert detection.version == "9.9.9 (test)"
    end

    test "an executable whose --version fails is not usable", %{tmp_dir: dir} do
      exe = Path.join(dir, "agent")
      File.write!(exe, "#!/bin/sh\necho broken >&2\nexit 3\n")
      File.chmod!(exe, 0o755)

      detection = Availability.detect(executable: exe)

      refute detection.found?
      assert detection.reason == :version_failed
    end

    test "a container is recognised by its runtime's marker file", %{tmp_dir: dir} do
      marker = Path.join(dir, ".dockerenv")
      File.write!(marker, "")

      assert Availability.detect(container_markers: [Path.join(dir, "absent"), marker]).container?
      refute Availability.detect(container_markers: [Path.join(dir, "absent")]).container?
    end
  end

  describe "found?/0 and friends" do
    test "default to the configured fake agent in the test environment" do
      assert Availability.found?()
      assert Availability.executable() == @fake
      assert Availability.version() == "fake-agent 0.0.1"
      assert Availability.reason() == nil
    end

    test "in_container?/0 follows the detection" do
      Availability.put_test_override(:detection, %{container?: true})
      assert Availability.in_container?()

      Availability.put_test_override(:detection, %{})
      refute Availability.in_container?()
    end

    test "a detection override replaces them for this process" do
      Availability.put_test_override(:detection, %{reason: :not_executable})

      refute Availability.found?()
      assert Availability.executable() == nil
      assert Availability.reason() == :not_executable

      Availability.delete_test_override(:detection)
      assert Availability.found?()
    end
  end

  describe "enabled?/0" do
    test "is licensed, found and switched on" do
      assert Availability.licensed?()
      assert Availability.enabled?()
    end

    test "is false when no agent was found, whatever the licence and switch" do
      Availability.put_test_override(:detection, %{reason: :not_on_path})

      assert Availability.licensed?()
      refute Availability.enabled?()
    end

    test "is false when the installation switch is off" do
      SystemSettings.put_test_override(:assistant, %{enabled: false})

      assert Availability.found?()
      refute Availability.enabled?()
    end

    test "is false without the :assistant licence, though an agent is found" do
      Licensing.put_test_override(:features, %{assistant: false})

      refute Availability.licensed?()
      assert Availability.found?()
      refute Availability.enabled?()
    end

    test "follows the licence live" do
      assert Availability.enabled?()

      Licensing.put_test_override(:features, %{assistant: false})
      refute Availability.enabled?()

      Licensing.put_test_override(:features, %{assistant: true})
      assert Availability.enabled?()
    end

    test "the free tier has the assistant" do
      Licensing.put_test_override(:pro, false)
      Licensing.put_test_override(:features, %{})

      assert Availability.licensed?()
      assert Availability.enabled?()
    end
  end
end
