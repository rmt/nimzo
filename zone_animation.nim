# Move a frozen snapshot while the client redraws at the final size.
# Scale the snapshot and move it on the same output frames.

const
  ZoneMinMoveMs = 75.0
  ZoneMaxMoveMs = 120.0
  ZoneShortDistance = 120.0 # Logical pixels.
  ZoneLongDistance = 480.0

proc zoneAnimationNow(): float64 =
  var now: timespec
  discard clock_gettime(CLOCK_MONOTONIC, addr now)
  now.tv_sec.float64 * 1000 + now.tv_nsec.float64 / 1_000_000

type ZoneSnapshotPart = object
  node: ptr wlr_scene_node
  box: wlr_box
  when defined(sceneFx):
    corners: fx_corner_radii
    cutout: clipped_region
    hasCorners: bool

proc releaseZoneSnapshotParts(c: ptr Client) =
  wl_array_release(addr c.zoneSnapshotParts)
  c.zoneSnapshotParts = default(wl_array)

proc destroyZoneFrameSnapshot(c: ptr Client) =
  if c.zoneFrameSnapshot != nil:
    wlr_scene_node_destroy(addr c.zoneFrameSnapshot.node)
    c.zoneFrameSnapshot = nil

proc stopZoneAnimation(c: ptr Client) =
  if c.zoneMoveStart != 0:
    if not c.zoneMoveLanded: dec c.mon.zoneMoves
    releaseZoneSnapshotParts(c)
    c.zoneMoveStart = 0

proc zoneMoveDuration(origin, target: wlr_box): float64 =
  let dx = target.x.float64 - origin.x.float64
  let dy = target.y.float64 - origin.y.float64
  let distance = sqrt(dx * dx + dy * dy)
  let weight = clamp((distance - ZoneShortDistance) / (ZoneLongDistance - ZoneShortDistance), 0.0, 1.0)
  ZoneMinMoveMs + (ZoneMaxMoveMs - ZoneMinMoveMs) * weight

proc zoneInterpolate(a, b: cint; progress: float64): cint {.inline.} =
  cint(round(a.float64 + (b.float64 - a.float64) * progress))

proc recordZoneSnapshot(c: ptr Client; node: ptr wlr_scene_node): bool =
  var box = wlr_box(x: node.x, y: node.y)
  when defined(sceneFx):
    var corners: fx_corner_radii
    var cutout: clipped_region
  case node.type_field
  of WLR_SCENE_NODE_TREE: discard
  of WLR_SCENE_NODE_RECT:
    let rect = wlr_scene_rect_from_node(node)
    box.width = rect.width
    box.height = rect.height
    when defined(sceneFx):
      corners = rect.corners
      cutout = rect.clipped_region
  of WLR_SCENE_NODE_BUFFER:
    let buffer = wlr_scene_buffer_from_node(node)
    if buffer.buffer == nil: return true
    box.width = buffer.dst_width
    box.height = buffer.dst_height
    if box.width == 0 or box.height == 0:
      box.width = buffer.buffer.width
      box.height = buffer.buffer.height
      if (ord(buffer.transform) and 1) != 0: swap(box.width, box.height)
    when defined(sceneFx): corners = buffer.corners
  else: return false
  let part = cast[ptr ZoneSnapshotPart](wl_array_add(addr c.zoneSnapshotParts, csize_t(sizeof(ZoneSnapshotPart))))
  if part == nil: return false
  part[] = ZoneSnapshotPart(node: node, box: box)
  when defined(sceneFx):
    part.corners = corners
    part.cutout = cutout
    part.hasCorners = corners != default(fx_corner_radii)
  if node.type_field == WLR_SCENE_NODE_TREE:
    let children = addr wlr_scene_tree_from_node(node).children
    var child = wl_list_first_link(children, cast[ptr wlr_scene_node](nil))
    while wl_list_more_link(child, children):
      if not recordZoneSnapshot(c, child): return false
      child = wl_list_next_link(child)
  true

proc scaleZoneSnapshot(c: ptr Client; sx, sy: float64) =
  let parts = cast[ptr UncheckedArray[ZoneSnapshotPart]](c.zoneSnapshotParts.data)
  for i in 0 ..< int(c.zoneSnapshotParts.size div csize_t(sizeof(ZoneSnapshotPart))):
    let part = addr parts[i]
    let node = part.node
    let box = part.box
    let x = cint(round(box.x.float64 * sx))
    let y = cint(round(box.y.float64 * sy))
    wlr_scene_node_set_position(node, x, y)
    if node.type_field == WLR_SCENE_NODE_TREE: continue
    let width = max(cint(box.width > 0), cint(round((box.x.float64 + box.width.float64) * sx)) - x)
    when defined(sceneFx):
      let radiusScale = min(sx, sy)
    let height = max(cint(box.height > 0), cint(round((box.y.float64 + box.height.float64) * sy)) - y)
    case node.type_field
    of WLR_SCENE_NODE_TREE: discard
    of WLR_SCENE_NODE_RECT:
      let rect = wlr_scene_rect_from_node(node)
      wlr_scene_rect_set_size(rect, width, height)
      when defined(sceneFx):
        if part.hasCorners:
          wlr_scene_rect_set_corner_radii(rect, scaleFrameCorners(part.corners, radiusScale))
        if part.cutout.area.width > 0 and part.cutout.area.height > 0:
          let a = part.cutout.area
          let left = cint(round((box.x.float64 + a.x.float64) * sx)) - x
          let top = cint(round((box.y.float64 + a.y.float64) * sy)) - y
          let right = cint(round((box.x.float64 + a.x.float64 + a.width.float64) * sx)) - x
          let bottom = cint(round((box.y.float64 + a.y.float64 + a.height.float64) * sy)) - y
          wlr_scene_rect_set_clipped_region(rect, clipped_region(
            area: wlr_box(x: left, y: top, width: right - left, height: bottom - top),
            corners: scaleFrameCorners(part.cutout.corners, radiusScale)))
    of WLR_SCENE_NODE_BUFFER:
      let buffer = wlr_scene_buffer_from_node(node)
      wlr_scene_buffer_set_dest_size(buffer, width, height)
      when defined(sceneFx):
        if part.hasCorners:
          wlr_scene_buffer_set_corner_radii(buffer, scaleFrameCorners(part.corners, radiusScale))
    else: discard # The snapshot only contains nodes accepted by recordZoneSnapshot.

