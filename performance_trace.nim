# Record compositor timings without allocation or I/O on the frame path.
import std/algorithm

const
  PerfCapacity = 32768
  PerfFocused = 1'u32
  PerfFullscreen = 2'u32
  PerfBufferAttached = 4'u32

type
  PerfKind = enum
    PerfSurface = "surface_commit"
    PerfGeometry = "unchanged_geometry"
    PerfFrame = "frame_submit"
    PerfFrameSkipped = "frame_skip"
    PerfFrameFailed = "frame_fail"
    PerfPresent = "present"
    PerfPresentFailed = "present_fail"

  PerfEvent = object
    kind: PerfKind
    time, duration, presentation: int64
    output, client: int64
    sequence, flags: uint32
    refresh: cint

var
  perfPath: string
  perfEvents: ptr array[PerfCapacity, PerfEvent]
  perfCount: int64
  perfOutputs: Table[int64, string]

template perfEnabled: bool = perfEvents != nil

proc perfTimeNs(t: timespec): int64 {.inline.} =
  t.tv_sec.int64 * 1_000_000_000 + t.tv_nsec.int64

proc perfNow(): int64 {.inline.} =
  var t: timespec
  discard clock_gettime(CLOCK_MONOTONIC, addr t)
  perfTimeNs(t)

proc startPerfTrace(path: string) =
  if path.len == 0: return
  perfPath = path
  perfEvents = cast[typeof(perfEvents)](alloc(sizeof(perfEvents[])))

proc traceOutput(m: ptr Monitor) =
  perfOutputs[ipcId(m.ipcId)] = "\"" & ($m.wlr_output.name).replace("\"", "\"\"") & "\""

proc traceEvent(event: PerfEvent) {.inline.} =
  perfEvents[perfCount mod PerfCapacity] = event
  inc perfCount

proc traceSurface(kind: PerfKind; c: ptr Client; start: int64; flags: uint32) =
  let now = perfNow()
  traceEvent(PerfEvent(kind: kind, time: now, duration: now - start,
    output: ipcId(c.mon.ipcId), client: ipcId(c.ipcId),
    sequence: client_surface(c).current.seq, flags: flags))

proc traceFrame(m: ptr Monitor; start: int64; previous: uint32; failed: bool) =
  let now = perfNow()
  let sequence = m.wlr_output.commit_seq
  let kind = if failed: PerfFrameFailed
    elif sequence != previous: PerfFrame
    else: PerfFrameSkipped
  traceEvent(PerfEvent(kind: kind, time: now, duration: now - start,
    output: ipcId(m.ipcId), sequence: sequence))

proc tracePresentation(m: ptr Monitor; event: ptr wlr_output_event_present) =
  traceEvent(PerfEvent(kind: (if event.presented: PerfPresent else: PerfPresentFailed),
    time: perfNow(), output: ipcId(m.ipcId), sequence: event.commit_seq,
    flags: event.flags, refresh: event.refresh,
    presentation: (if event.presented: perfTimeNs(event.when_field) else: 0)))

proc finishPerfTrace() =
  if not perfEnabled: return
  defer:
    dealloc(perfEvents)
    perfEvents = nil
  let dropped = max(0'i64, perfCount - PerfCapacity)
  try:
    let file = open(perfPath, fmWrite)
    defer: file.close()
    file.writeLine("event,time_ns,duration_ns,output_id,output,client_id,sequence,flags,refresh_ns,presentation_ns")
    var commits: array[2, int]
    var geometry: array[2, seq[int64]]
    for i in dropped ..< perfCount:
      let e = addr perfEvents[i mod PerfCapacity]
      file.writeLine($e.kind, ",", e.time, ",", e.duration, ",", e.output, ",",
        perfOutputs.getOrDefault(e.output), ",", e.client, ",", e.sequence, ",",
        e.flags, ",", e.refresh, ",", e.presentation)
      if e.kind in {PerfSurface, PerfGeometry}:
        let group = ord((e.flags and PerfFullscreen) != 0)
        if e.kind == PerfSurface: inc commits[group]
        else: geometry[group].add(e.duration)
    file.flushFile()
    stderr.writeLine("nimzo: performance trace: ", perfCount - dropped,
      " events, ", dropped, " overwritten: ", perfPath)
    for group, name in ["focused windowed", "fullscreen"]:
      stderr.write("nimzo: ", name, ": ", commits[group], " XDG commits, ",
        geometry[group].len, " unchanged geometry applications")
      if geometry[group].len != 0:
        geometry[group].sort()
        stderr.write("; p50/p95/p99 ns:")
        for p in [50, 95, 99]:
          stderr.write(" ", geometry[group][(geometry[group].len * p + 99) div 100 - 1])
      stderr.writeLine("")
  except IOError as error:
    discard fprintf(stderr, "nimzo: cannot write performance trace %s: %s\n",
      perfPath.cstring, error.msg.cstring)
