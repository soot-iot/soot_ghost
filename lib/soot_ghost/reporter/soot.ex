defmodule SootGhost.Reporter.Soot do
  @moduledoc """
  Reports the agent's activity to the Soot backend, through the device.

      {SootGhost.Reporter.Soot, device: MyApp.Device}

  Options:

    * `:device` (required) — the device module, or any `SootGhost.Device`.
    * `:stream` — the immediate telemetry stream each entry is reported on as
      one row (default `"ghost_activity"`; `nil` for none).
    * `:topic` — a plain outbound topic each entry is also published on as
      JSON, for a live view without waiting on ingest (default `nil`).
    * `:shadow_key` — a reported shadow attribute set to `"idle"` /
      `"thinking"` as the agent's status changes (default `nil`).
    * `:model` — a name for the model in use, sent in every row.

  The stream is the record: rows are numbered, retried from the device's
  outbox while the backend is unreachable, and land in ClickHouse next to the
  device's other telemetry. It needs declaring on both sides.

  On the backend:

      defmodule MyApp.Telemetry.GhostActivity do
        use SootTelemetry.Stream.Definition

        telemetry_stream do
          name :ghost_activity
          retention months: 3

          fields do
            field :ts, :timestamp_us, required: true
            field :ingest_ts, :timestamp_us, server_set: true
            field :device_id, :string, dictionary: true, server_set: true, required: true
            field :tenant_id, :string, dictionary: true, server_set: true, required: true
            field :sequence, :uint64, monotonic: true
            field :kind, :string, dictionary: true, required: true
            field :wake, :uint32
            field :step, :uint16
            field :summary, :string
            field :detail, :string
            field :ok, :bool
            field :tokens, :uint32
            field :duration_ms, :uint32
            field :model, :string, dictionary: true
          end

          clickhouse do
            engine "MergeTree"
            order_by [:tenant_id, :device_id, :ts]
            partition_by "toYYYYMM(ts)"
          end
        end
      end

  On the device:

      telemetry do
        stream :ghost_activity do
          report :immediate
        end
      end

  Fields the backend's schema does not have are not a problem in either
  direction as long as the names above that it does have keep their types; the
  timestamp and the sequence number are filled in by the device's telemetry
  pipeline.
  """

  @behaviour SootGhost.Reporter

  alias SootGhost.{Activity, Device}

  @impl true
  def report(opts, %Activity{} = activity) do
    device = device(opts)
    row = activity |> Activity.to_row() |> put_model(opts[:model]) |> drop_nil()

    results =
      [
        with_name(Keyword.get(opts, :stream, "ghost_activity"), fn stream ->
          Device.call(device, :report, [stream, row])
        end),
        with_name(opts[:topic], fn topic ->
          at = DateTime.to_iso8601(activity.at)
          Device.call(device, :publish, [topic, Map.put(row, "at", at)])
        end)
      ]

    Enum.find(results, :ok, &match?({:error, _}, &1))
  end

  @impl true
  def status(opts, status) do
    with_name(opts[:shadow_key], fn key ->
      Device.call(device(opts), :shadow_report, [key, Atom.to_string(status)])
    end)
  end

  defp device(opts), do: opts |> Keyword.fetch!(:device) |> Device.normalize()

  defp with_name(nil, _fun), do: :ok
  defp with_name(name, fun), do: fun.(to_string(name))

  defp put_model(row, nil), do: row
  defp put_model(row, model), do: Map.put(row, "model", to_string(model))

  defp drop_nil(row), do: Map.reject(row, fn {_key, value} -> is_nil(value) end)
end
