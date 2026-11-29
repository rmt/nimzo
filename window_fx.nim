# Keep display-only effects on the window scene, not its capture scene.
const
  WindowCornerRadius = 8.cint
  WindowShadowPad = 16.cint
  WindowShadowOffset = 3.cint
  WindowShadowColor = [0.cfloat, 0, 0, 0.65]

proc titlebarCorners(radius: cint): fx_corner_radii =
  fx_corner_radii(top_left: uint16(radius), top_right: uint16(radius))

proc updateWindowShadow(c: ptr Client; width, height, radius: cint) =
  if not activeConfig.windowShadows or c.isfullscreen != 0 or width <= 0 or height <= 0:
    if c.windowShadow != nil: wlr_scene_node_set_enabled(addr c.windowShadow.node, false)
    return
  let w = width + 2 * WindowShadowPad
  let h = height + 2 * WindowShadowPad
  if c.windowShadow == nil:
    c.windowShadow = wlr_scene_shadow_create(c.scene, w, h, radius,
      cfloat(WindowShadowPad), WindowShadowColor)
    if c.windowShadow == nil: return
    let node = addr c.windowShadow.node
    wlr_scene_node_set_position(node, -WindowShadowPad, WindowShadowOffset - WindowShadowPad)
    wlr_scene_node_lower_to_bottom(node)
  else:
    wlr_scene_shadow_set_size(c.windowShadow, w, h)
    wlr_scene_shadow_set_corner_radius(c.windowShadow, radius)
  wlr_scene_shadow_set_clipped_region(c.windowShadow, clipped_region(
    area: wlr_box(x: WindowShadowPad, y: WindowShadowPad - WindowShadowOffset,
      width: width, height: height), corners: titlebarCorners(radius)))
  wlr_scene_node_set_enabled(addr c.windowShadow.node, true)

proc updateBadgeCorners(c: ptr Client) =
  if c.stackBadge == nil: return
  let badge = c.stackBadge
  let atTop = badge.node.y == 0
  let corners = fx_corner_radii(
    top_left: (if atTop and badge.node.x == 0: uint16(c.windowRadius) else: 0'u16),
    top_right: (if atTop and badge.node.x + badge.dst_width == c.current.width:
      uint16(c.windowRadius) else: 0'u16))
  wlr_scene_buffer_set_corner_radii(badge, corners)

proc updateWindowEffects(c: ptr Client) =
  if not activeConfig.windowShadows and not activeConfig.windowRoundedCorners and
      c.windowRadius == 0 and c.windowShadow == nil: return
  let (width, height) = (c.current.width, c.current.height)
  var radius = 0.cint
  if activeConfig.windowRoundedCorners and c.isfullscreen == 0 and
      c.titlebar != nil and c.titlebar.node.enabled and client_wants_titlebar(c):
    radius = max(0.cint, min(WindowCornerRadius, min(width div 2, TitlebarHeight div 2)))
  if radius > 0 or c.windowRadius > 0:
    let radiusChanged = c.windowRadius != radius
    if c.titlebar != nil:
      wlr_scene_buffer_set_corner_radii(c.titlebar, titlebarCorners(radius))
    c.windowRadius = radius
    if radiusChanged and c.bw > 0: updateTitlebar(c, force = true)
    updateBadgeCorners(c)
  updateWindowShadow(c, width, height, radius)

proc scaleTitlebarCorners(corners: fx_corner_radii; scale: float64): fx_corner_radii =
  template scaled(v: uint16): uint16 = uint16(clamp(round(v.float64 * scale), 0.0, high(uint16).float64))
  fx_corner_radii(top_left: scaled(corners.top_left), top_right: scaled(corners.top_right))
