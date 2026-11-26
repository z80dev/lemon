defmodule LemonCore.Doctor.RegistrationTest do
  @moduledoc """
  External apps such as `lemon_cli` register additional doctor check modules
  under `config :lemon_runtime, :doctor_checks`.
  """

  use ExUnit.Case, async: false

  alias LemonCore.Doctor

  defmodule ExtraCheck do
    alias LemonCore.Doctor.Check

    def run(opts) do
      [Check.pass("extra.registered", "ran with #{inspect(Keyword.keys(opts))}")]
    end
  end

  defmodule LiveOnlyCheck do
    def live_checks(_opts) do
      [{"extra.live", fn -> LemonCore.Doctor.Check.pass("extra.live", "live only") end}]
    end
  end

  defmodule NotACheck do
    def something_else, do: :ok
  end

  defmodule RaisingCheck do
    def run(_opts), do: raise("private diagnostic detail")
  end

  test "a raising check fails safely without preventing later checks" do
    put_env(:doctor_checks, [RaisingCheck, ExtraCheck])
    checks = Doctor.checks(project_dir: File.cwd!())
    failure = Enum.find(checks, &(&1.name == "doctor.check_failed"))
    assert failure.status == :fail
    refute failure.message =~ "private diagnostic detail"
    assert List.last(checks).name == "extra.registered"
  end

  defp put_env(key, value) do
    original = Application.get_env(:lemon_runtime, key)

    on_exit(fn ->
      if is_nil(original) do
        Application.delete_env(:lemon_runtime, key)
      else
        Application.put_env(:lemon_runtime, key, original)
      end
    end)

    Application.put_env(:lemon_runtime, key, value)
  end

  describe "check registration" do
    test "built-ins stand on their own, independent of registrations" do
      # The umbrella registers the memory, skills, automation and channels
      # checks in config/config.exs; running lemon_core on its own leaves
      # those modules unloadable, so the registered list is empty there.
      # Either way the registry only ever yields loadable modules and never
      # duplicates a built-in.
      registered = Doctor.registered_checks()
      assert Enum.all?(registered, &Code.ensure_loaded?/1)
      assert registered -- Doctor.builtin_checks() == registered
    end

    test "registered check modules contribute checks" do
      put_env(:doctor_checks, [ExtraCheck])

      assert Doctor.registered_checks() == [ExtraCheck]

      names = Doctor.checks(project_dir: File.cwd!()) |> Enum.map(& &1.name)
      assert "extra.registered" in names
    end

    test "live-only modules register without an offline stub" do
      put_env(:doctor_checks, [LiveOnlyCheck])

      assert Doctor.registered_checks() == [LiveOnlyCheck]
      offline = Doctor.checks(project_dir: File.cwd!())
      refute Enum.any?(offline, &(&1.name in ["extra.live", "doctor.check_failed"]))

      live = Doctor.checks(project_dir: File.cwd!(), live: true)
      assert Enum.any?(live, &(&1.name == "extra.live" and &1.status == :pass))
    end

    test "registered checks run after the built-ins" do
      put_env(:doctor_checks, [ExtraCheck])

      names = Doctor.checks(project_dir: File.cwd!()) |> Enum.map(& &1.name)

      assert List.last(names) == "extra.registered"
      assert "secrets.master_key" in names
    end

    test "unusable registrations are skipped rather than crashing the report" do
      put_env(:doctor_checks, [NotACheck, Definitely.Not.Loaded, ExtraCheck])

      assert Doctor.registered_checks() == [ExtraCheck]
      assert %LemonCore.Doctor.Report{} = Doctor.report(project_dir: File.cwd!())
    end
  end
end
