defmodule LemonRouter.ResumeResolver do
  @moduledoc """
  Router-owned native resume resolution backed by `native_resume_contexts` in
  `LemonRuntime.DB`.
  """

  require Logger

  alias LemonCore.{
    ExecutionCommand,
    InvocationProof,
    MapHelpers,
    NativeSessionOwner,
    ResumeToken,
    Sqlite,
    Store
  }

  alias LemonRuntime.CoreDB

  @native_engine "lemon"
  @context_table :native_resume_contexts
  @type source :: :explicit | :auto | nil
  @type resolved ::
          {:ok, ResumeToken.t() | nil, source()}
          | {:error, {:unsupported_resume_engine, binary(), String.t()}}
          | {:error, :resume_unavailable}

  @spec resolve(
          ResumeToken.t() | map() | nil,
          binary() | nil,
          map(),
          map() | nil,
          Store.server(),
          binary() | nil
        ) :: resolved()
  def resolve(
        explicit_resume,
        session_key,
        meta \\ %{},
        tool_policy \\ nil,
        store \\ Store,
        run_id \\ nil
      ) do
    context = execution_context(meta, tool_policy, comparison_servers(meta, run_id))

    case normalize_explicit_resume(explicit_resume) do
      {:ok, resume} ->
        authorize_resume(resume, :explicit, session_key, context, meta, store)

      {:error, engine} ->
        {:error,
         {:unsupported_resume_engine, engine,
          "Top-level router resumes support only the native \"lemon\" engine. " <>
            "Use `lemon resume <id>` or omit the resume token."}}

      :none ->
        if disable_auto_resume?(meta) do
          {:ok, nil, nil}
        else
          resolve_auto_resume(session_key, context, meta, store)
        end
    end
  end

  defp resolve_auto_resume(session_key, context, meta, store) when is_binary(session_key) do
    with {:ok, state} <- fetch_chat_state(store, session_key) do
      case persisted_resume(state) do
        {:native, resume} ->
          authorize_resume(resume, :auto, session_key, context, meta, store)

        {:non_native, engine} ->
          Logger.warning(
            "Router ignored persisted non-native resume state session=#{inspect(session_key)} " <>
              "engine=#{inspect(engine)}"
          )

          {:ok, nil, nil}

        :none ->
          {:ok, nil, nil}
      end
    end
  end

  defp resolve_auto_resume(_session_key, _context, _meta, _store), do: {:ok, nil, nil}

  defp fetch_chat_state(store, session_key) do
    case LemonCore.ChatStateStore.fetch(store, session_key) do
      {:ok, state} -> {:ok, state}
      {:error, _reason} -> {:error, :resume_unavailable}
    end
  end

  @doc false
  def execution_context(%ExecutionCommand{} = request) do
    execution_context(
      request.meta || %{},
      request.tool_policy,
      InvocationProof.comparison_servers(request)
    )
  end

  defp execution_context(meta, tool_policy, servers) do
    {MapHelpers.get_key(meta, :invocation_context_key), tool_policy, servers,
     MapHelpers.get_key(meta, :memory_context_key),
     Map.get(meta, :memory_context_verified) == true, Map.get(meta, :shared_memory_grant) == true}
  end

  defp comparison_servers(meta, run_id) do
    if Map.get(meta, :invocation_proof_verified) == true do
      InvocationProof.comparison_servers(%{run_id: run_id, meta: meta})
    else
      Map.get(meta, :mcp_servers)
    end
  end

  @doc false
  @spec bind(ResumeToken.t(), ExecutionCommand.t(), Store.server()) :: :ok | {:error, term()}
  def bind(%ResumeToken{} = resume, %ExecutionCommand{} = request, store \\ Store) do
    key = {resume.engine, resume.value}
    digest = context_digest(execution_context(request))

    with :ok <- put_binding(store, key, digest) do
      bind_owner(store, resume, request.session_key)
    end
  end

  @doc false
  def bind_from_run(%ResumeToken{} = resume, run_id, session_key) do
    with {:ok, digest} <- fetch_context_digest(Store, {:run, run_id}),
         true <- is_binary(digest),
         :ok <- put_binding(Store, {resume.engine, resume.value}, digest) do
      bind_owner(Store, resume, session_key)
    else
      {:ok, nil} -> {:error, :missing_run_binding}
      false -> {:error, :invalid_run_binding}
      error -> error
    end
  end

  # Only native sessions are resumable, so only they carry an owner.
  defp bind_owner(store, %ResumeToken{engine: @native_engine} = resume, session_key)
       when is_binary(session_key) and session_key != "",
       do: NativeSessionOwner.bind(store, resume, session_key)

  defp bind_owner(_store, _resume, _session_key), do: :ok

  @doc false
  @spec bind_run(ExecutionCommand.t(), Store.server()) :: :ok | {:error, term()}
  def bind_run(%ExecutionCommand{} = request, store \\ Store) do
    put_binding(store, {:run, request.run_id}, context_digest(execution_context(request)))
  end

  defp put_binding(store, key, digest) do
    if CoreDB.default_db?(store) do
      put_binding_db(key, digest)
    else
      case Store.put_new(store, @context_table, key, digest, durable: true) do
        :ok -> :ok
        {:error, :exists} -> existing_binding_store(store, key, digest)
        {:error, _reason} = error -> error
      end
    end
  end

  defp put_binding_db(key, digest) do
    context_key = CoreDB.encode_json!(key)
    encoded_digest = Base.encode64(digest)
    now = System.system_time(:millisecond)

    CoreDB.write_durable(
      LemonRuntime.DB,
      fn conn ->
        case Sqlite.exec_changes(
               conn,
               """
               INSERT OR IGNORE INTO native_resume_contexts (context_key, digest, created_at_ms)
               VALUES (?1, ?2, ?3)
               """,
               [context_key, encoded_digest, now]
             ) do
          {:ok, 1} ->
            :ok

          {:ok, 0} ->
            case Sqlite.query_one(
                   conn,
                   "SELECT digest FROM native_resume_contexts WHERE context_key = ?1",
                   [context_key]
                 ) do
              {:ok, [^encoded_digest]} -> :ok
              {:ok, [_other]} -> {:error, :resume_context_conflict}
              {:ok, nil} -> {:error, :outcome_unknown}
              {:error, reason} -> {:error, reason}
            end

          {:error, reason} ->
            {:error, reason}
        end
      end,
      [:resume_context_conflict]
    )
  end

  @doc false
  def fetch_context(key, store \\ Store), do: fetch_context_digest(store, key)

  @doc false
  def delete_context(key, store \\ Store) do
    if CoreDB.default_db?(store) do
      CoreDB.exec(
        "DELETE FROM native_resume_contexts WHERE context_key = ?1",
        [CoreDB.encode_json!(key)]
      )
    else
      Store.delete(store, @context_table, key)
    end
  end

  @doc false
  def filter_history(history, meta, tool_policy, store \\ Store, run_id \\ nil) do
    context = execution_context(meta, tool_policy, comparison_servers(meta, run_id))
    digest = context_digest(context)
    legacy = legacy_unbound_context?(context, meta)

    if confirm_durable(store) == :ok do
      Enum.filter(history, fn {run_id, data} ->
        case fetch_context_digest(store, {:run, run_id}) do
          {:ok, ^digest} -> true
          {:ok, nil} -> legacy and legacy_summary?(data)
          _ -> false
        end
      end)
    else
      []
    end
  end

  defp fetch_context_digest(store, key) do
    if CoreDB.default_db?(store) do
      case CoreDB.query_one(
             "SELECT digest FROM native_resume_contexts WHERE context_key = ?1",
             [CoreDB.encode_json!(key)]
           ) do
        {:ok, nil} ->
          {:ok, nil}

        {:ok, [encoded]} when is_binary(encoded) ->
          case Base.decode64(encoded) do
            {:ok, bytes} -> {:ok, bytes}
            :error -> {:ok, encoded}
          end

        {:error, _} ->
          {:error, :store_unavailable}
      end
    else
      Store.fetch(store, @context_table, key)
    end
  end

  defp confirm_durable(store) do
    if CoreDB.default_db?(store), do: CoreDB.confirm_durable(), else: Store.confirm_durable(store)
  end

  defp existing_binding_store(store, key, digest) do
    case Store.fetch(store, @context_table, key) do
      {:ok, ^digest} -> Store.confirm_durable(store)
      {:ok, _other} -> {:error, :resume_context_conflict}
      {:error, _reason} = error -> error
    end
  end

  defp authorize_resume(resume, source, session_key, context, meta, store) do
    digest = context_digest(context)

    case owner_admits(store, resume, session_key, meta) do
      :ok -> authorize_context(resume, source, digest, context, meta, store)
      :denied -> {:ok, nil, nil}
      {:error, _reason} -> {:error, :resume_unavailable}
    end
  end

  defp authorize_context(resume, source, digest, context, meta, store) do
    case fetch_context_digest(store, {resume.engine, resume.value}) do
      {:ok, ^digest} ->
        if confirm_durable(store) == :ok,
          do: {:ok, resume, source},
          else: {:error, :resume_unavailable}

      {:ok, nil} ->
        if legacy_unbound_context?(context, meta),
          do: {:ok, resume, source},
          else: {:ok, nil, nil}

      # A different context starts a new journal without deleting the old one.
      {:ok, _other_digest} ->
        {:ok, nil, nil}

      {:error, _reason} ->
        {:error, :resume_unavailable}
    end
  end

  defp owner_admits(store, resume, session_key, meta) do
    case NativeSessionOwner.fetch(store, resume) do
      {:ok, nil} ->
        if channel_principal?(meta), do: :denied, else: :ok

      {:ok, ^session_key} ->
        case confirm_durable(store) do
          :ok -> :ok
          {:error, _} = error -> error
          other -> {:error, other}
        end

      {:ok, _other_owner} ->
        :denied

      {:error, _reason} = error ->
        error
    end
  end

  defp channel_principal?(meta) when is_map(meta),
    do: is_map(MapHelpers.get_key(meta, :channel_identity))

  defp channel_principal?(_meta), do: false

  defp legacy_unbound_context?({nil, _tool_policy, nil, nil, false, false}, meta) do
    Map.get(meta, :resume_policy_override) != true
  end

  defp legacy_unbound_context?(_context, _meta), do: false

  defp legacy_summary?(data) do
    summary = MapHelpers.get_key(data, :summary) || %{}
    meta = MapHelpers.get_key(summary, :meta) || %{}
    legacy_unbound_context?(execution_context(meta, nil, Map.get(meta, :mcp_servers)), meta)
  end

  defp context_digest(context) do
    CoreDB.term_digest(context)
  end

  defp persisted_resume(state) when is_map(state) do
    case {fetch(state, :last_engine), fetch(state, :last_resume_token)} do
      {engine, token} when is_binary(engine) and is_binary(token) ->
        case normalize_engine(engine) do
          @native_engine -> {:native, %ResumeToken{engine: @native_engine, value: token}}
          nil -> :none
          other -> {:non_native, other}
        end

      _ ->
        :none
    end
  end

  defp persisted_resume(_), do: :none

  defp normalize_explicit_resume(%ResumeToken{engine: engine, value: value}),
    do: normalize_explicit_token(engine, value)

  defp normalize_explicit_resume(%{engine: engine, value: value}),
    do: normalize_explicit_token(engine, value)

  defp normalize_explicit_resume(%{"engine" => engine, "value" => value}),
    do: normalize_explicit_token(engine, value)

  defp normalize_explicit_resume(_), do: :none

  defp normalize_explicit_token(engine, value) when is_binary(engine) do
    case normalize_engine(engine) do
      @native_engine when is_binary(value) ->
        {:ok, %ResumeToken{engine: @native_engine, value: value}}

      @native_engine ->
        :none

      nil ->
        :none

      other ->
        {:error, other}
    end
  end

  defp normalize_explicit_token(_engine, _value), do: :none

  defp normalize_engine(engine) when is_binary(engine) do
    case String.trim(engine) do
      "" -> nil
      normalized -> normalized
    end
  end

  defp disable_auto_resume?(meta) when is_map(meta) do
    fetch(meta, :disable_auto_resume) == true
  end

  defp fetch(map, key) when is_map(map) and is_atom(key) do
    Map.get(map, key) || Map.get(map, Atom.to_string(key))
  end
end
