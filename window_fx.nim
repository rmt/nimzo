# Keep display-only effects on the window scene, not its capture scene.
const
  WindowCornerRadius = 8.cint
  WindowShadowPad = 16.cint
  WindowShadowOffset = 3.cint
  WindowShadowColor = [0.cfloat, 0, 0, 0.65]

proc frameCorners(top, bottom: cint): fx_corner_radii =
  fx_corner_radii(top_left: uint16(top), top_right: uint16(top),
    bottom_left: uint16(bottom), bottom_right: uint16(bottom))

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
      width: width, height: height), corners: frameCorners(radius, radius)))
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

proc roundWindowContent(node: ptr wlr_scene_node; x, y: cint; content: wlr_box;
    radius: cint; apply: bool): bool =
  let left = x + node.x
  let top = y + node.y
  case node.type_field
  of WLR_SCENE_NODE_TREE:
    let children = addr wlr_scene_tree_from_node(node).children
    var child = wl_list_first_link(children, cast[ptr wlr_scene_node](nil))
    while wl_list_more_link(child, children):
      if (apply or child.enabled) and
          not roundWindowContent(child, left, top, content,
            (if node.enabled: radius else: 0.cint), apply):
        return false
      child = wl_list_next_link(child)
  of WLR_SCENE_NODE_BUFFER:
    let buffer = wlr_scene_buffer_from_node(node)
    var corners: fx_corner_radii
    if radius > 0 and node.enabled and
        (buffer.buffer != nil or buffer.WLR_PRIVATE.texture != nil):
      var (w, h) = (buffer.dst_width, buffer.dst_height)
      if w <= 0 or h <= 0:
        (w, h) = (buffer.WLR_PRIVATE.buffer_width, buffer.WLR_PRIVATE.buffer_height)
        if (ord(buffer.transform) and 1) != 0: swap(w, h)
      let right = left + w
      let bottom = top + h
      let edge = content.x + content.width
      let base = content.y + content.height
      if bottom > base - radius and top < base:
        let hitsLeft = left < content.x + radius and right > content.x
        let hitsRight = left < edge and right > edge - radius
        # A buffer mask is relative to that buffer, not the window tree.
        # Do not round a frame if a subsurface crosses a corner we can't mask.
        if hitsLeft or hitsRight:
          if buffer.WLR_PRIVATE.is_single_pixel_buffer or bottom != base or
              min(w, h) < 2 * radius or (hitsLeft and left != content.x) or
              (hitsRight and right != edge): return false
          if hitsLeft: corners.bottom_left = uint16(radius)
          if hitsRight: corners.bottom_right = uint16(radius)
          fx_corner_radii_transform(buffer.transform, addr corners)
    if apply: wlr_scene_buffer_set_corner_radii(buffer, corners)
  else: discard
  true

proc updateWindowEffects(c: ptr Client) =
  if not activeConfig.windowShadows and not activeConfig.windowRoundedCorners and
      c.windowRadius == 0 and c.windowShadow == nil: return
  let (width, height) = (c.current.width, c.current.height)
  let border = cint(c.bw)
  let top = client_top_inset(c)
  let content = wlr_box(x: border, y: top, width: width - 2 * border,
    height: height - top - border)
  var radius = 0.cint
  if activeConfig.windowRoundedCorners and c.isfullscreen == 0 and
      c.titlebar != nil and c.titlebar.node.enabled and client_wants_titlebar(c):
    radius = max(0.cint, min(WindowCornerRadius, min(width div 2,
      min((height - top) div 2, TitlebarHeight div 2))))
    let inner = max(0.cint, radius - border)
    if inner > 0 and (content.width < 2 * inner or content.height < 2 * inner or
        not roundWindowContent(addr c.scene_surface.node, 0, 0, content, inner, false)):
      radius = 0
  let roundedBorder = radius > 0 and border > 0
  if roundedBorder and c.roundedBorder == nil:
    # Use the rounded cutout only for the bottom corners. The straight
    # sides should use the same output clipping as a square frame.
    c.roundedBorder = wlr_scene_rect_create(c.scene, width, height - top, c.border[1].color)
    if c.roundedBorder == nil: radius = 0
    else:
      c.roundedBorder.node.data = c
      wlr_scene_node_place_above(addr c.roundedBorder.node, addr c.border[1].node)
  if radius > 0 or c.windowRadius > 0:
    let radiusChanged = c.windowRadius != radius
    let inner = max(0.cint, radius - border)
    discard roundWindowContent(addr c.scene_surface.node, 0, 0, content, inner, true)
    if c.titlebar != nil:
      wlr_scene_buffer_set_corner_radii(c.titlebar, frameCorners(radius, 0))
    c.windowRadius = radius
    if radiusChanged and border > 0: updateTitlebar(c, force = true)
    updateBadgeCorners(c)
  if c.roundedBorder != nil:
    let enabled = radius > 0 and border > 0
    if enabled:
      let rect = c.roundedBorder
      let capHeight = max(border, radius)
      let capTop = height - capHeight
      wlr_scene_node_set_position(addr rect.node, 0, capTop)
      wlr_scene_rect_set_size(rect, width, capHeight)
      wlr_scene_rect_set_corner_radii(rect, frameCorners(0, radius))
      wlr_scene_rect_set_clipped_region(rect, clipped_region(
        area: wlr_box(x: border, width: content.width, height: capHeight - border),
        corners: frameCorners(0, max(0.cint, radius - border))))
      wlr_scene_node_set_enabled(addr c.border[1].node, false)
      for i in 2 .. 3:
        wlr_scene_rect_set_size(c.border[i], border, capTop - top)
    wlr_scene_node_set_enabled(addr c.roundedBorder.node, enabled)
  updateWindowShadow(c, width, height, radius)

proc scaleFrameCorners(corners: fx_corner_radii; scale: float64): fx_corner_radii =
  template scaled(v: uint16): uint16 = uint16(clamp(round(v.float64 * scale), 0.0, high(uint16).float64))
  fx_corner_radii(top_left: scaled(corners.top_left), top_right: scaled(corners.top_right),
    bottom_left: scaled(corners.bottom_left), bottom_right: scaled(corners.bottom_right))
