defmodule CodingAgent.ExecutionNode.Worker.Request do
  @moduledoc """
  Invocation request decoding, capability/policy restriction, and destination
  memory snapshot extraction for `CodingAgent.ExecutionNode.Worker`.
  """

  alias CodingAgent.ExecutionNode.{BotFolder, Codec}
  alias CodingAgent.ExecutionNode.Worker.{Connection, Protocol}
  alias CodingAgent.Executor.RemoteRequestCodec
  alias LemonCore.{ExecutionCommand, ExecutionContext, ToolPolicy}
  alias LemonMemory.{ContextScope, Document, Ingest, Project}

  @spec execution_request(map(), struct(), String.t()) ::
          {:ok, ExecutionCommand.t(), map()} | {:error, term()}
  def execution_request(args, state, invoke_id) when is_map(args) do
    version = value(args, "version")
    prompt = value(args, "prompt")
    requested_cwd = value(args, "cwd")
    run_id = optional_string(value(args, "runId")) || "node:#{invoke_id}"
    # The server admitted the run under exactly this key; never rebuild it.
    session_key =
      case value(args, "sessionKey") do
        key when is_binary(key) and key != "" -> key
        _ -> "node:#{state.name}:#{run_id}"
      end

    with :ok <- validate_version(version),
         {:ok, images} <-
           LemonAi.ImageInputs.validate(Map.get(args, "images", Map.get(args, :images, []))),
         {:ok, prompt} <- invocation_prompt(prompt, images),
         {:ok, meta} <-
           args |> value("meta") |> normalize_meta() |> normalize_invocation_proof(run_id),
         :ok <- RemoteRequestCodec.validate_project_memory_capture(meta),
         {:ok, cwd, folder_opts} <-
           invocation_directory(value(args, "cwdMode"), requested_cwd, meta, state.default_cwd),
         {:ok, execution_context} <- ExecutionContext.decode(value(args, "executionContext")),
         :ok <- validate_context_run_id(execution_context, run_id),
         {:ok, execution_context} <-
           ExecutionContext.restrict_capabilities(
             execution_context,
             state.services.execution_capabilities
           ),
         {:ok, execution_context} <- ExecutionContext.bind_workspace(execution_context, cwd),
         {:ok, requested_policy} <-
           ToolPolicy.resolve(value(args, "toolPolicy"), execution_context.tool_policy),
         {:ok, policy} <- ToolPolicy.restrict(execution_context.tool_policy, requested_policy),
         {:ok, execution_context} <-
           ExecutionContext.validate(%{execution_context | tool_policy: policy}) do
      request = %ExecutionCommand{
        run_id: run_id,
        session_key: session_key,
        prompt: prompt,
        images: images,
        cwd: cwd,
        resume: normalize_resume(value(args, "resume")),
        lane: value(args, "lane"),
        tool_policy: ToolPolicy.to_map(policy),
        execution_context: execution_context,
        meta: meta
      }

      {:ok, request, Map.merge(%{cwd: cwd, run_id: run_id}, folder_opts)}
    end
  end

  # Only original admitted request ownership can stamp destination-local memory.
  # Provider/completion metadata and MCP configuration are never part of this snapshot.
  def memory_snapshot(%ExecutionCommand{} = request) do
    meta =
      Map.take(
        request.meta || %{},
        [:profile_id, :invocation_context_key, :memory_context_key, :memory_context_verified]
      )

    agent =
      case Map.fetch(request.meta || %{}, :agent_id) do
        {:ok, canonical} -> canonical
        :error -> LemonCore.SessionKey.agent_id(request.session_key)
      end

    with {:ok, {:private, _key}} <- ContextScope.scope(meta),
         true <- is_binary(agent) and byte_size(agent) in 1..64 and String.valid?(agent),
         {:ok, meta} <- memory_home(meta) do
      %{
        run_id: request.run_id,
        session_key: request.session_key,
        agent_id: agent,
        cwd: request.cwd,
        workspace_key: request.cwd,
        prompt: Document.summary_text(request.prompt),
        meta: meta,
        started_at: System.system_time(:millisecond)
      }
    else
      _ -> nil
    end
  end

  def record_memory_completion(_state, %{memory_snapshot: nil}, _answer, _completed), do: :ok

  def record_memory_completion(state, %{memory_snapshot: snapshot}, answer, completed) do
    outcome =
      LemonCore.RunOutcome.infer(%{
        completed: %{ok: completed.ok == true, answer: answer, error: completed.error}
      })

    summary =
      snapshot
      |> Map.drop([:run_id, :started_at])
      |> Map.put(:outcome, outcome)
      |> Map.put(:completed, %{ok: completed.ok == true, answer: Document.summary_text(answer)})

    Ingest.ingest(
      state.services.memory_ingest_server,
      snapshot.run_id,
      %{events: [], started_at: snapshot.started_at},
      summary
    )
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  def normalize_completed_meta(meta) when is_map(meta), do: Codec.json_safe(meta)
  def normalize_completed_meta(_), do: nil

  defp memory_home(meta) do
    # Bind this destination's canonical home at admission, not later from mutable
    # completion metadata or an application path change while ingest is queued.
    meta = Project.history_metadata(meta)
    if is_binary(meta["home_digest"]), do: {:ok, meta}, else: {:error, :invalid_memory_home}
  end

  defp invocation_directory(nil, requested_cwd, _meta, default_cwd) do
    with {:ok, cwd} <- invocation_cwd(requested_cwd, default_cwd),
         do: {:ok, cwd, %{}}
  end

  defp invocation_directory("profile_files", nil, meta, default_cwd) do
    with {:ok, cwd} <-
           BotFolder.ensure(meta[:profile_id] || meta["profile_id"]) do
      {:ok, cwd, %{bot_folder_root: cwd, config_cwd: default_cwd}}
    end
  end

  defp invocation_directory(_, _, _, _), do: {:error, :invalid_cwd}

  defp validate_version(version) do
    if version == Protocol.execution_protocol_version(),
      do: :ok,
      else: {:error, :unsupported_protocol_version}
  end

  defp invocation_cwd(nil, default_cwd), do: Connection.existing_directory(default_cwd)
  defp invocation_cwd("", _default_cwd), do: {:error, :invalid_cwd}

  defp invocation_cwd(cwd, default_cwd) when is_binary(cwd) do
    cwd =
      case Path.type(cwd) do
        :absolute -> cwd
        _ -> Path.expand(cwd, default_cwd)
      end

    Connection.existing_directory(cwd)
  end

  defp invocation_cwd(_cwd, _default_cwd), do: {:error, :invalid_cwd}

  defp optional_string(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp optional_string(_), do: nil

  defp invocation_prompt(prompt, []) do
    Connection.nonempty(prompt, :missing_prompt)
  end

  defp invocation_prompt(nil, [_ | _]), do: {:ok, ""}

  defp invocation_prompt(prompt, [_ | _]) when is_binary(prompt),
    do: {:ok, String.trim(prompt)}

  defp invocation_prompt(_prompt, _images), do: {:error, :invalid_prompt}

  defp normalize_resume(%{"engine" => engine, "value" => value})
       when is_binary(engine) and is_binary(value),
       do: %{engine: engine, value: value}

  defp normalize_resume(_), do: nil

  defp normalize_meta(meta) when is_map(meta) do
    meta
    |> Map.delete("node")
    |> Map.delete(:node)
    |> atomize_known_keys([
      :model,
      :model_explicit,
      :project_memory_capture,
      :thinking_level,
      :system_prompt,
      :agent_id,
      :profile_id,
      :invocation_context_key,
      :memory_context_key,
      :memory_context_verified,
      :shared_memory_grant,
      :resume_source,
      :acp_session_id,
      :acp_client_terminal,
      :acp_client_fs_read_text_file,
      :acp_client_fs_write_text_file,
      :async_followups,
      :invocation_context_key,
      :memory_context_key,
      :memory_context_verified,
      :shared_memory_grant,
      :invocation_proof,
      :invocation_proof_verified,
      :native_lineage_handle,
      :native_lineage_run_id,
      :profile_id,
      :profile_instructions,
      :mcp_servers
    ])
    |> normalize_thinking_level()
    |> normalize_resume_source()
  end

  defp normalize_meta(_), do: %{}

  defp normalize_invocation_proof(meta, run_id) do
    if Map.get(meta, :invocation_proof_verified) == true do
      fields = [
        run_id: "runId",
        server_name: "serverName",
        server_url: "serverUrl",
        header_name: "headerName",
        secret_name: "secretName"
      ]

      proof = Map.get(meta, :invocation_proof)

      descriptor =
        if is_map(proof) and map_size(proof) == 5 and
             Enum.all?(fields, fn {key, _} ->
               Map.has_key?(proof, key) != Map.has_key?(proof, Atom.to_string(key))
             end) do
          Map.new(fields, fn {key, wire} ->
            {wire, Map.get(proof, key, Map.get(proof, Atom.to_string(key)))}
          end)
        end

      with true <- Map.get(meta, :memory_context_verified) == true,
           key when is_binary(key) and key != "" <- Map.get(meta, :invocation_context_key),
           :ok <- LemonCore.RunRequest.validate_invocation_context_key(key),
           memory_key when is_binary(memory_key) and memory_key != "" <-
             Map.get(meta, :memory_context_key),
           :ok <- LemonCore.RunRequest.validate_invocation_context_key(memory_key),
           {:ok, record} <-
             LemonCore.InvocationProof.validate(descriptor, run_id, meta[:mcp_servers]) do
        {:ok,
         meta |> Map.put(:invocation_proof, record) |> Map.put(:invocation_proof_verified, true)}
      else
        _ -> {:error, :invalid_invocation_proof}
      end
    else
      {:ok, meta}
    end
  end

  defp normalize_thinking_level(meta) do
    allowed = %{
      "off" => :off,
      "minimal" => :minimal,
      "low" => :low,
      "medium" => :medium,
      "high" => :high,
      "xhigh" => :xhigh,
      "auto" => :auto
    }

    case meta[:thinking_level] do
      value when is_binary(value) -> Map.put(meta, :thinking_level, Map.get(allowed, value))
      _ -> meta
    end
  end

  defp normalize_resume_source(meta) do
    case meta[:resume_source] do
      "auto" -> Map.put(meta, :resume_source, :auto)
      "explicit" -> Map.put(meta, :resume_source, :explicit)
      _ -> meta
    end
  end

  defp validate_context_run_id(%ExecutionContext{run_id: run_id}, run_id), do: :ok

  defp validate_context_run_id(_context, _run_id),
    do: {:error, :execution_context_run_id_mismatch}

  defp atomize_known_keys(map, keys) do
    Enum.reduce(keys, map, fn key, acc ->
      string_key = Atom.to_string(key)

      cond do
        Map.has_key?(acc, key) ->
          Map.delete(acc, string_key)

        Map.has_key?(acc, string_key) ->
          {value, acc} = Map.pop(acc, string_key)
          Map.put(acc, key, value)

        true ->
          acc
      end
    end)
  end

  defp value(map, key) when is_map(map) do
    case Map.fetch(map, key_atom(key)) do
      {:ok, canonical} -> canonical
      :error -> Map.get(map, key)
    end
  end

  defp key_atom("version"), do: :version
  defp key_atom("runId"), do: :run_id
  defp key_atom("sessionKey"), do: :session_key
  defp key_atom("prompt"), do: :prompt
  defp key_atom("images"), do: :images
  defp key_atom("cwd"), do: :cwd
  defp key_atom("cwdMode"), do: :cwd_mode
  defp key_atom("resume"), do: :resume
  defp key_atom("lane"), do: :lane
  defp key_atom("toolPolicy"), do: :tool_policy
  defp key_atom("executionContext"), do: :execution_context
  defp key_atom("meta"), do: :meta
end
