## Test runs fail when ORC's cycle collector had to free anything: Enu should
## also run under `--mm:arc`, where a reference cycle leaks. Build with
## `-d:nimOrcLeakDetector` to see where each object was allocated.

proc cyclic_objects_freed*(): int =
  ## Collect this thread's cycles, then count every cyclic object its
  ## collector has freed so far. Each thread has its own collector.
  when defined(gcOrc) and defined(nimOrcStats):
    GC_fullCollect()
    GC_orcStats().freedCyclicObjects
  else:
    0
