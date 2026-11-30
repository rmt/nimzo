# A tearing hint is double-buffered by wlroots and applies to its own surface.
type wlr_tearing_control_manager_v1 {.incompleteStruct.} = object

proc wlr_tearing_control_manager_v1_create(display: ptr wl_display;
    version: uint32): ptr wlr_tearing_control_manager_v1 {.cdecl, importc.}
proc wlr_tearing_control_manager_v1_surface_hint_from_surface(
    manager: ptr wlr_tearing_control_manager_v1; surface: ptr wlr_surface): cuint {.cdecl, importc.}
proc wlr_output_is_drm(output: ptr wlr_output): bool {.cdecl, importc.}

const presentationHintAsync = 1.cuint # WP_TEARING_CONTROL_V1_PRESENTATION_HINT_ASYNC
var tearingControl: ptr wlr_tearing_control_manager_v1

proc wantsTearing(m: ptr Monitor): bool =
  if not activeConfig.allowTearing or tearingControl == nil or locked != 0 or
      overviewRoot != nil or stackPicker != nil or m.zoneMoves != 0:
    return false
  let c = focused_client
  if c == nil or c.mon != m or c.isfullscreen == 0 or c.snapshot != nil or
      not c.scene.node.enabled or c.current != m.m:
    return false
  let surface = client_surface(c)
  surface != nil and surface.mapped and surface == seat.keyboard_state.focused_surface and
    wlr_tearing_control_manager_v1_surface_hint_from_surface(tearingControl, surface) ==
      presentationHintAsync

proc commitDesktopFrame(m: ptr Monitor): bool =
  let output = m.wlr_output
  if not wantsTearing(m) or not wlr_output_is_drm(output):
    return wlr_scene_output_commit(m.scene_output, nil)

  var state: wlr_output_state
  wlr_output_state_init(addr state)
  defer: wlr_output_state_finish(addr state)
  if not wlr_scene_output_build_state(m.scene_output, addr state, nil): return false
  if state.buffer != nil:
    state.tearing_page_flip = true
    if wlr_output_test_state(output, addr state) and wlr_output_commit_state(output, addr state):
      return true
    # Keep the already built frame if the driver rejects asynchronous flips.
    state.tearing_page_flip = false
  wlr_output_commit_state(output, addr state)
