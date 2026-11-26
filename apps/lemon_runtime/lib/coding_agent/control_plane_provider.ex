defmodule CodingAgent.ControlPlaneProvider do
  @moduledoc """
  Exposes this agent's internals to runtime consumers (control plane, router,
  channels, automation).

  Each function is a thin adapter over the agent's own modules. Shapes match
  control-plane method payloads directly. Callers use `query/3` for reads and
  `mutate/2` for state changes so raised exceptions, exits, and throws never
  crash callers or silently retry mutations (`{:error, :outcome_unknown}`).
  """

  require Logger

  alias CodingAgent.Session.AddressingContext
  alias CodingAgent.Session.ContextUsage
  alias LemonAgent.ModelRuntime.ModelResolver
  alias CodingAgent.Session.Ownership
  alias CodingAgent.Session.Persistence
  alias CodingAgent.Session.Planning
  alias CodingAgent.Session.Presentation
  alias CodingAgent.Session.Recovery
  alias CodingAgent.Session.Rewind
  alias CodingAgent.Session.Todos
  alias CodingAgent.Session.UserPrompt
  alias CodingAgent.TaskRuntime.Hub
  alias CodingAgent.Tools.Todo

  @doc "The active control-plane provider module (defaults to `__MODULE__`)."
  @spec provider() :: module() | nil
  def provider do
    Application.get_env(:coding_agent, :control_plane_provider, __MODULE__)
  end

  @doc """
  Reads from the agent runtime provider, returning `error` when it cannot answer.
  """
  @spec query(atom(), [term()], {:error, term()}) :: term()
  def query(function, args, error \\ {:error, :unavailable})

  def query(function, args, {:error, _reason} = error)
      when is_atom(function) and is_list(args) do
    safe_invoke(provider(), function, args,
      unavailable: error,
      log: "ControlPlaneProvider query",
      log_level: :warning
    )
  end

  @doc """
  Changes runtime state through the agent runtime provider.

  Returns the callback's result, `{:error, :unavailable}` when unavailable or
  unimplemented, or `{:error, :outcome_unknown}` when reached and raised,
  exited or threw.
  """
  @spec mutate(atom(), [term()]) :: term()
  def mutate(function, args) when is_atom(function) and is_list(args) do
    safe_invoke(provider(), function, args,
      unavailable: {:error, :unavailable},
      exception: {:error, :outcome_unknown},
      exit: {:error, :outcome_unknown},
      throw: {:error, :outcome_unknown},
      log: "ControlPlaneProvider mutation",
      log_level: :error
    )
  end

  defp safe_invoke(module, function, args, opts) do
    cond do
      is_nil(module) ->
        Keyword.get(opts, :unavailable)

      is_atom(module) and Code.ensure_loaded?(module) and
          function_exported?(module, function, length(args)) ->
        apply(module, function, args)

      true ->
        Keyword.get(opts, :missing, Keyword.get(opts, :unavailable))
    end
  rescue
    _ -> invoke_failed(module, function, args, opts, :exception, :exception)
  catch
    :exit, reason -> invoke_failed(module, function, args, opts, :exit, exit_class(reason))
    :throw, _ -> invoke_failed(module, function, args, opts, :throw, :throw)
  end

  defp invoke_failed(module, function, args, opts, kind, failure_class) do
    label = Keyword.get(opts, :log, "ControlPlaneProvider")
    default_level = if kind == :exit, do: :warning, else: :error
    level = Keyword.get(opts, :log_level, default_level)

    Logger.log(
      level,
      "#{label} callback failed callback=#{Exception.format_mfa(module, function, length(args))} " <>
        "failure_class=#{failure_class}"
    )

    Keyword.get(opts, kind, Keyword.get(opts, :unavailable))
  end

  defp exit_class(:noproc), do: :no_process
  defp exit_class({:noproc, _}), do: :no_process
  defp exit_class(:timeout), do: :timeout
  defp exit_class({:timeout, _}), do: :timeout
  defp exit_class(_), do: :exit

  @doc "Read bounded unresolved intents without starting or resuming the session."
  def interrupted_tool_calls(cwd, %LemonCore.ResumeToken{engine: "lemon", value: id})
      when is_binary(cwd) and is_binary(id) and id != "" do
    path = CodingAgent.SessionManager.session_file_path(cwd, id)

    with {:ok, session} <- CodingAgent.SessionManager.load_from_file(path),
         true <- session.header.id == id do
      CodingAgent.ToolIntent.unknown_calls(path)
    else
      false -> {:error, :session_identity_mismatch}
      {:error, _} = error -> error
    end
  rescue
    _error -> {:error, :invalid_journal}
  end

  def interrupted_tool_calls(_cwd, _resume), do: {:error, :invalid_resume_token}

  def session_maintenance_plan(older_than_ms),
    do: CodingAgent.SessionMaintenance.plan(older_than_ms)

  def session_maintenance_execute(plan),
    do: CodingAgent.SessionMaintenance.execute(plan)

  def user_prompt_bind(session_key, connection, enabled, opts \\ []) do
    if enabled,
      do: UserPrompt.bind(session_key, connection, opts),
      else: UserPrompt.unbind(session_key, connection)
  end

  def user_prompt_resolve(prompt_id, session_key, run_id, response, connection),
    do: UserPrompt.resolve(prompt_id, session_key, run_id, response, connection)

  def list_tasks, do: CodingAgent.TaskStore.list(:all)

  def get_task(task_id), do: CodingAgent.TaskStore.get(task_id)

  @doc "Agent Hub roster: the root session's native task children, nested included."
  def subagents_list(session_key) when is_binary(session_key),
    do: Hub.list(session_key, hub_roots(session_key))

  @doc "Bounded `history://` transcript of one of the root session's task children."
  def subagent_transcript(session_key, task_id) when is_binary(session_key),
    do: Hub.transcript(session_key, hub_roots(session_key), task_id)

  @doc "Operator steer/follow-up/revive of one of the root session's task children."
  def subagent_send(session_key, task_id, message) when is_binary(session_key),
    do: Hub.send(session_key, hub_roots(session_key), task_id, message)

  @doc "Operator cancellation of one of the root session's task children."
  def subagent_cancel(session_key, task_id) when is_binary(session_key),
    do: Hub.cancel(session_key, hub_roots(session_key), task_id)

  # The routing key's root native sessions: live roots (never task children, which
  # share the key) plus the journal the key last resumed.
  defp hub_roots(session_key) do
    live =
      for {native_id, pid} <- registered_sessions(session_key),
          root_session_owner?(pid, native_id, session_key) == true,
          do: native_id

    resumed =
      case LemonCore.ChatStateStore.get(session_key) do
        %{} = state -> Map.get(state, :last_resume_token) || Map.get(state, "last_resume_token")
        _ -> nil
      end

    Enum.uniq(live ++ if(is_binary(resumed), do: [resumed], else: []))
  end

  def todo_progress(session_key) do
    case session_todos(session_key, nil) do
      {:ok, todos, _revision} ->
        todos
        |> Todo.progress()
        |> Map.put(:actionable_count, length(Todo.actionable(todos)))

      {:error, :introspection_unavailable} = error ->
        error

      {:error, _} ->
        nil
    end
  end

  @doc "Read the authoritative selected-branch list from a live session or its journal."
  def session_todos(session_key, cwd) do
    case live_session(session_key) do
      nil ->
        with {:ok, cwd} <- session_cwd(session_key, cwd),
             {:ok, path} <- native_session_path(session_key, cwd),
             {:ok, session} <- load_native_session(path) do
          materialized_todos(session)
        end

      pid ->
        live_todos(pid)
    end
  end

  @doc """
  Recover an existing ordinary session's original addressing context without
  starting it, entering its workspace, or accepting a caller-selected path.
  Registry-backed root state is authoritative; stopped sessions require an
  exact native ChatState token and a unique journal in the configured root.
  """
  def session_addressing_context(session_key) when is_binary(session_key) do
    AddressingContext.resolve(session_key, registered_sessions(session_key))
  rescue
    _ -> {:error, :context_unavailable}
  catch
    :exit, _ -> {:error, :context_unavailable}
  end

  def session_addressing_context(_), do: {:error, :context_unavailable}

  @doc "Look up a native owner without calling a potentially busy session."
  def native_session_owner(session_id) when is_binary(session_id) do
    if Process.whereis(CodingAgent.SessionRegistry) do
      case Registry.lookup(CodingAgent.SessionRegistry, session_id) do
        [{pid, _}] -> pid
        [] -> nil
      end
    end
  end

  @doc "Read journal todos by native session ID for the progress snapshot API."
  def native_session_todos(session_id, cwd)
      when is_binary(session_id) and session_id != "" and is_binary(cwd) do
    pid =
      if Process.whereis(CodingAgent.SessionRegistry) do
        case Registry.lookup(CodingAgent.SessionRegistry, session_id) do
          [{pid, _}] -> pid
          [] -> nil
        end
      end

    if pid do
      live_todos(pid)
    else
      path = CodingAgent.SessionManager.session_file_path(cwd, session_id)

      with {:ok, session} <- load_native_session(path),
           true <- session.header.id == session_id do
        materialized_todos(session)
      else
        false -> {:error, :session_not_found}
        {:error, _} = error -> error
      end
    end
  end

  def native_session_todos(_session_id, _cwd), do: {:error, :invalid_session_id}

  defp live_todos(pid) do
    case CodingAgent.Session.todos(pid) do
      {:ok, _todos, _revision} = result -> result
      {:error, reason, _revision} -> {:error, reason}
    end
  end

  defp materialized_todos(session) do
    {result, head} = Todos.materialize(session)

    case result do
      {:ok, todos} -> {:ok, todos, {0, head}}
      {:error, _} = error -> error
    end
  end

  defp session_cwd(_session_key, cwd) when is_binary(cwd), do: {:ok, cwd}

  defp session_cwd(session_key, nil) do
    case LemonCore.Introspection.list(
           session_key: session_key,
           event_type: :session_started,
           limit: 1
         ) do
      [event | _] ->
        payload = Map.get(event, :payload) || Map.get(event, "payload") || %{}
        cwd = Map.get(payload, :cwd) || Map.get(payload, "cwd")
        if is_binary(cwd) and cwd != "", do: {:ok, cwd}, else: {:error, :session_not_found}

      {:error, _} ->
        {:error, :introspection_unavailable}

      [] ->
        {:error, :session_not_found}
    end
  end

  def compact_session(session_key, opts) do
    case compact_sessions(session_key) do
      [] ->
        with cwd when is_binary(cwd) <- Keyword.get(opts, :cwd),
             {:ok, path} <- native_session_path(session_key, cwd),
             {:ok, pid} <-
               CodingAgent.Session.start_link(native_session_opts(session_key, cwd, path)) do
          try do
            CodingAgent.Session.compact(pid, opts)
          after
            GenServer.stop(pid, :normal)
          end
        else
          nil -> {:error, :session_not_found}
          {:error, _} = error -> error
        end

      [pid] ->
        CodingAgent.Session.compact(pid, opts)

      _unavailable_or_ambiguous ->
        {:error, :unavailable}
    end
  end

  @doc "Return durable native branch entries for history replay through the runtime seam."
  def session_history(session_key, cwd) do
    with {:ok, path} <- native_session_path(session_key, cwd),
         {:ok, session} <- CodingAgent.SessionManager.load_from_file(path) do
      {:ok, CodingAgent.SessionManager.get_branch(session)}
    end
  end

  @doc "Replay only from the exact live native owner; a stopped/replaced owner expires cursors."
  def session_event_replay(session_key, cursor, limit) do
    case live_sessions(session_key) do
      [pid] -> CodingAgent.Session.replay_events(pid, cursor, limit)
      [] -> {:error, :cursor_expired}
      _ -> {:error, :unavailable}
    end
  catch
    :exit, _ -> {:error, :unavailable}
  end

  @doc "Accept steering only on the live root's fixed active invocation."
  def session_steer(session_key, run_id, text, id) do
    case live_sessions(session_key) do
      [pid] ->
        CodingAgent.Session.steer(pid, text,
          id: id,
          run_id: run_id,
          return_receipt: true,
          origin: :control_plane
        )

      [] ->
        {:error, :not_found}

      _ ->
        {:error, :unavailable}
    end
  catch
    :exit, _ -> {:error, :outcome_unknown}
  end

  def session_withdraw_steer(session_key, id) do
    case live_sessions(session_key) do
      [pid] ->
        with :ok <- AddressingContext.authorize_live_steering(CodingAgent.Session.get_state(pid)),
             do: CodingAgent.Session.withdraw_steer(pid, id)

      [] ->
        {:error, :not_found}

      _ ->
        {:error, :unavailable}
    end
  catch
    :exit, _ -> {:error, :outcome_unknown}
  end

  def session_pending_steers(session_key) do
    case live_sessions(session_key) do
      [pid] ->
        with :ok <- AddressingContext.authorize_live_steering(CodingAgent.Session.get_state(pid)),
             do: CodingAgent.Session.pending_steers(pid)

      [] ->
        {:error, :not_found}

      _ ->
        {:error, :unavailable}
    end
  catch
    :exit, _ -> {:error, :unavailable}
  end

  @doc "Read the current native branch, including offline rewind, without starting a session."
  def session_recovery_snapshot(session_key, cwd) do
    case live_sessions(session_key) do
      [] ->
        with cwd when is_binary(cwd) <- recovery_cwd(session_key, cwd),
             {:ok, path} <- native_session_path(session_key, cwd),
             {:ok, session} <- CodingAgent.SessionManager.load_from_file(path),
             :ok <- recovery_owner(session_key, session.header.id) do
          {:ok, Recovery.snapshot(session)}
        else
          nil -> {:error, :unavailable}
          {:error, _} = error -> error
        end

      [pid] ->
        with {:ok, snapshot} <- CodingAgent.Session.recovery_snapshot(pid) do
          attempt =
            {pid, snapshot.run_id}
            |> :erlang.term_to_binary()
            |> then(&:crypto.hash(:sha256, &1))
            |> Base.encode16(case: :lower)

          {:ok, Map.put(snapshot, :attempt, attempt)}
        end

      _ambiguous_owners ->
        {:error, :unavailable}
    end
  end

  defp recovery_owner(key, native_id) do
    case LemonCore.ChatStateStore.get(key) do
      state when is_map(state) ->
        token = Map.get(state, :last_resume_token) || Map.get(state, "last_resume_token")
        if token == native_id, do: :ok, else: {:error, :unavailable}

      _ ->
        {:error, :unavailable}
    end
  end

  defp recovery_cwd(key, cwd) do
    case LemonCore.ProfileStore.get(LemonCore.SessionKey.agent_id(key) || "default") do
      {:ok, %{"canonicalSessionKey" => ^key, "paths" => %{"workspace" => workspace}}} ->
        workspace

      {:error, :not_found} ->
        cwd || LemonCore.Cwd.default_cwd()

      {:ok, _other_profile} ->
        cwd || LemonCore.Cwd.default_cwd()

      _ ->
        # A profile-store failure cannot authorize a caller workspace override.
        nil
    end
  end

  @doc "Return process admission receipts only for an exact native session owner."
  def session_process_receipts(owner) when is_binary(owner) and owner != "" do
    manager = CodingAgent.ProcessManager

    if Code.ensure_loaded?(manager) and function_exported?(manager, :receipt, 2) do
      CodingAgent.ProcessStore.list(:all)
      |> Enum.filter(fn {_id, record} -> record.owner == owner end)
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.reduce_while({:ok, []}, fn {id, record}, {:ok, receipts} ->
        case manager.receipt(id, owner) do
          {:ok, receipt} ->
            {:cont, {:ok, [receipt | receipts]}}

          {:error, :not_found} when not is_map_key(record, :launch_fingerprint) ->
            {:cont, {:ok, [CodingAgent.ProcessStore.receipt(record) | receipts]}}

          _ ->
            {:halt, {:error, :unavailable}}
        end
      end)
      |> case do
        {:ok, receipts} -> {:ok, Enum.reverse(receipts)}
        error -> error
      end
    else
      {:error, :unavailable}
    end
  rescue
    _ -> {:error, :unavailable}
  catch
    :exit, _ -> {:error, :unavailable}
  end

  def session_process_receipts(_owner), do: {:error, :unavailable}

  @doc "Bounded background-process summaries for a session and its live subagents."
  def session_jobs(session_key), do: CodingAgent.Session.Jobs.list(session_key)

  @doc "One scoped background process with a redacted output tail; never consumes agent output."
  def session_job(session_key, job_id, opts),
    do: CodingAgent.Session.Jobs.inspect_job(session_key, job_id, opts)

  @doc "Cancel a background process owned by the session itself; unknown outcomes are not retried."
  def session_job_cancel(session_key, job_id),
    do: CodingAgent.Session.Jobs.cancel(session_key, job_id)

  def session_tree(session_key, cwd, opts) do
    case live_session(session_key) do
      nil ->
        with {:ok, path} <- native_session_path(session_key, cwd),
             {:ok, session} <- CodingAgent.SessionManager.load_from_file(path) do
          {:ok, Rewind.tree(session, opts)}
        end

      pid ->
        CodingAgent.Session.tree(pid, opts)
    end
  end

  def session_rewind(session_key, cwd, entry_id, opts) do
    mutate_native_session(
      session_key,
      cwd,
      &CodingAgent.Session.rewind(&1, entry_id, opts),
      fn session ->
        with {:ok, result, session} <- Rewind.run(session, entry_id, opts) do
          {:ok, result, session}
        end
      end
    )
  end

  @doc """
  Switch the active branch to `entry_id`. Navigation keeps the abandoned branch
  in the tree. Selecting a user message lands before it and returns its text as
  `"prompt"`, as rewind does; any other entry becomes the leaf.

  Options: `:summarize` (default `false`) asks a *live* session to summarize the
  abandoned branch in the background. A stopped session has no model runtime to
  do that, so it only moves the leaf (`"summarizing" => false`). A streaming
  session answers `{:error, :busy}`.
  """
  def session_navigate(session_key, cwd, entry_id, opts) do
    mutate_native_session(
      session_key,
      cwd,
      &CodingAgent.Session.navigate_entry(&1, entry_id, opts),
      fn session ->
        with {:ok, target} <- Rewind.navigation_target(session, entry_id) do
          session = CodingAgent.SessionManager.set_leaf_id(session, target.leaf)

          {:ok, Rewind.navigation_receipt(session, entry_id, target, false), session}
        end
      end
    )
  end

  @doc "Set (or clear with `nil`) the bookmark label of an entry, for a live or stopped session."
  def session_label(session_key, cwd, entry_id, label) do
    mutate_native_session(
      session_key,
      cwd,
      &CodingAgent.Session.label_entry_receipt(&1, entry_id, label),
      fn session ->
        case CodingAgent.SessionManager.get_entry(session, entry_id) || :missing do
          %{} ->
            session = CodingAgent.SessionManager.append_label(session, entry_id, label)

            {:ok, Rewind.label_receipt(session, entry_id), session}

          :missing ->
            {:error, :entry_not_found}

          {:error, _} = error ->
            error
        end
      end
    )
  end

  defp mutate_native_session(session_key, cwd, live_mutation, stopped_mutation) do
    case live_session(session_key) do
      pid when is_pid(pid) ->
        live_mutation.(pid)

      nil ->
        with {:ok, path} <- native_session_path(session_key, cwd) do
          decision =
            Ownership.with_file(path, fn ->
              case Ownership.owner(path) || live_session(session_key) do
                nil -> {:stopped, mutate_stopped_journal(path, stopped_mutation)}
                pid -> {:live, pid}
              end
            end)

          # Do not hold file admission while calling a live process: its reset or
          # shutdown may itself need admission. Ownership was published before
          # startup released admission, so a stopped writer cannot race loading.
          case decision do
            {:stopped, result} -> result
            {:live, pid} -> live_mutation.(pid)
          end
        end
    end
  end

  defp mutate_stopped_journal(path, mutation) do
    with {:ok, session} <- load_native_session(path) do
      session = CodingAgent.SessionManager.persist(session, path)

      try do
        with {:ok, result, updated} <- mutation.(session),
             :ok <-
               if(updated == session,
                 do: :ok,
                 else: CodingAgent.SessionManager.checkpoint(updated)
               ) do
          {:ok, result}
        end
      after
        CodingAgent.SessionManager.close(session)
      end
    end
  end

  @doc "Fork native history and bind the independent resume token to a new logical session."
  def session_fork(source_key, cwd, destination_key),
    do: session_fork(source_key, cwd, destination_key, [])

  @doc """
  Like `session_fork/3`; `:entry_id` ends the child's history at that entry
  (inclusive) instead of the source's current leaf.
  """
  def session_fork(source_key, cwd, destination_key, opts) do
    with :ok <- ensure_idle(source_key),
         nil <- LemonCore.ChatStateStore.get(destination_key),
         {:ok, source_path} <- native_session_path(source_key, cwd) do
      id = LemonCore.Id.uuid()
      destination_path = Presentation.session_file_path(id, cwd)

      fork_opts =
        case Keyword.get(opts, :entry_id) do
          nil -> [id: id]
          entry_id -> [id: id, leaf_id: entry_id]
        end
        |> Keyword.put(:session_key, destination_key)

      with {:ok, _session} <-
             CodingAgent.SessionManager.fork_file(source_path, destination_path, fork_opts) do
        LemonCore.ChatStateStore.put(destination_key, %LemonCore.ChatState{
          last_engine: "lemon",
          last_resume_token: id,
          updated_at: System.system_time(:millisecond)
        })
      end
    else
      {:error, _} = error -> error
      _ -> {:error, :destination_exists}
    end
  end

  @doc """
  Per-category context-window usage for a live or parked native session.
  Parked sessions report provider usage with unattributed overhead; without
  provider usage the total is unavailable.
  """
  def session_context_usage(session_key, cwd) do
    # Context accounting has its own serialized read and retirement fallback.
    # Do not insert a state probe before it: a retiring owner may be suspended
    # until the context read arrives. Recovery still requires strict inspection.
    case registered_sessions(session_key) do
      [] -> durable_context_usage(session_key, cwd)
      [{_native_id, pid}] -> live_context_usage(pid, session_key, cwd)
      _ambiguous -> {:error, :unavailable}
    end
  end

  defp live_context_usage(pid, session_key, cwd) do
    CodingAgent.Session.context_usage(pid)
  catch
    :exit, {reason, {GenServer, :call, [^pid, :context_usage, _timeout]}}
    when reason in [:noproc, :normal, :shutdown, :killed] ->
      # The read raced retirement after lookup. Use the same saved-session path
      # as an already stopped owner; timeouts and unexpected crashes still escape.
      durable_context_usage(session_key, cwd)
  end

  defp durable_context_usage(session_key, cwd) do
    with {:ok, path} <- native_session_path(session_key, cwd),
         {:ok, session} <- load_native_session(path) do
      settings = CodingAgent.SettingsManager.load(session.header.cwd)
      context = CodingAgent.SessionManager.build_session_context(session)
      model = durable_model(context.model, settings)
      messages = Persistence.restore_messages_from_session(session)

      ContextUsage.measure_durable(
        %{session_manager: session, model: model, settings_manager: settings},
        messages
      )
    end
  end

  defp load_native_session(path) do
    case CodingAgent.SessionManager.load_from_file(path) do
      {:error, :enoent} -> {:error, :session_not_found}
      result -> result
    end
  end

  # A model that is no longer registered still has history worth measuring;
  # its window is then reported as unknown.
  defp durable_model(model, settings) do
    ModelResolver.resolve_session_model(model, settings)
  rescue
    ArgumentError -> nil
  end

  @doc "Explicitly allocate a durable empty native session without entering a mode or sending a prompt."
  def session_create(session_key, cwd) do
    if LemonCore.SessionKey.agent_id(session_key) in [nil, ""] do
      {:error, :invalid_session_key}
    else
      :global.trans(
        {{__MODULE__, :native_session, session_key}, self()},
        fn ->
          case native_session_path(session_key, cwd) do
            {:ok, path} ->
              with {:ok, session} <- CodingAgent.SessionManager.load_from_file(path),
                   result when result in [:ok, {:error, :exists}] <-
                     register_native_index(session_key) do
                {:ok, %{"sessionId" => session.header.id, "created" => false}}
              end

            {:error, :session_not_found} ->
              if live_session(session_key) != nil do
                {:error, :busy}
              else
                case LemonCore.RunStore.fetch_session_index(session_key) do
                  {:ok, nil} ->
                    with {:ok, session} <- create_native_session(session_key, cwd) do
                      {:ok, %{"sessionId" => session.header.id, "created" => true}}
                    end

                  {:ok, _indexed_session} ->
                    {:error, :unsupported_session}

                  {:error, _} = error ->
                    error
                end
              end

            {:error, _} = error ->
              error
          end
        end,
        [node()],
        3
      )
      |> case do
        :aborted -> {:error, :busy}
        result -> result
      end
    end
  end

  @doc "Inspect, enter, or exit branch-aware native plan mode."
  def session_plan(session_key, cwd, action, opts) do
    case live_session(session_key) do
      nil ->
        :global.trans(
          {{__MODULE__, :native_session, session_key}, self()},
          fn ->
            case native_session_path(session_key, cwd) do
              {:ok, _path} ->
                mutate_native_session(
                  session_key,
                  cwd,
                  &CodingAgent.Session.plan(&1, action, opts),
                  fn session ->
                    with {:ok, plan, session} <- Planning.transition(session, action, opts) do
                      {:ok, plan, session}
                    end
                  end
                )

              {:error, :session_not_found} when action in [:status, :exit] ->
                {:ok, Planning.status(nil)}

              {:error, :session_not_found} when action == :enter ->
                with {:ok, session} <- create_native_session(session_key, cwd, :enter) do
                  plan = Planning.status(session)
                  {:ok, plan}
                end

              {:error, _} = error ->
                error
            end
          end,
          [node()],
          3
        )
        |> case do
          :aborted -> {:error, :busy}
          result -> result
        end

      pid ->
        CodingAgent.Session.plan(pid, action, opts)
    end
  end

  defp create_native_session(session_key, cwd, action \\ :status) do
    session = CodingAgent.SessionManager.new(cwd, session_key: session_key)

    # Resolve the initial planning role before publishing a resume token or
    # creating a journal. Invalid configuration leaves creation untouched.
    with {:ok, _plan, session} <- Planning.transition(session, action, []) do
      path = CodingAgent.SessionManager.session_file_path(cwd, session.header.id)
      session = CodingAgent.SessionManager.persist(session, path)
      :ok = CodingAgent.SessionManager.close(session)
      session = %{session | append_device: nil}

      with :ok <-
             LemonCore.ChatStateStore.put(session_key, %LemonCore.ChatState{
               last_engine: "lemon",
               last_resume_token: session.header.id,
               updated_at: System.system_time(:millisecond)
             }),
           :ok <- register_native_index(session_key) do
        {:ok, session}
      end
    end
  end

  defp register_native_index(session_key) do
    LemonCore.RunStore.create_session_index(
      session_key,
      LemonCore.SessionKey.agent_id(session_key) || "default",
      :control_plane
    )
  end

  defp native_session_opts(session_key, cwd, path) do
    agent_id = LemonCore.SessionKey.agent_id(session_key) || "default"
    opts = [cwd: cwd, session_file: path, session_key: session_key, agent_id: agent_id]

    case LemonCore.ProfileStore.get(agent_id) do
      {:ok, %{"canonicalSessionKey" => ^session_key, "paths" => %{"workspace" => workspace}}} ->
        Keyword.put(opts, :workspace_dir, workspace)

      _ ->
        opts
    end
  end

  def tool_policy(profile), do: CodingAgent.ToolPolicy.from_profile(profile)

  @doc "Resolve canonical persona instructions and policy without exposing product dependencies."
  def resolve_subagent(cwd, id) do
    case CodingAgent.Subagents.fetch(cwd, id) do
      {:ok, persona} ->
        {:ok,
         persona
         |> Map.take([:prompt, :model, :role])
         |> Map.put(:tool_policy, CodingAgent.Subagents.tool_policy(persona, nil))}

      {:error, _reason} ->
        {:error, :persona_unavailable}
    end
  end

  @doc "Display projection of the file slash commands discovered for `cwd`."
  def slash_commands(cwd) do
    cwd
    |> CodingAgent.Commands.list()
    |> Enum.map(&Map.take(&1, [:name, :description, :argument_hint]))
  end

  @doc "Prepare a local user-origin prompt without changing internal or named-node requests."
  def prepare_prompt(cwd, prompt, meta),
    do: CodingAgent.Commands.prepare_prompt(cwd, prompt, meta)

  defp ensure_idle(session_key) do
    case live_session(session_key) do
      nil ->
        :ok

      pid ->
        if CodingAgent.Session.get_state(pid).is_streaming, do: {:error, :busy}, else: :ok
    end
  end

  defp native_session_path(session_key, cwd) do
    case LemonCore.ChatStateStore.get(session_key) do
      state when is_map(state) ->
        engine = Map.get(state, :last_engine) || Map.get(state, "last_engine")
        token = Map.get(state, :last_resume_token) || Map.get(state, "last_resume_token")

        if engine == "lemon" and is_binary(token) and token != "" and
             Path.basename(token) == token do
          {:ok, Presentation.session_file_path(token, cwd)}
        else
          {:error, :unsupported_session}
        end

      nil ->
        {:error, :session_not_found}

      {:error, _} = error ->
        error
    end
  end

  defp live_session(session_key) do
    case live_sessions(session_key) do
      [pid] -> pid
      [] -> nil
      _unavailable_or_ambiguous -> exit(:unavailable)
    end
  end

  # Direct registrations predate native session metadata and support compaction
  # without the native state/recovery protocol. Never use them for root recovery.
  defp compact_sessions(session_key) do
    case live_sessions(session_key) do
      owners when is_list(owners) ->
        direct =
          if Process.whereis(CodingAgent.SessionRegistry) do
            CodingAgent.SessionRegistry
            |> Registry.lookup(session_key)
            |> Enum.reject(fn {_pid, metadata} ->
              is_map(metadata) and Map.has_key?(metadata, :session_key)
            end)
            |> Enum.map(fn {pid, _metadata} -> pid end)
          else
            []
          end

        Enum.uniq(owners ++ direct)

      {:error, :unavailable} = error ->
        error
    end
  end

  defp live_sessions(session_key) do
    session_key
    |> registered_sessions()
    |> Enum.reduce_while([], fn {native_id, pid}, owners ->
      case root_session_owner?(pid, native_id, session_key) do
        true -> {:cont, [pid | owners]}
        false -> {:cont, owners}
        {:error, :unavailable} = error -> {:halt, error}
      end
    end)
  end

  defp registered_sessions(session_key) do
    if Process.whereis(CodingAgent.SessionRegistry) do
      Registry.select(CodingAgent.SessionRegistry, [
        {{:"$1", :"$2", %{session_key: session_key}}, [], [{{:"$1", :"$2"}}]}
      ])
    else
      []
    end
  end

  # Task children share the routing key, but never the native owner. Journal
  # parentage does not identify children: a user fork is still a root session.
  defp root_session_owner?(pid, native_id, session_key) do
    case CodingAgent.Session.get_state(pid) do
      %{session_key: ^session_key, session_manager: %{header: %{id: ^native_id}}} = state ->
        state.task_child != true

      _ ->
        false
    end
  catch
    :exit, _ ->
      if Process.alive?(pid), do: {:error, :unavailable}, else: false
  end

  def background_start(prompt, opts), do: CodingAgent.BackgroundRun.start(prompt, opts)

  def background_list(opts) do
    opts
    |> normalize_background_list_opts()
    |> CodingAgent.BackgroundRun.list()
  end

  def background_list_scoped(session_key, opts) do
    opts
    |> normalize_background_list_opts()
    |> then(&CodingAgent.BackgroundRun.list_scoped(session_key, &1))
  end

  def background_status(id), do: CodingAgent.BackgroundRun.status(id)

  def background_status_scoped(id, session_key),
    do: CodingAgent.BackgroundRun.status_scoped(id, session_key)

  def background_result(id), do: CodingAgent.BackgroundRun.result(id)

  def background_result_scoped(id, session_key),
    do: CodingAgent.BackgroundRun.result_scoped(id, session_key)

  def background_cancel(id), do: CodingAgent.BackgroundRun.cancel(id)

  def background_cancel_scoped(id, session_key),
    do: CodingAgent.BackgroundRun.cancel_scoped(id, session_key)

  def side_query(source, question, opts), do: CodingAgent.SideQuery.ask(source, question, opts)

  defp normalize_background_list_opts(opts) do
    case Keyword.get(opts, :status) do
      status
      when status in ~w(queued running completed error lost killed cancelled tracking_lost) ->
        Keyword.put(opts, :status, String.to_existing_atom(status))

      _ ->
        Keyword.delete(opts, :status)
    end
  end
end
