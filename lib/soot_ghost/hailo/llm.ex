defmodule SootGhost.Hailo.LLM do
  @moduledoc """
  Keeps one LLM resident on the Hailo-10H and serializes access to it.

  Pushing a HEF onto the accelerator takes many seconds and there is one
  accelerator, so the model is loaded once and held here; every generation
  goes through this process, one at a time. Loading another HEF releases the
  resident one first (dropping the handle and waiting for garbage collection
  leaves the device acquired, and the next load fails with
  `OUT_OF_PHYSICAL_DEVICES`).

      SootGhost.Hailo.LLM.ensure_loaded("/data/bodge_hailo/models/Qwen3-1.7B-Instruct.hef")
      {:ok, text, usage} = SootGhost.Hailo.LLM.generate(prompt, on_token: &IO.write/1)

  ## Stopping a generation

  HailoRT cannot abort a generation that has started, and the device context
  must not be cleared while one runs. So "stop" means *stop listening*:
  `generate/2` returns as soon as its `:abort` token is cancelled or
  `:max_tokens` tokens have arrived, while this process reads the rest of the
  generation off the device and discards it. The next generation waits for
  that. On a model doing two tokens a second this can be a long wait; a low
  `max_generated_tokens` in `:params` (where the HEF accepts explicit
  parameters) bounds it at the source.
  """

  use GenServer
  require Logger

  alias Epix.Abort

  @type usage :: %{
          optional(:input_tokens) => non_neg_integer(),
          optional(:output_tokens) => non_neg_integer(),
          optional(:total_tokens) => non_neg_integer(),
          optional(:context) => map(),
          optional(:truncated) => boolean()
        }

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Loads `hef_path` onto the device; a no-op when it is already resident."
  @spec ensure_loaded(GenServer.server(), String.t()) :: :ok | {:error, term()}
  def ensure_loaded(server \\ __MODULE__, hef_path) when is_binary(hef_path),
    do: GenServer.call(server, {:ensure_loaded, hef_path}, :infinity)

  @doc "The path of the resident model, or nil."
  @spec loaded(GenServer.server()) :: String.t() | nil
  def loaded(server \\ __MODULE__), do: GenServer.call(server, :loaded, :infinity)

  @doc """
  The resident model's engine handle, or nil: for sharing the accelerator's
  virtual device with another model (Whisper). Do not unload it from outside.
  """
  @spec resident(GenServer.server()) :: term() | nil
  def resident(server \\ __MODULE__), do: GenServer.call(server, :resident, :infinity)

  @doc "Token count of `text` under the resident model's tokenizer."
  @spec count_tokens(GenServer.server(), String.t()) ::
          {:ok, non_neg_integer()} | {:error, term()}
  def count_tokens(server \\ __MODULE__, text) when is_binary(text),
    do: GenServer.call(server, {:count_tokens, text}, :infinity)

  @doc "The resident model's context budget: `{:ok, %{used:, capacity:, remaining:}}`."
  @spec context(GenServer.server()) :: {:ok, map()} | {:error, term()}
  def context(server \\ __MODULE__), do: GenServer.call(server, :context, :infinity)

  @doc """
  Generates a completion for `prompt` with the resident model.

  Options: `:on_token` (called with each token as it arrives; default none),
  `:max_tokens` (stop listening after this many), `:abort` (an `Epix.Abort`
  token), `:timeout` (per-token read timeout, ms) and `:params` (sampling
  parameters; omit for the model's own, which some HEFs insist on).

  Returns `{:ok, text, usage}`, `{:error, :cancelled}` or `{:error, reason}`.
  `usage` is measured with the model's tokenizer (`%{}` when that fails) and
  has `truncated: true` when `:max_tokens` cut the answer short.
  """
  @spec generate(GenServer.server(), String.t(), keyword()) ::
          {:ok, String.t(), usage()} | {:error, term()}
  def generate(server \\ __MODULE__, prompt, opts \\ []) when is_binary(prompt) do
    {on_token, opts} = Keyword.pop(opts, :on_token, fn _token -> :ok end)
    abort = opts[:abort]
    ref = make_ref()

    case GenServer.whereis(server) do
      nil ->
        {:error, :llm_not_running}

      pid ->
        monitor = Process.monitor(pid)
        GenServer.cast(pid, {:generate, prompt, opts, self(), ref})
        result = collect(ref, monitor, on_token, abort, [])
        Process.demonitor(monitor, [:flush])
        result
    end
  end

  defp collect(ref, monitor, on_token, abort, acc) do
    receive do
      {^ref, {:token, token}} ->
        on_token.(token)
        collect(ref, monitor, on_token, abort, [token | acc])

      {^ref, {:done, usage}} ->
        {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary(), usage}

      {^ref, {:error, reason}} ->
        {:error, reason}

      {:DOWN, ^monitor, :process, _pid, reason} ->
        {:error, {:llm_down, reason}}
    after
      250 ->
        if Abort.cancelled?(abort),
          do: {:error, :cancelled},
          else: collect(ref, monitor, on_token, abort, acc)
    end
  end

  # ─── server ──────────────────────────────────────────────────────────

  @impl true
  def init(opts) do
    state = %{
      engine: Keyword.get(opts, :engine, SootGhost.Hailo.Engine.Bodge),
      load_opts: Keyword.get(opts, :load_opts, []),
      path: nil,
      llm: nil
    }

    {:ok, state, {:continue, {:maybe_load, opts[:hef]}}}
  end

  @impl true
  def handle_continue({:maybe_load, nil}, state), do: {:noreply, state}
  def handle_continue({:maybe_load, path}, state), do: {:noreply, elem(load(state, path), 1)}

  @impl true
  def handle_call({:ensure_loaded, path}, _from, state) do
    {reply, state} = load(state, path)
    {:reply, reply, state}
  end

  def handle_call(:loaded, _from, state), do: {:reply, state.path, state}
  def handle_call(:resident, _from, state), do: {:reply, state.llm, state}

  def handle_call(_request, _from, %{llm: nil} = state),
    do: {:reply, {:error, :no_model_loaded}, state}

  def handle_call({:count_tokens, text}, _from, state),
    do: {:reply, state.engine.count_tokens(state.llm, text), state}

  def handle_call(:context, _from, state), do: {:reply, state.engine.context(state.llm), state}

  @impl true
  def handle_cast({:generate, _prompt, _opts, caller, ref}, %{llm: nil} = state) do
    send(caller, {ref, {:error, :no_model_loaded}})
    {:noreply, state}
  end

  def handle_cast({:generate, prompt, opts, caller, ref}, state) do
    # Blocks this process for the whole generation, on purpose: one accelerator.
    max = opts[:max_tokens] || :infinity
    abort = opts[:abort]

    try do
      {tokens, _count, listening?} =
        state.llm
        |> state.engine.stream(prompt, Keyword.take(opts, [:timeout, :params]))
        |> Enum.reduce({[], 0, true}, fn
          token, {acc, count, true} ->
            cond do
              Abort.cancelled?(abort) ->
                {acc, count, false}

              count + 1 >= max ->
                send(caller, {ref, {:token, token}})
                usage = measure(state, prompt, [token | acc]) |> Map.put(:truncated, true)
                send(caller, {ref, {:done, usage}})
                {[token | acc], count + 1, false}

              true ->
                send(caller, {ref, {:token, token}})
                {[token | acc], count + 1, true}
            end

          # No longer listened to: the rest of the generation is read and dropped.
          _token, {acc, count, false} ->
            {acc, count, false}
        end)

      if listening?, do: send(caller, {ref, {:done, measure(state, prompt, tokens)}})
    rescue
      exception -> send(caller, {ref, {:error, Exception.message(exception)}})
    end

    {:noreply, state}
  end

  # Token accounting from the model's own tokenizer. Best effort: an empty
  # map, never a failed generation.
  defp measure(state, prompt, tokens) do
    raw = tokens |> Enum.reverse() |> IO.iodata_to_binary()

    with {:ok, input} <- state.engine.count_tokens(state.llm, prompt),
         {:ok, output} <- count_output(state, raw),
         {:ok, context} <- state.engine.context(state.llm) do
      %{
        input_tokens: input,
        output_tokens: output,
        total_tokens: input + output,
        context: context
      }
    else
      _ -> %{}
    end
  end

  defp count_output(_state, ""), do: {:ok, 0}
  defp count_output(state, raw), do: state.engine.count_tokens(state.llm, raw)

  defp load(%{path: path} = state, path) when is_binary(path), do: {:ok, state}

  defp load(state, path) do
    if state.llm, do: state.engine.unload(state.llm)
    state = %{state | path: nil, llm: nil}

    case state.engine.load(path, state.load_opts) do
      {:ok, llm} ->
        {:ok, %{state | path: path, llm: llm}}

      {:error, reason} ->
        Logger.error("SootGhost: failed to load #{path}: #{inspect(reason)}")
        {{:error, {:load_failed, reason}}, state}
    end
  end

  @impl true
  def terminate(_reason, %{llm: llm, engine: engine}) when not is_nil(llm), do: engine.unload(llm)
  def terminate(_reason, _state), do: :ok
end
