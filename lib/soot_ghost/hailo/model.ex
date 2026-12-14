defmodule SootGhost.Hailo.Model do
  @moduledoc """
  The model handle `SootGhost.Hailo.Backend` is given as Epix's `config.model`.

    * `:hef` — path of the HEF on the device. With `:catalog` set and the
      file missing, it is downloaded on first use.
    * `:id` — a display name (default: the HEF's file name).
    * `:catalog` — the `SootGhost.Hailo.Models` entry, when chosen by id.
    * `:server` — the `SootGhost.Hailo.LLM` process (default that module).
    * `:context_window` — tokens (default 2048, what every published HEF has).
    * `:no_think` — how to stop a hybrid-thinking model (Qwen3-1.7B) from
      thinking: `false` (default) leaves the turn open and strips any
      `<think>` block from the answer; `:soft` appends Qwen3's `/no_think`
      switch to the last user message; `:prefill` opens the answer with an
      empty think block. try_hailo measured `:prefill` together with a tool
      block as four blank turns out of four on the 1.7B HEF, so it is not the
      default.
    * `:params` — sampling parameters for the generator, or nil for the
      HEF's own. Some HEFs reject explicit parameters; the catalog's
      suggestion is in `SootGhost.Hailo.Models`, opt in with
      `params: :catalog`.
    * `:timeout` — per-token read timeout, ms (default 30000).
  """

  alias SootGhost.Hailo.Models

  @enforce_keys [:hef]
  defstruct [
    :hef,
    :id,
    :catalog,
    :params,
    server: SootGhost.Hailo.LLM,
    context_window: 2048,
    no_think: false,
    timeout: 30_000
  ]

  @type t :: %__MODULE__{
          hef: String.t(),
          id: String.t() | nil,
          catalog: Models.t() | nil,
          params: map() | nil,
          server: GenServer.server(),
          context_window: pos_integer(),
          no_think: false | :soft | :prefill,
          timeout: pos_integer()
        }

  @doc "Normalizes `config.model`: a struct or a bare HEF path."
  @spec new(t() | String.t()) :: t()
  def new(%__MODULE__{id: nil} = model), do: %{model | id: Path.basename(model.hef)}
  def new(%__MODULE__{} = model), do: model
  def new(hef) when is_binary(hef), do: %__MODULE__{hef: hef, id: Path.basename(hef)}

  @doc """
  Builds the handle from the `:hailo` provider's options: `:hef` (a path) or
  `:model` (a catalog id, with `:model_dir` for where its HEF lives), plus
  `:no_think`, `:timeout` and `:params`.
  """
  @spec resolve(keyword()) :: t()
  def resolve(opts) do
    base =
      case {opts[:hef], opts[:model]} do
        {hef, _} when is_binary(hef) ->
          %__MODULE__{hef: hef, id: Path.basename(hef)}

        {nil, id} when is_binary(id) ->
          entry = Models.get(id) || raise ArgumentError, "unknown Hailo model #{inspect(id)}"

          %__MODULE__{
            hef: Models.path(entry, opts[:model_dir]),
            id: entry.id,
            catalog: entry,
            context_window: entry.context_window
          }

        _ ->
          raise ArgumentError, "the :hailo provider needs :hef (a path) or :model (a catalog id)"
      end

    params =
      case opts[:params] do
        :catalog -> base.catalog && base.catalog.params
        other -> other
      end

    %{
      base
      | params: params,
        no_think: Keyword.get(opts, :no_think, false),
        timeout: Keyword.get(opts, :timeout, 30_000)
    }
  end
end
