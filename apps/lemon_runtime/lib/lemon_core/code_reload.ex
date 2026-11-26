defmodule LemonCore.CodeReload do
  @moduledoc """
  Soft-loads changed BEAM files without terminating processes using old code.

  Added modules load on demand in interactive mode. Configuration, mix.exs,
  dependencies, new applications, supervision trees and GenServer state-shape
  changes still require a runtime restart.

  Closures created before a reload keep running the old code. The runtime
  wires a refresher that rebuilds them for live sessions:
  `config :lemon_core, LemonCore.CodeReload, session_refresher: Module`, where
  `Module.refresh_sessions/0` returns `%{refreshed:, busy:, failed:}` counts.
  """

  require Logger

  @type result :: %{reloaded: [module()], in_use: [module()], failed: [{module(), term()}]}
  @type session_counts :: %{
          refreshed: non_neg_integer(),
          busy: non_neg_integer(),
          failed: non_neg_integer()
        }

  @doc """
  Runs the configured session refresher; zero counts when none is wired.

  A refresher that raises, exits or throws may already have rebuilt some
  sessions: that is `{:error, :outcome_unknown}`, logged once and never retried.
  """
  @spec refresh_sessions() :: session_counts() | {:error, :outcome_unknown}
  def refresh_sessions do
    refresher =
      :lemon_core |> Application.get_env(__MODULE__, []) |> Keyword.get(:session_refresher)

    case safe_refresh(refresher) do
      %{refreshed: refreshed, busy: busy, failed: failed} = counts
      when is_integer(refreshed) and refreshed >= 0 and is_integer(busy) and busy >= 0 and
             is_integer(failed) and failed >= 0 ->
        counts

      _ ->
        {:error, :outcome_unknown}
    end
  end

  defp safe_refresh(refresher) do
    if is_atom(refresher) and not is_nil(refresher) and Code.ensure_loaded?(refresher) and
         function_exported?(refresher, :refresh_sessions, 0) do
      refresher.refresh_sessions()
    else
      %{refreshed: 0, busy: 0, failed: 0}
    end
  rescue
    _ ->
      log_refresh_failure(refresher, :error, :exception)
      {:error, :outcome_unknown}
  catch
    :exit, reason ->
      log_refresh_failure(refresher, :warning, exit_class(reason))
      {:error, :outcome_unknown}

    :throw, _ ->
      log_refresh_failure(refresher, :error, :throw)
      {:error, :outcome_unknown}
  end

  defp log_refresh_failure(module, level, failure_class) do
    Logger.log(
      level,
      "CodeReload session refresh callback failed callback=#{Exception.format_mfa(module, :refresh_sessions, 0)} " <>
        "failure_class=#{failure_class}"
    )
  end

  defp exit_class(:noproc), do: :no_process
  defp exit_class({:noproc, _}), do: :no_process
  defp exit_class(:timeout), do: :timeout
  defp exit_class({:timeout, _}), do: :timeout
  defp exit_class(_), do: :exit

  @doc "Reloads modified loaded modules, optionally restricted to `:only_under` directories."
  @spec reload_modified(keyword()) :: result()
  def reload_modified(opts \\ []) do
    roots =
      case Keyword.get(opts, :only_under) do
        nil -> nil
        paths -> Enum.map(paths, &Path.expand/1)
      end

    :code.modified_modules()
    |> Enum.filter(&under_roots?(&1, roots))
    |> retry_in_use()
  end

  @doc "Attempts one soft reload of each supplied module; never hard-purges code."
  @spec retry_in_use([module()]) :: result()
  def retry_in_use(modules) do
    modules
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.reduce(%{reloaded: [], in_use: [], failed: []}, fn module, result ->
      if :code.soft_purge(module) do
        case :code.load_file(module) do
          {:module, ^module} -> Map.update!(result, :reloaded, &[module | &1])
          {:error, reason} -> Map.update!(result, :failed, &[{module, reason} | &1])
        end
      else
        Map.update!(result, :in_use, &[module | &1])
      end
    end)
    |> Map.new(fn {key, values} -> {key, Enum.reverse(values)} end)
  end

  defp under_roots?(_module, nil), do: true

  defp under_roots?(module, roots) do
    case :code.which(module) do
      path when is_list(path) ->
        path = path |> List.to_string() |> Path.expand()

        Enum.any?(roots, fn root ->
          relative = Path.relative_to(path, root)
          relative != path and relative != ".." and not String.starts_with?(relative, "../")
        end)

      _ ->
        false
    end
  end
end
