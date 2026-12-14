# bodge_hailo is the firmware's dependency, not this library's: a NIF that
# compiles against the target's HailoRT SDK, which no host build has. The two
# modules that call it check `Code.ensure_loaded?/1` first.
#
# list_unused_filters?: true means a stale filter here fails dialyzer; keep
# this list minimal.
[
  {"lib/soot_ghost/hailo/engine/bodge.ex", :unknown_function},
  {"lib/soot_ghost/hailo/models.ex", :unknown_function}
]
