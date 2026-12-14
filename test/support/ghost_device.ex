defmodule SootGhost.Test.GhostDevice do
  @moduledoc false
  # A real Soot device for the end-to-end test: what a firmware declares so
  # that a ghost can live in it.
  use SootDevice,
    contract_url: "https://backend.test/.well-known/soot/contract",
    enroll_url: "https://backend.test/enroll",
    serial: "GHOST-TEST-0001"

  identity do
    operational_storage(:memory)
  end

  # One handler each so the command dispatcher and the shadow run; the ghost
  # takes over the names it listens to.
  commands do
    handle(:ask, &__MODULE__.ignore/2)
  end

  shadow do
    on_change(:mode, &__MODULE__.ignore/2)
  end

  telemetry do
    stream :ghost_activity do
      report(:immediate)
    end

    stream :door do
      report(:immediate)
    end
  end

  mobius do
    instance(:soot_ghost_test_device)
  end

  def ignore(_value, _meta), do: :ok
end