proc zoneRedrawReady(c: ptr Client): bool =
  c.resize_serial == 0 and c.late_serial == 0

proc animateZoneMoves(m: ptr Monitor) =
  if m.zoneMoves == 0: return
  let now = zoneAnimationNow()
  var c = wl_list_first_link(addr clients, cast[ptr Client](nil))
  while wl_list_more_link(c, addr clients):
    if c.mon == m and c.zoneMoveStart != 0 and not c.zoneMoveLanded:
      let origin = c.zoneMoveOrigin
      let elapsed = now - c.zoneMoveStart
      let moveMs = c.zoneMoveMs
      if locked == 0 and VISIBLEON(c, m) and c.scene.node.enabled:
        let t = if elapsed >= moveMs: 1.0 else: elapsed / moveMs
        let move = t + 0.5 * t * (1.0 - t)
        c.current.x = zoneInterpolate(origin.x, c.geom.x, move)
        c.current.y = zoneInterpolate(origin.y, c.geom.y, move)
        let width = zoneInterpolate(origin.width, c.geom.width, move)
        let height = zoneInterpolate(origin.height, c.geom.height, move)
        if width != c.current.width or height != c.current.height:
          scaleZoneSnapshot(c, width.float64 / origin.width.float64, height.float64 / origin.height.float64)
          c.current.width = width
          c.current.height = height
          when defined(sceneFx):
            if c.windowShadow != nil:
              let scale = min(width.float64 / origin.width.float64, height.float64 / origin.height.float64)
              updateWindowShadow(c, width, height, cint(round(c.windowRadius.float64 * scale)))
        wlr_scene_node_set_position(addr c.scene.node, c.current.x, c.current.y)
        if t < 1.0:
          c = wl_list_next_link(c)
          continue
        if not zoneRedrawReady(c):
          # Keep the final snapshot without requesting more animation frames.
          c.zoneMoveLanded = true
          dec m.zoneMoves
          releaseZoneSnapshotParts(c)
          c = wl_list_next_link(c)
          continue
      stopZoneAnimation(c)
      transactionschedule()
    c = wl_list_next_link(c)
  motionnotify(0, nil, 0, 0, 0, 0)

proc startZoneAnimation(c: ptr Client): bool =
  if not activeConfig.windowAnimations: return false
  if locked != 0 or c == grabc or c.ismaximized or c.isfullscreen != 0 or
      not VISIBLEON(c, c.mon) or c.mon == (addr parkingMonitor) or not c.mon.wlr_output.enabled or
      not c.scene.node.enabled or c.resize_serial != 0 or c.snapshot != nil or c.current.width <= 0 or
      c.current.height <= 0 or c.current == c.geom:
    return false
  c.snapshot = cloneSceneSubtree(addr c.scene_surface.node, c.scene, c)
  if c.snapshot == nil: return false
  c.zoneFrameSnapshot = wlr_scene_tree_create(c.scene)
  if c.zoneFrameSnapshot != nil:
    for border in c.border:
      discard cloneSceneSubtree(addr border.node, c.zoneFrameSnapshot, c)
    when defined(sceneFx):
      if c.roundedBorder != nil:
        discard cloneSceneSubtree(addr c.roundedBorder.node, c.zoneFrameSnapshot, c)
    if c.titlebar != nil:
      discard cloneSceneSubtree(addr c.titlebar.node, c.zoneFrameSnapshot, c)
  if c.zoneFrameSnapshot == nil or not recordZoneSnapshot(c, c.snapshot) or
      not recordZoneSnapshot(c, addr c.zoneFrameSnapshot.node):
    destroyZoneFrameSnapshot(c)
    releaseZoneSnapshotParts(c)
    wlr_scene_node_destroy(c.snapshot)
    c.snapshot = nil
    return false
  for border in c.border: wlr_scene_node_set_enabled(addr border.node, false)
  when defined(sceneFx):
    if c.roundedBorder != nil: wlr_scene_node_set_enabled(addr c.roundedBorder.node, false)
  if c.titlebar != nil: wlr_scene_node_set_enabled(addr c.titlebar.node, false)
  if c.stackBadge != nil: wlr_scene_node_set_enabled(addr c.stackBadge.node, false)
  wlr_scene_node_set_enabled(addr c.scene_surface.node, false)
  if c.xdgPopups != nil: wlr_scene_node_set_enabled(addr c.xdgPopups.node, false)
  c.zoneMoveOrigin = c.current
  c.zoneMoveMs = zoneMoveDuration(c.current, c.geom)
  c.zoneMoveStart = zoneAnimationNow()
  c.zoneMoveLanded = false
  inc c.mon.zoneMoves
  wlr_output_schedule_frame(c.mon.wlr_output)
  true
