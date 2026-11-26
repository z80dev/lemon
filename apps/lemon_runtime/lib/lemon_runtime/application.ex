defmodule LemonRuntime.Application do
  @moduledoc """
  OTP application for `lemon_runtime`.

  Starts runtime-control services (`LemonCore.Drain`, `LemonCore.ACPClientBridge`,
  `LemonCore.RuntimeOwner`, `LemonAgent.NodeRegistry`, `LemonAgent.UsageLedger`,
  `LemonCore.TerminalOutbox`, `LemonCore.SessionActivity`,
  `LemonCore.ExecApprovalExpiry`, `LemonCore.RunHistoryStore`,
  `LemonCore.ConfigReloader`, `LemonCore.ConfigReloader.Watcher`) followed by
  all consolidated product runtime subsystems in their canonical boot order:

      LemonBrowser -> LemonMedia -> LemonLsp -> LemonOmp -> LemonSkills ->
      CodingAgent -> LemonGateway -> LemonRouter -> LemonChannels ->
      LemonAutomation -> LemonControlPlane

  When `boot_mode/0` is `:client` or `:read_only_client` (one-shot CLI commands),
  only the non-daemon client subsystems (`LemonBrowser`, `LemonMedia`,
  `LemonSkills`) and non-recovering client helpers are started so one-shot
  clients never start a second router, scheduler, or control-plane HTTP listener.
  """

  use Application

  require Logger

  @typedoc "A group of runtime services."
  @type service_group :: :core | :runtime_control | :run_history

  @service_groups [:core, :runtime_control, :run_history]

  @default_runtime_control_children [
    LemonAgent.NodeRegistry,
    LemonAgent.UsageLedger
  ]

  @runtime_subsystems [
    LemonBrowser.Application,
    LemonMedia.Application,
    LemonLsp.Application,
    LemonOmp.Application,
    LemonSkills.Application,
    CodingAgent.Application,
    LemonGateway.Application,
    LemonRouter.Application,
    LemonChannels.Application,
    LemonAutomation.Application,
    LemonControlPlane.Application
  ]

  @client_subsystems [
    LemonBrowser.Application,
    LemonMedia.Application,
    LemonSkills.Application
  ]

  @impl true
  def start(_type, _args) do
    _ = LemonCore.ExecApprovalExpiry.init_runtime_id()

    :ok =
      LemonCore.SessionLifecycle.Participant.register(
        :exec_approval_grants,
        LemonCore.SessionLifecycle.ExecApprovalGrants,
        operations: [:delete, :reset],
        order: 10
      )

    :ok =
      LemonCore.SessionLifecycle.Participant.register(
        :run_diagnostics,
        LemonCore.SessionLifecycle.RunDiagnostics,
        operations: [:delete],
        order: 80
      )

    mode = boot_mode()
    groups = service_groups()

    opts = [strategy: :one_for_one, name: LemonRuntime.Supervisor]

    with :ok <- check_capabilities(mode, groups),
         {:ok, pid} <- Supervisor.start_link(children(mode, groups), opts) do
      if mode == :runtime and :runtime_control in groups,
        do: :ok = LemonCore.Drain.maybe_install_signal_trap()

      {:ok, pid}
    end
  end

  @doc "The configured boot mode: `:runtime` unless a one-shot client chose otherwise."
  @spec boot_mode() :: :runtime | :client | :read_only_client
  def boot_mode do
    configured =
      case Application.fetch_env(:lemon_runtime, :boot_mode) do
        {:ok, mode} -> mode
        :error -> Application.get_env(:lemon_core, :boot_mode, :runtime)
      end

    case configured do
      mode when mode in [:client, :read_only_client] -> mode
      _ -> :runtime
    end
  end

  @doc """
  The service groups this node starts, in a fixed order: `:core` plus the
  groups listed in `:services`, or every group when that is unset.

  Raises `ArgumentError` for a value that is not a list of known groups.
  """
  @spec service_groups() :: [service_group()]
  def service_groups do
    fetched =
      case Application.fetch_env(:lemon_runtime, :services) do
        {:ok, _} = ok -> ok
        :error -> Application.fetch_env(:lemon_core, :services)
      end

    case fetched do
      :error ->
        @service_groups

      {:ok, groups} when is_list(groups) ->
        case groups -- @service_groups do
          [] ->
            Enum.filter(@service_groups, &(&1 == :core or &1 in groups))

          unknown ->
            raise ArgumentError,
                  "config :lemon_runtime, :services names unknown service groups " <>
                    "#{inspect(unknown)}; known: #{inspect(@service_groups)}"
        end

      {:ok, other} ->
        raise ArgumentError,
              "config :lemon_runtime, :services must be a list of service groups, got: " <>
                inspect(other)
    end
  end

  @doc false
  @spec children(:runtime | :client | :read_only_client, [service_group()]) :: [
          Supervisor.child_spec() | module() | tuple()
        ]
  def children(mode, groups \\ service_groups())
      when mode in [:runtime, :client, :read_only_client] do
    runtime_children =
      for {group, child} <- grouped_children(mode, groups), group in groups, do: child

    subsystems =
      case mode do
        :runtime -> @runtime_subsystems
        mode when mode in [:client, :read_only_client] -> @client_subsystems
      end

    runtime_children ++ subsystems
  end

  defp grouped_children(mode, groups) do
    runtime? = mode == :runtime

    [core: db_child(mode)] ++
      if(runtime?, do: [runtime_control: LemonCore.Drain], else: []) ++
      [runtime_control: LemonCore.ACPClientBridge] ++
      owner_children(mode) ++
      runtime_control_children(groups) ++
      if(runtime?, do: [runtime_control: LemonCore.TerminalOutbox], else: []) ++
      [
        runtime_control: LemonCore.SessionActivity,
        runtime_control:
          {LemonCore.ExecApprovalExpiry, recover: runtime?, approvals: LemonCore.ExecApprovals}
      ] ++
      if(runtime? and :run_history in groups, do: run_history_children(), else: []) ++
      if(runtime?,
        do: [
          runtime_control: LemonCore.ConfigReloader,
          runtime_control: LemonCore.ConfigReloader.Watcher
        ],
        else: []
      )
  end

  defp db_child(:runtime), do: LemonRuntime.DB
  defp db_child(:client), do: {LemonRuntime.DB, sweep: false, defer_to_runtime: true}
  defp db_child(:read_only_client), do: {LemonRuntime.DB, sweep: false, read_only: true}

  defp runtime_control_children(groups) do
    if :runtime_control in groups do
      configured =
        case Application.fetch_env(:lemon_runtime, :runtime_control_children) do
          {:ok, list} ->
            list

          :error ->
            Application.get_env(
              :lemon_core,
              :runtime_control_children,
              @default_runtime_control_children
            )
        end

      for child <- configured, do: {:runtime_control, child}
    else
      []
    end
  end

  # The ownership process starts before every other store writer. A writable
  # client holds the locks too (unless CLI.start/2 already started it); a
  # read-only client writes nothing.
  defp owner_children(:runtime), do: [runtime_control: LemonCore.RuntimeOwner]
  defp owner_children(:client), do: [core: {LemonCore.RuntimeOwner, client: true}]
  defp owner_children(:read_only_client), do: []

  defp run_history_children do
    if Code.ensure_loaded?(Exqlite.Sqlite3) do
      [run_history: LemonCore.RunHistoryStore]
    else
      Logger.warning(
        "exqlite is not available, so LemonCore.RunHistoryStore was not started: " <>
          "run history is unavailable (LemonCore.RunHistoryStore.fetch/2 returns " <>
          "{:error, :unavailable} and finalize-run hooks that persist history do " <>
          "nothing)."
      )

      []
    end
  end

  # Only a runtime boot is a product boot; one-shot clients never require
  # capabilities.
  defp check_capabilities(:runtime, groups) do
    case LemonCore.Capabilities.check(LemonCore.Capabilities.required(), groups) do
      :ok ->
        :ok

      {:error, {:missing_capability, capability, reason}} ->
        Logger.error(
          "lemon_runtime refuses to start: this product requires the " <>
            "#{inspect(capability)} capability, but #{reason}"
        )

        {:error, {:missing_capability, capability}}
    end
  end

  defp check_capabilities(_client_mode, _groups), do: :ok
end
