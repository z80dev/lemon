defmodule LemonCore.CredentialReadiness do
  @moduledoc """
  Entry point to the model runtime's single credential-readiness predicate.

  Diagnostics (`lemon doctor`, first-run setup readiness, support bundles)
  answer "does this provider have a usable credential?" by delegating directly
  to `LemonAgent.ModelRuntime.Credentials.credential_readiness/3` in its
  side-effect-free presence mode: it never decrypts a value, refreshes an OAuth
  login, runs an external credential command, or makes a network request.
  """

  alias LemonAgent.ModelRuntime.Credentials

  @type status :: :ready | :not_required | :missing | :unusable | :unavailable

  @doc """
  Credential status for `provider` under the `providers` table.

  ## Options

    * `:provider_routing` - routing config whose credential pools also count
    * `:cwd` - project directory for project-scoped settings
  """
  @spec status(term(), map() | nil, keyword()) :: status()
  def status(provider, providers, opts \\ [])

  def status(provider, providers, opts) when is_binary(provider) or is_atom(provider) do
    Credentials.credential_readiness(
      provider,
      providers || %{},
      Keyword.put(opts, :mode, :presence)
    )
  rescue
    _ -> :unavailable
  catch
    _, _ -> :unavailable
  end

  def status(_provider, _providers, _opts), do: :missing

  @doc "Whether `status/3` reports a usable (or unneeded) credential."
  @spec ready?(term(), map() | nil, keyword()) :: boolean()
  def ready?(provider, providers, opts \\ []),
    do: status(provider, providers, opts) in [:ready, :not_required]
end
