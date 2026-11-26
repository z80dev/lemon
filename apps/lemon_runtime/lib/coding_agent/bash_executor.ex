defmodule CodingAgent.BashExecutor do
  @moduledoc """
  Handles streaming shell command execution with output sanitization,
  truncation, and abort signal support. The shell runs as leader of its own
  process group (an Erlang Port child is a group leader). A one-shot
  `CodingAgent.ProcessSession` owns the Port and stops the whole group if the
  tool worker exits. Abort and timeout use the same group termination path.
  Descendants reparented to init remain covered; escaped sessions are unsupported.
  UTF-8 is decoded across stream chunks; invalid bytes do not discard later
  output. Large output is archived privately, and only bounded head and tail
  windows are read back into memory when execution completes.
  """

  alias LemonAgent.AbortSignal

  defmodule Result do
    @moduledoc """
    Result struct for bash command execution.
    """
    defstruct [
      :output,
      :exit_code,
      :cancelled,
      :truncated,
      :full_output_path,
      :stdout,
      :stderr,
      timed_out: false,
      pty_fallback: false,
      terminal_id: nil,
      client_output_truncated: false
    ]

    @type t :: %__MODULE__{
            output: String.t() | nil,
            exit_code: integer() | nil,
            cancelled: boolean(),
            truncated: boolean(),
            full_output_path: String.t() | nil,
            stdout: String.t() | nil,
            stderr: String.t() | nil,
            timed_out: boolean(),
            pty_fallback: boolean(),
            terminal_id: String.t() | nil,
            client_output_truncated: boolean()
          }
  end

  @default_max_bytes 50_000
  # Tool calls should not time out by default. Callers can pass `timeout: ms`
  # explicitly (or abort via AbortSignal).
  @default_timeout :infinity
  @default_max_lines 2000

  # ANSI escape sequence pattern
  @ansi_regex ~r/\e\[[0-9;]*[a-zA-Z]/

  @doc """
  Execute a shell command with streaming output support.

  ## Options

    * `:on_chunk` - Callback function `fn(chunk :: String.t()) -> :ok` called for each output chunk
    * `:signal` - Abort signal reference (check with `AbortSignal.aborted?/1`)
    * `:timeout` - Timeout in milliseconds, or `:infinity` for no timeout (default: #{@default_timeout})
    * `:max_bytes` - Maximum output bytes before truncation (default: #{@default_max_bytes})
    * `:pty` - When `true`, run the command in a pseudo-terminal (default: `false`)
    * `:env` - Extra environment variables (`%{name => value}`) layered over the
      inherited environment (default: `%{}`)
    * `:capture_streams` - Use the private Python3 relay for authentic bounded
      stdout/stderr on local non-PTY calls. Missing Python returns
      `{:error, :python3_unavailable}` before anything is spawned.

  ## Returns

    * `{:ok, Result.t()}` on success (including non-zero exit codes)
    * `{:error, term()}` on execution failure

  """
  @spec execute(command :: String.t(), cwd :: String.t(), opts :: keyword()) ::
          {:ok, Result.t()} | {:error, term()}
  def execute(command, cwd, opts \\ []) do
    capture_streams =
      Keyword.get(opts, :capture_streams, false) and not Keyword.get(opts, :pty, false)

    python = if capture_streams, do: System.find_executable("python3")

    if capture_streams and is_nil(python),
      do: {:error, :python3_unavailable},
      else: do_execute(command, cwd, opts, capture_streams, python)
  end

  defp do_execute(command, cwd, opts, capture_streams, python) do
    on_chunk = Keyword.get(opts, :on_chunk)
    signal = Keyword.get(opts, :signal)
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    max_bytes = Keyword.get(opts, :max_bytes, @default_max_bytes)
    use_pty = Keyword.get(opts, :pty, false)
    env = Keyword.get(opts, :env, %{})

    # Threshold for writing to temp file (2x max_bytes)
    temp_file_threshold = max_bytes * 2

    {shell_path, shell_args} = get_shell_config()

    command = wrap_command_with_cwd(command, cwd)

    {spawn_path, spawn_args, pty_fallback} =
      if use_pty do
        wrap_with_pty(shell_path, shell_args, command)
      else
        {shell_path, shell_args ++ [command], false}
      end

    {spawn_path, spawn_args} =
      if capture_streams do
        relay = Application.app_dir(:lemon_runtime, "priv/bash_stream_relay.py")
        {python, ["-u", relay, spawn_path | spawn_args]}
      else
        {spawn_path, spawn_args}
      end

    port_opts =
      [
        :stream,
        :binary,
        :exit_status,
        :use_stdio,
        :stderr_to_stdout,
        {:args, spawn_args}
      ] ++ port_env(env)

    AbortSignal.subscribe(signal)

    try do
      {port, _os_pid, owner} =
        CodingAgent.ProcessSession.start_oneshot(spawn_path, port_opts, use_pty)

      try do
        # Set up timeout (optional). `Process.send_after/3` requires an integer timeout.
        timeout_ref =
          case timeout do
            :infinity ->
              nil

            nil ->
              nil

            ms when is_integer(ms) and ms > 0 ->
              Process.send_after(self(), {:timeout, port}, ms)

            _ ->
              nil
          end

        state = %{
          port: port,
          owner: owner,
          signal: signal,
          on_chunk: on_chunk,
          max_bytes: max_bytes,
          pty_fallback: pty_fallback,
          temp_file_threshold: temp_file_threshold,
          output_buffer: [],
          utf8_tail: "",
          total_bytes: 0,
          temp_file: nil,
          temp_file_path: nil,
          cancelled: false,
          exit_code: nil,
          timeout_ref: timeout_ref,
          capture_streams: capture_streams,
          relay_buffer: "",
          relay_exit: nil,
          stdout: "",
          stderr: ""
        }

        result =
          if AbortSignal.aborted?(signal), do: handle_abort(state), else: collect_output(state)

        # Cancel timeout if still pending
        if timeout_ref, do: Process.cancel_timer(timeout_ref)

        {:ok, result}
      after
        CodingAgent.ProcessSession.stop_oneshot(owner)
      end
    rescue
      e -> {:error, e}
    catch
      :exit, reason -> {:error, {:exit, reason}}
    after
      AbortSignal.unsubscribe(signal)
    end
  end

  defp collect_output(state) do
    receive do
      {port, {:data, data}} when port == state.port ->
        # Buffer the chunk before honoring an abort so output that raced the
        # abort is still part of the partial result.
        state = receive_chunk(state, data)

        if state.signal && AbortSignal.aborted?(state.signal) do
          handle_abort(state)
        else
          collect_output(state)
        end

      {port, {:exit_status, status}} when port == state.port ->
        finalize_result(%{state | exit_code: status})

      {:timeout, port} when port == state.port ->
        handle_timeout(state)

      {:lemon_abort, signal, _kind} when signal == state.signal ->
        handle_abort(state)

      _other ->
        collect_output(state)
    end
  end

  defp receive_chunk(%{capture_streams: false} = state, data), do: buffer_chunk(state, data)

  defp receive_chunk(state, data) do
    frames = String.split(state.relay_buffer <> data, "\n")
    state = %{state | relay_buffer: List.last(frames)}

    frames
    |> Enum.drop(-1)
    |> Enum.reduce(state, fn frame, state ->
      case Jason.decode!(frame) do
        %{"stream" => stream, "data" => text} when stream in ["stdout", "stderr"] ->
          key = if stream == "stdout", do: :stdout, else: :stderr
          text = sanitize_output(text)
          remaining = max(state.max_bytes - byte_size(Map.fetch!(state, key)), 0)
          kept = LemonAi.Text.truncate_bytes_utf8(text, remaining, marker: "")
          state = Map.update!(state, key, &(&1 <> kept))
          buffer_chunk(state, text)

        %{"exit_code" => code} when is_integer(code) ->
          %{state | relay_exit: code}
      end
    end)
  end

  defp buffer_chunk(state, data) do
    {decoded, tail} = decode_utf8(state.utf8_tail <> data, [])
    state = %{state | utf8_tail: tail}
    sanitized = sanitize_output(decoded)

    # Call chunk callback if provided
    if state.on_chunk, do: state.on_chunk.(sanitized)

    new_total = state.total_bytes + byte_size(sanitized)

    cond do
      new_total > state.temp_file_threshold && is_nil(state.temp_file) ->
        # Start writing to temp file
        path = generate_temp_path()
        {:ok, file} = File.open(path, [:write, :binary, :exclusive])
        File.chmod!(path, 0o600)

        # Write existing buffer to file
        existing_content = IO.iodata_to_binary(Enum.reverse(state.output_buffer))
        IO.binwrite(file, existing_content)
        IO.binwrite(file, sanitized)

        %{
          state
          | temp_file: file,
            temp_file_path: path,
            output_buffer: [],
            total_bytes: new_total
        }

      state.temp_file ->
        # Continue writing to temp file
        IO.binwrite(state.temp_file, sanitized)
        %{state | total_bytes: new_total}

      true ->
        # Buffer in memory
        %{state | output_buffer: [sanitized | state.output_buffer], total_bytes: new_total}
    end
  end

  defp handle_abort(state) do
    state = stop_process(state)
    finalize_result(%{state | cancelled: true, exit_code: nil})
  end

  defp handle_timeout(state) do
    state = stop_process(state)
    result = finalize_result(%{state | cancelled: true, exit_code: nil})
    %Result{result | timed_out: true}
  end

  # Kill the process tree, keep any output already delivered to the mailbox
  # (partial output is part of an aborted/timed-out result), then close the port.
  defp stop_process(state) do
    CodingAgent.ProcessSession.stop_oneshot(state.owner)
    drain_output(state)
  end

  defp drain_output(%{port: port} = state) do
    receive do
      {^port, {:data, data}} -> drain_output(receive_chunk(state, data))
    after
      0 -> state
    end
  end

  # Wrap a command to run inside a pseudo-terminal using the `script` utility.
  # On macOS, `script -q /dev/null <shell> -c <cmd>` allocates a PTY.
  # On Linux, `script -qc <cmd> /dev/null` does the same.
  defp wrap_with_pty(shell_path, shell_args, command) do
    script_path = System.find_executable("script")

    if script_path do
      case :os.type() do
        {:unix, :darwin} ->
          # macOS: script -q /dev/null <shell> -c <command>
          {script_path, ["-q", "/dev/null", shell_path] ++ shell_args ++ [command], false}

        {:unix, _} ->
          # Linux: script -qc '<shell> -c <command>' /dev/null
          inner = Enum.join([shell_path] ++ shell_args ++ [shell_escape(command)], " ")
          {script_path, ["-qc", inner, "/dev/null"], false}

        _ ->
          # Fallback: no PTY wrapping available
          {shell_path, shell_args ++ [command], true}
      end
    else
      # script not available, fall back to normal execution
      {shell_path, shell_args ++ [command], true}
    end
  end

  defp wrap_command_with_cwd(command, cwd) when is_binary(cwd) and cwd != "" do
    if String.trim(command) == "" do
      "cd #{shell_escape(cwd)}"
    else
      "cd #{shell_escape(cwd)} && #{command}"
    end
  end

  defp wrap_command_with_cwd(command, _cwd), do: command

  @doc false
  def shell_escape(path) do
    "'" <> String.replace(path, "'", "'\"'\"'") <> "'"
  end

  defp port_env(env), do: [{:env, LemonCore.ChildEnv.port_env(env)}]

  defp finalize_result(state) do
    state = if state.utf8_tail == "", do: state, else: buffer_chunk(%{state | utf8_tail: ""}, "�")
    # Close temp file if open
    if state.temp_file do
      File.close(state.temp_file)
    end

    # A spilled command may have emitted gigabytes. Read bounded windows only;
    # the full stream stays in the retrievable artifact, not in BEAM memory.
    full_output =
      if state.temp_file_path do
        read_output_tail(state.temp_file_path, state.max_bytes)
      else
        IO.iodata_to_binary(Enum.reverse(state.output_buffer))
      end

    was_truncated =
      state.total_bytes > state.max_bytes or
        length(:binary.matches(full_output, "\n")) >= @default_max_lines

    output =
      if was_truncated,
        do: head_tail_output(state, full_output),
        else: full_output

    # Determine full_output_path
    full_output_path =
      cond do
        was_truncated && state.temp_file_path ->
          # Already have temp file
          state.temp_file_path

        was_truncated ->
          # Need to create temp file for full output
          path = generate_temp_path()
          File.write!(path, full_output, [:exclusive])
          File.chmod!(path, 0o600)
          path

        true ->
          # Not truncated, cleanup temp file if exists
          if state.temp_file_path, do: File.rm(state.temp_file_path)
          nil
      end

    %Result{
      output: output,
      exit_code:
        if(state.capture_streams and not state.cancelled,
          do: state.relay_exit,
          else: state.exit_code
        ),
      stdout: if(state.capture_streams, do: state.stdout),
      stderr: if(state.capture_streams, do: state.stderr),
      cancelled: state.cancelled,
      truncated: was_truncated,
      pty_fallback: state.pty_fallback,
      full_output_path: full_output_path
    }
  end

  @doc false
  def captured_result(path, exit_code, cancelled) when is_binary(path) do
    buffered = path |> read_output_tail(@default_max_bytes) |> sanitize_output()
    size = File.stat!(path).size

    truncated =
      size > @default_max_bytes or
        length(:binary.matches(buffered, "\n")) >= @default_max_lines

    state = %{temp_file_path: path, max_bytes: @default_max_bytes, total_bytes: size}

    output =
      if truncated,
        do: state |> head_tail_output(buffered) |> sanitize_output(),
        else: buffered

    %Result{
      output: output,
      exit_code: exit_code,
      cancelled: cancelled,
      truncated: truncated,
      full_output_path: if(truncated, do: path)
    }
  end

  defp head_tail_output(state, buffered) do
    head_bytes = min(20 * 1024, div(state.max_bytes, 2))
    tail_bytes = state.max_bytes - head_bytes
    head_lines = div(@default_max_lines * 2, 5)

    head =
      if state.temp_file_path do
        {:ok, bytes} =
          File.open(state.temp_file_path, [:read, :binary], &IO.binread(&1, head_bytes))

        if bytes == :eof, do: "", else: LemonAi.Text.trim_to_valid_utf8(bytes)
      else
        LemonAi.Text.truncate_bytes_utf8(buffered, head_bytes, marker: "")
      end

    head = head |> String.split("\n") |> Enum.take(head_lines) |> Enum.join("\n")

    {tail, _truncated, _info} =
      truncate_tail(buffered,
        max_bytes: tail_bytes,
        max_lines: @default_max_lines - head_lines,
        notice: ""
      )

    tail = trim_utf8_start(tail)
    omitted = state.total_bytes - byte_size(head) - byte_size(tail)

    head <>
      "\n[Output truncated. #{omitted} bytes elided; showing head and tail, up to #{@default_max_lines} lines]\n" <>
      tail
  end

  defp read_output_tail(path, max_bytes) do
    {:ok, output} =
      File.open(path, [:read, :binary], fn file ->
        {:ok, size} = :file.position(file, :eof)
        {:ok, _} = :file.position(file, max(size - max_bytes, 0))

        case IO.binread(file, max_bytes) do
          :eof -> ""
          bytes -> trim_utf8_start(bytes)
        end
      end)

    output
  end

  # A byte-based tail may begin within a UTF-8 codepoint; discard only its
  # continuation bytes, leaving the remainder byte-faithful.
  defp trim_utf8_start(<<byte, rest::binary>>) when byte in 0x80..0xBF,
    do: trim_utf8_start(rest)

  defp trim_utf8_start(bytes), do: bytes

  @doc """
  Sanitize output by removing ANSI codes and non-printable characters.
  """
  @spec sanitize_output(data :: binary()) :: String.t()
  def sanitize_output(data) when is_binary(data) do
    {decoded, tail} = decode_utf8(data, [])
    text = if tail == "", do: decoded, else: decoded <> "�"

    text
    # Strip ANSI escape codes
    |> String.replace(@ansi_regex, "")
    # Remove binary garbage (keep printable chars plus tab, newline, carriage return)
    |> String.replace(~r/[^\x09\x0A\x0D\x20-\x7E\x80-\xFF]/, "")
    # Normalize line endings (remove \r)
    |> String.replace("\r\n", "\n")
    |> String.replace("\r", "")
  end

  defp decode_utf8(data, acc) do
    case :unicode.characters_to_binary(data, :utf8, :utf8) do
      text when is_binary(text) ->
        {IO.iodata_to_binary(Enum.reverse([text | acc])), ""}

      {:incomplete, valid, tail} ->
        {IO.iodata_to_binary(Enum.reverse([valid | acc])), tail}

      {:error, valid, <<_invalid, rest::binary>>} ->
        decode_utf8(rest, ["�", valid | acc])
    end
  end

  @doc """
  Truncate content to keep the last N lines/bytes.

  ## Options

    * `:max_bytes` - Maximum bytes to keep (default: #{@default_max_bytes})
    * `:max_lines` - Maximum lines to keep (default: #{@default_max_lines})

  ## Returns

  A tuple of `{truncated_content, was_truncated, info}` where info contains:

    * `:total_lines` - Original total line count
    * `:total_bytes` - Original total byte count
    * `:output_lines` - Lines in truncated output
    * `:output_bytes` - Bytes in truncated output

  """
  @spec truncate_tail(content :: String.t(), opts :: keyword()) ::
          {truncated_content :: String.t(), was_truncated :: boolean(), info :: map()}
  def truncate_tail(content, opts \\ []) do
    opts =
      opts
      |> Keyword.put_new(:max_bytes, @default_max_bytes)
      |> Keyword.put_new(:max_lines, @default_max_lines)

    LemonAi.Text.truncate_tail(content, opts)
  end

  @doc """
  Get the shell configuration for the current platform.

  Returns `{shell_path, args}` where args are the arguments to pass
  before the command (typically `["-c"]`).
  """
  @spec get_shell_config() :: {shell_path :: String.t(), args :: [String.t()]}
  def get_shell_config do
    case :os.type() do
      {:unix, _} ->
        cond do
          File.exists?("/bin/bash") ->
            {"/bin/bash", ["-c"]}

          File.exists?("/bin/sh") ->
            {"/bin/sh", ["-c"]}

          true ->
            # Try to find bash in PATH
            case System.find_executable("bash") do
              nil -> {System.find_executable("sh") || "/bin/sh", ["-c"]}
              path -> {path, ["-c"]}
            end
        end

      {:win32, _} ->
        # Try to find Git Bash first
        git_bash_paths = [
          "C:\\Program Files\\Git\\bin\\bash.exe",
          "C:\\Program Files (x86)\\Git\\bin\\bash.exe"
        ]

        case Enum.find(git_bash_paths, &File.exists?/1) do
          nil ->
            # Fall back to cmd.exe
            {System.find_executable("cmd.exe") || "cmd.exe", ["/C"]}

          path ->
            {path, ["-c"]}
        end
    end
  end

  # Generate a unique temp file path
  defp generate_temp_path do
    random = :crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)
    Path.join(System.tmp_dir!(), "pi-bash-#{random}.log")
  end
end
