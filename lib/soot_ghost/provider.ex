defmodule SootGhost.Provider do
  @moduledoc """
  Where the agent's model runs.

      # On the device's Hailo-10H (the demo):
      provider: {:hailo, hef: "/data/bodge_hailo/models/Qwen3-1.7B-Instruct.hef"}
      provider: {:hailo, model: "qwen3-1.7b"}          # by catalog id, downloaded on first use

      # Any provider req_llm supports, at API cost:
      provider: {:req_llm, "anthropic:claude-haiku-5-5", api_key: System.fetch_env!("ANTHROPIC_API_KEY")}
      provider: {:req_llm, "openai:gpt-5-mini", api_key: key, base_url: "https://gateway.example/v1"}

      # Your own `Epix.Backend`, or a scripted model in tests:
      provider: {:session, backend: MyBackend, model: handle}
      provider: {:session, model_fun: fn context, config, ctx -> ... end}

  A provider resolves to three things: the `Epix.Session` options for the
  model, the tool `profile` that suits it, and any processes it needs running
  (the Hailo provider keeps a model resident on the accelerator).

  | | `:hailo` | `:req_llm` |
  | --- | --- | --- |
  | profile | `:embedded` | `:full` |
  | `context_window` | 2048 | 128000 |
  | `max_steps` | 4 | 8 |
  | `max_tokens` | 256 | 1024 |
  | `receive_timeout` | — | 60 s |

  Any of these, and any other `Epix.Session` option, can be overridden in the
  provider's options (`{:hailo, hef: path, max_steps: 6}`) or by the ghost's
  own `:session` option, which wins.

  Switching provider changes nothing else: the same events, tools, guard
  rails and reporting. A hosted model is the way to find out whether a
  behaviour you want is beyond the on-device model or beyond the prompt.
  """

  alias SootGhost.Hailo

  @type t ::
          {:hailo, keyword()}
          | {:req_llm, String.t(), keyword()}
          | {:req_llm, String.t()}
          | {:session, keyword()}

  @type resolved :: %{
          session: keyword(),
          profile: :embedded | :full,
          model_name: String.t() | nil,
          children: [Supervisor.child_spec() | {module(), term()}]
        }

  @hailo_keys [:hef, :model, :server, :engine, :no_think, :timeout, :params, :model_dir]

  @spec resolve(t() | nil) :: resolved()
  def resolve(nil),
    do: raise(ArgumentError, "SootGhost needs a :provider, e.g. {:hailo, hef: path}")

  def resolve({:hailo, opts}) do
    {hailo, session} = Keyword.split(opts, @hailo_keys)
    server = Keyword.get(hailo, :server, Hailo.LLM)
    engine = Keyword.get(hailo, :engine, Hailo.Engine.Bodge)
    model = Hailo.Model.resolve(hailo)

    %{
      session:
        Keyword.merge(
          [
            backend: Hailo.Backend,
            model: %{model | server: server},
            context_window: model.context_window,
            max_steps: 4,
            max_tokens: 256
          ],
          session
        ),
      profile: Keyword.get(session, :profile, :embedded),
      model_name: model.id,
      children: [{Hailo.LLM, name: server, engine: engine}]
    }
    |> drop_profile()
  end

  def resolve({:req_llm, spec}), do: resolve({:req_llm, spec, []})

  def resolve({:req_llm, spec, opts}) when is_binary(spec) do
    {base_url, session} = Keyword.pop(opts, :base_url)

    %{
      session:
        Keyword.merge(
          [
            model: Epix.Model.model(spec, base_url),
            context_window: 128_000,
            max_steps: 8,
            max_tokens: 1_024
          ],
          session
        ),
      profile: Keyword.get(session, :profile, :full),
      model_name: spec,
      children: []
    }
    |> drop_profile()
  end

  def resolve({:session, opts}) when is_list(opts) do
    %{
      session: opts,
      profile: Keyword.get(opts, :profile, :embedded),
      model_name: opts[:model_name],
      children: []
    }
    |> drop_profile()
  end

  defp drop_profile(resolved),
    do: %{resolved | session: Keyword.drop(resolved.session, [:profile, :model_name])}
end
