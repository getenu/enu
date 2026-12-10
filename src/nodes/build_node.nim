import std/[tables, bitops, times, options, sets, hashes, os, math, monotimes]
import pkg/godot except print, Color
import
  godotapi/[
    node, spatial, voxel_terrain, voxel_mesher_blocky, voxel_mesher,
    voxel_tool, voxel_library, voxel_buffer, voxel_server, shader_material,
    resource_loader, packed_scene, ray_cast, mesh,
  ]
import core, models/[things, builds, colors, voxels], gdutils
import ./queries, ./voxel_library_registry, ./build_node_frames

const
  highlight_glow = 1.0
  default_glow = 0.0
  error_flash_time = 0.5.seconds
  PULSE_LOW = 0.1
  PULSE_HIGH = 1.5
  PULSE_PERIOD = 2.0
    ## Seconds per cycle of the glow on a unit that's selected (code mode)
    ## or will take the next block.
  SELECTION_TINT = 0.6
    ## How far a selected unit's glow leans toward blue.
  WHITE_EMISSION = init_color(1.0, 1.0, 1.0, 1.0)

proc pulse_glow(): float =
  ## The selection glow right now, shared by every unit so they pulse together.
  let seconds = get_mono_time().ticks.float / 1e9
  let wave = 0.5 - 0.5 * cos(2 * PI * seconds / PULSE_PERIOD)
  PULSE_LOW + (PULSE_HIGH - PULSE_LOW) * wave

# Material iteration reads the terrain node's own slots (bounded by the
# engine's MAX_MATERIALS = 8), never the (dynamically growing) library and
# never shared.materials — the node's assignments are the ground truth for
# what's rendering, whatever the Shared has been through.
template each_material(self, i, m, body: untyped) =
  for i in 0 .. 7:
    let m = self.get_material(i).as(ShaderMaterial)
    if not ?m:
      break
    body

let prefill_disabled = get_env("ENU_NO_PREFILL") == "1"
  ## A/B switch: disable the enu_chunk_bytes prefill so paged-in blocks take
  ## the old paint-after-load path (perf comparison).
let perf_log = get_env("ENU_PERF_LOG") != ""
# Compare what the terrain shows with the model (`check_display`). On unless
# built with -d:skip_checks (dist builds and benchmarks); ENU_CHECK_DISPLAY=0
# turns it off at run time.
when defined(skip_checks):
  const display_checks = false
else:
  let display_checks = get_env("ENU_CHECK_DISPLAY") != "0"
const
  DISPLAY_CHECKS_PER_FRAME = 4
    ## chunks compared per frame across every build; the rest wait their turn
  DISPLAY_VISITS_PER_FRAME = 32
    ## chunks looked at per frame across every build, compared or not
  DISPLAY_RECHECK_INTERVAL = init_duration(milliseconds = 100)
    ## how often, across every build, a chunk whose model hasn't changed since
    ## it last matched is compared again, to catch a stray paint over a chunk
    ## the model left alone
var display_checks_left {.threadvar.}: int
var display_checks_refill_at {.threadvar.}: MonoTime
var display_nodes {.threadvar.}: seq[VoxelTerrain]
  ## every BuildNode being checked (as its base: the type isn't declared yet)
var display_cursor {.threadvar.}: int

var build_scene {.threadvar.}: PackedScene
var shader {.threadvar.}: Shader
var hidden_shader {.threadvar.}: Shader

proc to_pool_byte_array(s: string): PoolByteArray =
  result = new_pool_byte_array()
  result.set_len(s.len)
  for i in 0 ..< s.len:
    result[i] = s[i].byte

proc color_resolver(model: Build): ColorIndexResolver =
  # Its own proc so the closure doesn't share setup's environment, which holds
  # the node: the node keeps the resolver, so the two would hold each other.
  # Memoized: palette indices never re-map (the palette is append-only),
  # and slot_for hashes a Color per call — far too hot for per-voxel
  # resolution in the frame drain (profiled at ~13% of main during paging).
  var slot_memo = init_table[int, int64]()
  result = proc(color_index: int): int64 =
    slot_memo.with_value(color_index, memoized):
      return memoized[]
    result = slot_for(resolve_color(model.shared, color_index))
    slot_memo[color_index] = result

gdobj BuildNode of VoxelTerrain:
  var
    model* {.cursor.}: Build
    resolver: ColorIndexResolver
    transform_zid: EID
    # A model transform change is recorded here and applied in physics_process,
    # not in the watch (which fires on the render tick), so the node moves on the
    # same 60Hz tick as riders read it — smooth riding. Only set on a real model
    # change, so it never overwrites a node-side edit (those sync node->model in
    # process, with the watch paused).
    pending_transform: Option[Transform]
    positioned: bool # initial placement applied? (see the transform watch)
    default_view_distance: int
    own_materials: bool
      ## Using copies of the shared materials, so a color override on this
      ## build doesn't recolor the others in its tree.
    toggle_error_highlight_at = MonoTime.high
    error_highlight_on: bool
    next_stats_log: MonoTime
    display_check_queue, display_recheck_queue: seq[Vector3]
    display_reported: HashSet[(Vector3, int)]
    display_recheck_at: MonoTime
    display_registered: bool
    display_visits_this_frame: int
    display_pass_ok: bool
      ## Every chunk of the current pass through the check queue has matched
      ## the frame `display_pass_frame` without needing a fresh compare.
    display_pass_frame: int
    display_clean: Table[Vector3, Hash]
      ## the model content (`display_content`) each chunk last matched
    stream_floor_until: MonoTime
    stream_floor_expired: bool
    prefill_hits, prefill_misses: int
    prefill_gated, prefill_miss_with_data: int
      ## Perf-log breakdown of misses: requests refused before the store was
      ## consulted (no model yet / palette unpublished), and requests the
      ## store answered empty although it holds data for that chunk. Both
      ## should be 0; nonzero means paged-in blocks took the slow
      ## paint-after-load path they didn't have to.
    palette_published: bool
      ## setup() has published the palette->slot map to the engine. Until then
      ## the streaming thread can't resolve a served chunk's static colors, so
      ## prefill holds off (returns empty) — a block that pages in during the
      ## add_child->setup window takes the paint-after-load path instead of
      ## meshing from an unresolvable blob (which renders empty and, because the
      ## edit_prefilled hint suppresses the later repaint, would stay empty).
    loaded_chunks: HashSet[Vector3]
    edit_prefilled: HashSet[Vector3]
      ## Chunks prefilled from edit_snapshots because packed_chunks hadn't
      ## synced yet (see store.prefill_bytes). The persisted snapshot equals the
      ## packed one for these, so when packed_chunks finally streams in its watch
      ## must NOT repaint them on the main thread — that redundant paint was the
      ## load-time bog-down. Cleared on the first (non-modified) packed arrival
      ## and on page-out.
    prefilled_chunks: Table[Vector3, tuple[count, frame_id: int]]
      ## Chunks the request-time hook (enu_chunk_bytes) answered with real bytes,
      ## so the streaming thread prefilled the engine block with them, mapped to
      ## the served content's voxel count and the frame it came from. Consumed
      ## by on_block_loaded to skip the now-redundant snapshot + delta paints
      ## while still crediting rendered_voxel_count. See docs/notes/voxel-stream-loading.md.
    tracked_delta_seqs: Table[FrameChunk, EID]
    renderer: VoxelRenderer
    paging_logged: bool
    data_logged: bool
    holding_bakes: bool
    frames: FramePlayer
      ## Frame-animation playback (save/play flipbooks). Owns the mesh cache
      ## and per-chunk display bookkeeping; see build_node_frames.nim. Created
      ## in setup once the renderer/resolver exist.
    next_warm_log: MonoTime
    show_deferred: bool
      ## The frame on screen changed during ASAP drawing; flip once it ends.

  proc init*() =
    self.bind_signals self, "block_loaded", "block_unloaded",
      "frame_mesh_baked", "mesh_block_created"
    self.default_view_distance = self.max_view_distance.int

  proc set_color_override(color: Color) =
    let on = color.a > 0
    if on and not self.own_materials:
      self.each_material(i, m):
        self.set_material(i, m.duplicate.as(ShaderMaterial))
      self.own_materials = true
    self.each_material(i, m):
      if on:
        m.set_shader_param("color_override", color.to_variant)
      m.set_shader_param(
        "color_override_amount", (if on: 1.0 else: 0.0).to_variant
      )

  proc prepare_materials() =
    let start = get_mono_time()
    if self.model.shared.materials.len == 0:
      for i in 0 .. int.high:
        let m = self.get_material(i)
        if not ?m:
          break
        else:
          let m = m.duplicate.as(ShaderMaterial)
          m.set_shader_param("emission_energy", default_glow.to_variant)
          self.model.shared.materials.add(m)

    for i, material in self.model.shared.materials:
      self.set_material(i, material)
    self.own_materials = false
    self.set_color_override(self.model.color_override)
    let took = (get_mono_time() - start).in_milliseconds
    if took > 5:
      warn "prepare_materials slow", ms = took, unit = self.model.id

  proc showing(fc: FrameChunk): bool =
    ## Whether the terrain holds this frame's chunk as is: the frame on screen
    ## while nothing plays. Other frames' changes go to the frame player.
    fc.frame == self.model.voxels.frame_id and self.model.playback.fps <= 0

  proc watch_delta_seq(fc: FrameChunk, delta_seq: Ed[seq[DeltaUpdate]]) =
    if fc in self.tracked_delta_seqs:
      return
    let chunk_id = fc.loc

    let zid = delta_seq.watch:
      if added and not self.showing(fc):
        self.frames.chunk_changed(fc)
      elif added:
        self.frames.chunk_changed(fc)
        if chunk_id in self.loaded_chunks:
          var painted = 0
          if ASAP_MODE in self.model.global_flags:
            painted = self.renderer.buffer_delta(chunk_id, change.item)
          elif ?self.renderer.voxel_tool:
            painted = render_delta_direct(
              self.renderer.voxel_tool, chunk_id, change.item, self.resolver
            )
            flush_registry()
          self.model.rendered_voxel_count =
            self.model.rendered_voxel_count + painted
        else:
          # Delta appended while the chunk is still paging in: the prefilled
          # buffer was composed at request time and predates it, so drop the hint
          # and let on_block_loaded repaint the fresh state instead of skipping.
          self.prefilled_chunks.del chunk_id

    self.tracked_delta_seqs[fc] = zid

  proc selected(): bool =
    HIGHLIGHT in self.model.local_flags or JOIN_TARGET in self.model.local_flags

  proc set_glow(glow: float) =
    self.each_material(i, m):
      m.set_shader_param("emission_energy", glow.to_variant)

  proc set_highlight() =
    self.each_material(i, m):
      m.set_shader_param(
        "tint_emission", (not self.error_highlight_on).to_variant
      )
      # the error flash glows red; otherwise the glow is the voxel's color
      m.set_shader_param(
        "emission",
        (if self.error_highlight_on: ACTION_COLORS[RED] else: WHITE_EMISSION).to_variant,
      )

      if HIGHLIGHT_ERROR in self.model.global_flags and self.error_highlight_on:
        m.set_shader_param("emission_energy", highlight_glow.to_variant)
      elif self.selected:
        m.set_shader_param(
          "emission_energy", max(self.model.glow, pulse_glow()).to_variant
        )
      else:
        m.set_shader_param("emission_energy", self.model.glow.to_variant)
      m.set_shader_param(
        "glow_tint_amount",
        (if self.selected: SELECTION_TINT else: 0.0).to_variant,
      )

  proc set_visibility() =
    if VISIBLE in self.model.global_flags:
      self.visible = true

      self.each_material(i, material):
        material.shader = shader
    elif VISIBLE notin self.model.global_flags and GOD in state.player.flags:
      self.visible = true

      self.each_material(i, material):
        material.shader = hidden_shader
    else:
      self.visible = false

  method on_mesh_block_created(chunk_id: Vector3) =
    ## A mesh block was (re)created by viewer pairing. Any display state the
    ## frame player recorded for it belonged to the previous block instance —
    ## forget it, so the next flip re-queues and re-installs. Without this,
    ## chunks re-entering pairing range keep a stale "shown" entry and render
    ## whatever the pipeline meshed from data until their LOD target changes.
    if ?self.frames:
      self.frames.forget_display(chunk_id)

  method on_frame_mesh_baked(chunk_id: Vector3, tag: int, mesh: Mesh) =
    ## Godot signal callback (bind_signals "frame_mesh_baked") — hand the bake
    ## to the frame player.
    if ?self.frames:
      self.frames.on_mesh_baked(chunk_id, tag, mesh)

  proc publish_palette_slots() =
    ## Push the build's static-palette-index -> engine voxel slot mapping to the
    ## terrain so the streaming thread can resolve paged-in chunks off-main. The
    ## palette (shared with the unit) lists every static color the build renders,
    ## in static-index order; named colors resolve as identity in the engine.
    if not ?self.model.shared:
      return
    let slots = new_pool_int_array()
    for color in self.model.shared.palette:
      slots.add slot_for(color).cint
    self.set_enu_palette_slots(slots)

  proc enu_chunk_bytes*(block_position: Vector3): PoolByteArray {.gdExport.} =
    ## Request-time hook (main thread, Ed-safe): hand the streaming pool this
    ## block's packed bytes so it's prefilled with real data and meshes once. An
    ## empty result means "not resident" — the engine falls back to an empty
    ## block and today's paint-after-load path carries it.
    ## ENU_NO_PREFILL=1 disables the hook for prefill-vs-paint A/B measurement.
    result = new_pool_byte_array()
    if not ?self.model or prefill_disabled or not self.palette_published:
      if not prefill_disabled:
        inc self.prefill_gated
      return
    let fc: FrameChunk = (self.model.voxels.frame_id, block_position)
    let bytes = self.model.voxels.prefill_bytes(block_position)
    if bytes.len == 0:
      let key: EditKey = (self.model.id, fc.frame, block_position)
      if fc in self.model.voxels.packed_chunks or (
        ?self.model.voxels.edit_snapshots and
        key in self.model.voxels.edit_snapshots
      ):
        inc self.prefill_miss_with_data
    if bytes.len > 0:
      self.prefilled_chunks[block_position] =
        (PackedChunk(data: bytes).voxel_count, fc.frame)
      # Served from edit_snapshots (packed_chunks hadn't synced yet): remember
      # it so the later packed_chunks sync doesn't repaint it on the main thread.
      if fc notin self.model.voxels.packed_chunks:
        self.edit_prefilled.incl block_position
      result = to_pool_byte_array(bytes)

  proc display_mismatch(chunk_id: Vector3): tuple[model, shown, differ: int] =
    ## Cells where the terrain's voxels disagree with the model's content
    ## for this chunk of the frame on screen (filled vs empty).
    let fc: FrameChunk = (self.model.voxels.frame_id, chunk_id)
    let snapshot = self.model.voxels.chunk_bytes(fc)
    let buffer = gdnew[VoxelBuffer]()
    buffer.create(ChunkDim, ChunkDim, ChunkDim)
    self.renderer.voxel_tool.copy(chunk_id * ChunkDim, buffer, 1)
    var cells: array[CHUNK_VOLUME, PackedVoxel]
    if not snapshot.is_empty:
      cells = decode_chunk(snapshot)
    for linear in 0 ..< CHUNK_VOLUME:
      let p = from_linear(linear)
      let shown = buffer.get_voxel(p.x.int64, p.y.int64, p.z.int64) != 0
      # holes, and script blocks drawn in the eraser color, paint as air
      let model = not cells[linear].renders_as_air and
        unpack_voxel(cells[linear])[0] != ERASER.ord
      if model: inc result.model
      if shown: inc result.shown
      if model != shown: inc result.differ

  proc display_content(chunk_id: Vector3): Option[Hash] =
    ## Identifies the model's content for this chunk of the frame on screen,
    ## cheaply. None while writes are still buffered.
    let voxels = self.model.voxels
    let fc: FrameChunk = (voxels.frame_id, chunk_id)
    if fc in voxels.pending_chunks:
      return
    var h = hash(fc)
    if fc in voxels.packed_chunks:
      h = h !& hash(voxels.packed_chunks[fc].data)
    if fc in voxels.chunk_deltas:
      h = h !& hash(voxels.chunk_deltas[fc].len)
    some(!$h)

  proc display_checked(frame: int) =
    ## Publish the checked frame from the side that runs the build's script
    ## (or, for a script-less build, the server), as pending_block_updates is.
    let owner = self.model.code.owner
    let publishes =
      owner == state.worker_ctx_name or
      (owner == "" and state.server_ctx_name == state.worker_ctx_name)
    if publishes and self.model.display_checked_frame != frame:
      self.model.display_checked_frame = frame

  proc check_display_chunk(chunk_id: Vector3, content: Option[Hash]) =
    let playing = self.model.playback.fps > 0
    let frame = self.model.current_frame
    self.display_clean.del chunk_id
    var (model, shown, differ) =
      if playing: (0, 0, 0) else: self.display_mismatch(chunk_id)
    if self.frames.stale_mesh(chunk_id):
      # the frame player's mesh is another frame's content
      shown = -1
      inc differ
    if differ == 0:
      self.display_reported.excl (chunk_id, frame)
      if content.is_some:
        self.display_clean[chunk_id] = content.get
    else:
      self.display_pass_ok = false
      self.display_checked(-1)
    if differ != 0 and (chunk_id, frame) notin self.display_reported:
      self.display_reported.incl (chunk_id, frame)
      inc display_mismatches
      warn "DISPLAY MISMATCH", unit = self.model.id, chunk_id, frame,
        playing, model, shown, differ
      state.err \"DISPLAY MISMATCH {self.model.id} chunk {chunk_id} " &
        \"frame {frame}: model {model} shown {shown}"

  proc finish_display_pass() =
    ## A full pass where nothing changed and nothing differed means the
    ## screen shows the frame: publish it. Then start the next pass.
    let frame = self.model.current_frame
    let playing = self.model.playback.fps > 0
    if self.display_pass_ok and self.display_pass_frame == frame and
        not (playing and self.frames.display_pending):
      self.display_checked(frame)
    else:
      self.display_checked(-1)
    self.display_pass_ok = true
    self.display_pass_frame = frame

  proc next_display_chunk(queue: var seq[Vector3]): Option[Vector3] =
    ## The next loaded chunk in `queue`, refilled from the loaded chunks
    ## when it runs out. None when nothing is loaded.
    while true:
      if queue.len == 0:
        for chunk_id in self.loaded_chunks:
          queue.add chunk_id
        if queue.len == 0:
          return
      let chunk_id = queue.pop
      if chunk_id in self.loaded_chunks:
        return some(chunk_id)
      self.display_clean.del chunk_id

  proc display_paused(): bool =
    ## Work we know is in flight: nothing to hold the screen to yet.
    not ?self.renderer.voxel_tool or RESETTING in self.model.global_flags or
      ASAP_MODE in self.model.global_flags

  proc display_visit(): bool =
    ## Look at this build's next chunk, comparing it if its model changed
    ## since it last matched. False when the build has nothing more to look
    ## at this frame.
    if not ?self.model or not ?self.renderer:
      return false # being set up or torn down
    if self.display_paused:
      self.display_reported.clear()
      self.display_clean.clear()
      self.display_pass_ok = false
      self.display_checked(-1)
      return false
    if self.display_visits_this_frame >= self.loaded_chunks.len:
      return false
    if self.display_check_queue.len == 0:
      self.finish_display_pass()
    let next = self.next_display_chunk(self.display_check_queue)
    if next.is_none:
      return false
    let chunk_id = next.get
    inc self.display_visits_this_frame
    if self.model.playback.fps > 0:
      # playing: only the frame player's bookkeeping is checked, which is cheap
      self.check_display_chunk(chunk_id, none(Hash))
      return true
    let content = self.display_content(chunk_id)
    if content.is_some and chunk_id in self.display_clean and
        self.display_clean[chunk_id] == content.get:
      return true
    if display_checks_left == 0:
      self.display_check_queue.add chunk_id # first in line next frame
      return false
    # changed since it last matched: this pass can't vouch for the frame
    self.display_pass_ok = false
    dec display_checks_left
    self.check_display_chunk(chunk_id, content)
    true

  proc display_recheck(now: MonoTime) =
    ## Compare one chunk whatever its model did, every so often.
    if not ?self.model or not ?self.renderer or self.display_paused or display_checks_left == 0 or
        now < self.display_recheck_at:
      return
    let next = self.next_display_chunk(self.display_recheck_queue)
    if next.is_some:
      self.display_recheck_at =
        now + DISPLAY_RECHECK_INTERVAL * max(display_nodes.len, 1)
      dec display_checks_left
      let content =
        if self.model.playback.fps > 0: none(Hash)
        else: self.display_content(next.get)
      self.check_display_chunk(next.get, content)

  proc check_display() =
    ## Once a frame, for every build: report a chunk the screen shows
    ## differently from the model's frame on screen, the moment it's seen.
    ## Painting is synchronous with the model's changes, so outside of work we
    ## know is in flight (chunks still loading, ASAP drawing, a reset, the frame
    ## player's queue) the two must match. While nothing plays, the terrain's
    ## voxels must be the model's. While playing, each chunk's mesh must be the
    ## current frame's.
    ##
    ## The cost stays flat however much is loaded: builds take turns looking at
    ## one chunk at a time under a shared per-frame budget, starting from a
    ## different build each frame. A chunk whose model hasn't changed since it
    ## last matched is skipped; a separate, slower sweep rechecks those.
    if not self.display_registered:
      self.display_registered = true
      display_nodes.add VoxelTerrain(self)
    let now = get_mono_time()
    if now < display_checks_refill_at:
      return
    display_checks_refill_at = now + init_duration(milliseconds = 16)
    display_checks_left = DISPLAY_CHECKS_PER_FRAME
    let first = display_cursor mod display_nodes.len
    display_cursor = first + 1
    var turn: seq[BuildNode]
    for node in display_nodes[first ..^ 1] & display_nodes[0 ..< first]:
      turn.add BuildNode(node)
    for node in turn:
      node.display_visits_this_frame = 0
    var visits_left = DISPLAY_VISITS_PER_FRAME
    var looking = turn
    while visits_left > 0 and looking.len > 0:
      var more: seq[BuildNode]
      for node in looking:
        if visits_left == 0:
          break
        if node.display_visit():
          dec visits_left
          more.add node
      looking = more
    for node in turn:
      node.display_recheck(now)

  proc repaint_chunk(chunk_id: Vector3) =
    ## Make the terrain hold exactly the model's content for this chunk of the
    ## frame on screen, whatever it showed before.
    let fc: FrameChunk = (self.model.voxels.frame_id, chunk_id)
    let snapshot = self.model.voxels.chunk_bytes(fc)
    if ?self.renderer.voxel_tool:
      if snapshot.is_empty:
        erase_chunk_direct(self.renderer.voxel_tool, chunk_id)
      else:
        render_snapshot_replace(
          self.renderer.voxel_tool, chunk_id, snapshot, self.resolver
        )

  method on_block_loaded(chunk_id: Vector3) =
    let start = get_mono_time()
    if ?self.model:
      self.loaded_chunks.incl(chunk_id)
      self.display_clean.del chunk_id
      self.display_pass_ok = false
      self.display_checked(-1)
      # Consume the request-time hint: was this block prefilled with its data?
      var prefill: tuple[count, frame_id: int]
      let prefilled = self.prefilled_chunks.pop(chunk_id, prefill)
      let prefill_credit = prefill.count
      if prefilled:
        inc self.prefill_hits
        # The engine expanded the served bytes into this block; the paints
        # below are skipped for prefilled blocks, so credit their voxels here
        # or rendered_voxel_count never converges on the model count.
        self.model.rendered_voxel_count =
          self.model.rendered_voxel_count + prefill_credit
      else:
        inc self.prefill_misses

      if SERVER notin state.local_flags:
        # Voxel paging: the engine's view streaming is the demand signal. A
        # block entering view pulls its chunk data from the server (no-op if
        # already loaded; a miss leaves a per-key subscription behind, so
        # someone building here pops in). The tables are LAZY — they arrive
        # as empty handles with the thing.
        for id in self.model.frame_order.ids:
          self.model.voxels.packed_chunks.request((id, chunk_id))
          self.model.voxels.chunk_deltas.request((id, chunk_id))
        if not self.paging_logged:
          self.paging_logged = true
          # One line per build: paired with "voxel data arriving" below, a
          # build that requests but never receives is visible in the logs.
          info "voxel paging", thing = self.model.id

      # While playing, the frame player gives the fresh chunk its content:
      # painting the shown frame would schedule a remesh that lands after
      # (and overwrites) a directly-set cached frame mesh.
      let playing =
        self.model.playback.fps > 0 and ASAP_MODE notin self.model.global_flags
      # A block prefilled with a frame that has since left the screen (a run's
      # first frame change can land while its blocks page in) is repainted.
      let stale = prefilled and prefill.frame_id != self.model.voxels.frame_id
      let displaying_frame = playing or stale
      let fc: FrameChunk = (self.model.voxels.frame_id, chunk_id)

      if fc in self.model.voxels.packed_chunks and not displaying_frame:
        let snapshot = self.model.voxels.packed_chunks[fc]
        var painted = 0
        if prefilled and ASAP_MODE in self.model.global_flags:
          # Prefilled: the engine block already holds this exact content — an
          # ASAP buffer copy would be a redundant repaint AND double-count the
          # voxels (prefill_credit above already counted them). Worse, the
          # buffered paste only flushes when the script side runs (is_local /
          # end_asap), so it left renderer.dirty stuck at 1 for pre-script
          # builds — deadlocking any load gate waiting on pending == 0.
          discard
        elif ASAP_MODE in self.model.global_flags:
          painted = self.renderer.buffer_snapshot(chunk_id, snapshot)
        elif prefilled:
          # Prefilled: the streaming thread already expanded this content into the
          # engine block, which meshed once. Skip the redundant paint — this is the
          # flash/double-mesh the whole change removes. (Counted above via
          # prefill_credit, not here.)
          discard
        elif ?self.renderer.voxel_tool:
          painted = render_snapshot_direct(
            self.renderer.voxel_tool, chunk_id, snapshot, self.resolver
          )
        self.model.rendered_voxel_count =
          self.model.rendered_voxel_count + painted

      if fc in self.model.voxels.chunk_deltas:
        let delta_seq = self.model.voxels.chunk_deltas[fc]
        if ?delta_seq:
          if not displaying_frame:
            var painted = 0
            for delta in delta_seq:
              if prefilled:
                # prefill_bytes composed these deltas into the served bytes —
                # the engine block already shows them (see the snapshot skip
                # above for why buffering them anyway would deadlock a gate).
                discard
              elif ASAP_MODE in self.model.global_flags:
                painted = painted + self.renderer.buffer_delta(chunk_id, delta)
              elif ?self.renderer.voxel_tool:
                # prefilled blocks already carry these deltas (prefill_bytes
                # composed them in) — repainting would force a second mesh.
                painted = painted + render_delta_direct(
                  self.renderer.voxel_tool, chunk_id, delta, self.resolver
                )
            if painted > 0:
              self.model.rendered_voxel_count =
                self.model.rendered_voxel_count + painted

          self.watch_delta_seq(fc, delta_seq)
      flush_registry()
      if playing:
        # give the fresh chunk its frame content on the next drain
        self.frames.show_chunk(chunk_id, self.model.current_frame)
      elif stale:
        self.repaint_chunk(chunk_id)
      let took = (get_mono_time() - start).in_milliseconds
      if took > 10:
        warn "on_block_loaded slow", ms = took, unit = self.model.id

  method on_block_unloaded(chunk_id: Vector3) =
    if ?self.model:
      self.loaded_chunks.excl(chunk_id)
      self.edit_prefilled.excl(chunk_id)
      if SERVER notin state.local_flags:
        # Out of view: page out. Evicts locally (the excl above keeps the
        # REMOVED watch from erasing an already-dropped block) and retracts
        # our per-key interest upstream — never touches the authority's data.
        for id in self.model.frame_order.ids:
          self.model.voxels.packed_chunks.release((id, chunk_id))
          self.model.voxels.chunk_deltas.release((id, chunk_id))
      self.frames.drop_chunk(chunk_id)

  proc show_current_frame() =
    ## Put `current_frame` on screen. During a reset the terrain is reloading
    ## and picks the frame up as it does; during ASAP drawing the flip waits
    ## for the drawing to end, so the screen never mixes two frames. While
    ## nothing plays, the terrain is painted straight from the model, and the
    ## watches keep it that way: the engine meshes what the data holds. The
    ## frame player only drives playback.
    if RESETTING in self.model.global_flags:
      self.model.target_shown_frame()
    elif ASAP_MODE in self.model.global_flags and self.model.playback.fps <= 0:
      self.show_deferred = true
    elif self.model.playback.fps <= 0:
      self.show_deferred = false
      self.model.target_shown_frame()
      self.frames.reset()
      for chunk_id in self.loaded_chunks:
        self.repaint_chunk(chunk_id)
      flush_registry()
    else:
      self.show_deferred = false
      self.model.target_shown_frame()
      self.frames.render(self.model.current_frame)

  proc set_terrain_bounds(bounds: AABB) =
    # The terrain rejects empty_bounds' negative size; an empty box clips the
    # same nothing.
    self.bounds =
      if bounds == empty_bounds(): init_aabb(vec3(), vec3()) else: bounds

  proc track_changes() =
    self.model.glow_value.watch:
      if added:
        self.set_glow(change.item)

    self.model.color_override_value.watch:
      if added:
        self.set_color_override(change.item)

    self.set_terrain_bounds(self.model.bounds)
    self.model.bounds_value.watch:
      if added:
        notice "changing bounds", new = change.item, id = self.model.id
        self.set_terrain_bounds(change.item)

    # Watch packed_chunks for new snapshots
    self.model.voxels.packed_chunks.watch:
      let fc = change.item.key
      let chunk_id = fc.loc
      if (added or removed) and not self.showing(fc):
        self.frames.chunk_changed(fc)
      elif added:
        self.frames.chunk_changed(fc)
        if not self.data_logged:
          self.data_logged = true
          info "voxel data arriving", thing = self.model.id
        if chunk_id in self.edit_prefilled and not modified:
          # This chunk was already prefilled+meshed from its (identical)
          # edit_snapshot before packed_chunks synced. The arriving snapshot is
          # the same content, so skip the main-thread repaint entirely — that
          # redundant paint over every terrain chunk was the load bog-down. A
          # genuine later change arrives as `modified` and is not skipped.
          self.edit_prefilled.excl chunk_id
        elif chunk_id in self.loaded_chunks:
          # A rewrite (REMOVED+MODIFIED, e.g. voxels.clear() + redraw
          # coalescing in one sync batch) must REPLACE the chunk: painting
          # it additively leaves voxels the new content doesn't cover —
          # visible as stray geometry at the edges of regenerated builds.
          if ASAP_MODE in self.model.global_flags:
            self.renderer.buffer_snapshot(
              chunk_id, change.item.value, replace = modified
            )
          elif ?self.renderer.voxel_tool:
            if modified:
              render_snapshot_replace(
                self.renderer.voxel_tool, chunk_id, change.item.value,
                self.resolver,
              )
            else:
              render_snapshot_direct(
                self.renderer.voxel_tool, chunk_id, change.item.value,
                self.resolver,
              )
        else:
          # Snapshot changed while the chunk is still loading: the prefilled
          # buffer was captured from the previous bytes, so drop the hint and let
          # on_block_loaded paint the fresh snapshot instead of skipping it.
          self.prefilled_chunks.del chunk_id
      elif removed and not modified:
        # Paged out or cleared (a rewrite is REMOVED+MODIFIED and skipped) —
        # clear it from the terrain, and from the ASAP buffer's terrain
        # copy so the next paste can't resurrect it.
        self.frames.chunk_changed(fc)
        if chunk_id in self.loaded_chunks and ?self.renderer.voxel_tool:
          self.renderer.buffer_erase(chunk_id)
          erase_chunk_direct(self.renderer.voxel_tool, chunk_id)

    # Render existing packed_chunks (for clients connecting to existing builds)
    if ?self.renderer.voxel_tool:
      let start = get_mono_time()
      for fc, snapshot in self.model.voxels.packed_chunks:
        if self.showing(fc) and fc.loc in self.loaded_chunks:
          render_snapshot_direct(
            self.renderer.voxel_tool, fc.loc, snapshot, self.resolver
          )
      flush_registry()
      let took = (get_mono_time() - start).in_milliseconds
      if took > 10:
        warn "initial snapshot render slow", ms = took, unit = self.model.id

    # Watch chunk_deltas for new chunks
    self.model.voxels.chunk_deltas.watch:
      let fc = change.item.key
      let chunk_id = fc.loc
      if added and not self.showing(fc):
        let delta_seq = change.item.value
        self.frames.chunk_changed(fc)
        if ?delta_seq:
          self.watch_delta_seq(fc, delta_seq)
      elif added:
        let delta_seq = change.item.value
        self.frames.chunk_changed(fc)
        if ?delta_seq:
          # Render any existing deltas in the new chunk
          if chunk_id in self.loaded_chunks:
            for delta in delta_seq:
              if ASAP_MODE in self.model.global_flags:
                self.renderer.buffer_delta(chunk_id, delta)
              elif ?self.renderer.voxel_tool:
                render_delta_direct(
                  self.renderer.voxel_tool, chunk_id, delta, self.resolver
                )
            flush_registry()
          else:
            # Deltas changed before the chunk finished loading: the prefilled
            # buffer predates them, so drop the hint and let on_block_loaded
            # repaint the fresh state rather than skipping it.
            self.prefilled_chunks.del chunk_id
          # Watch for future deltas
          self.watch_delta_seq(fc, delta_seq)
      elif removed:
        if fc in self.tracked_delta_seqs:
          Ed.thread_ctx.untrack(self.tracked_delta_seqs[fc])
          self.tracked_delta_seqs.del(fc)
        self.frames.chunk_changed(fc)
        if self.showing(fc) and not modified and
            fc notin self.model.voxels.packed_chunks and
            chunk_id in self.loaded_chunks and ?self.renderer.voxel_tool:
          # Paged out a delta-only chunk (never snapshotted): the packed_chunks
          # REMOVED won't fire for it, so erase here.
          self.renderer.buffer_erase(chunk_id)
          erase_chunk_direct(self.renderer.voxel_tool, chunk_id)

    # Render existing chunk_deltas and set up watches
    if ?self.renderer.voxel_tool:
      let start = get_mono_time()
      for fc, delta_seq in self.model.voxels.chunk_deltas:
        if ?delta_seq:
          if self.showing(fc) and fc.loc in self.loaded_chunks:
            for delta in delta_seq:
              render_delta_direct(
                self.renderer.voxel_tool, fc.loc, delta, self.resolver
              )
          self.watch_delta_seq(fc, delta_seq)
      flush_registry()
      let took = (get_mono_time() - start).in_milliseconds
      if took > 10:
        warn "initial delta render slow", ms = took, unit = self.model.id

    self.model.global_flags.watch:
      if (
        change.item == VISIBLE and
        SCRIPT_INITIALIZING notin self.model.global_flags
      ) or SCRIPT_INITIALIZING.removed:
        self.set_visibility
      elif RESETTING.added:
        # the terrain reloads with the frame the run starts on
        self.show_deferred = false
        self.model.target_shown_frame()
        self.frames.reset()
        self.loaded_chunks.clear()
        self.generator = nil
        self.stream = nil
      elif RESETTING.removed:
        self.generator = gdnew[VoxelGeneratorFlat]()
      elif HIGHLIGHT_ERROR.added:
        self.toggle_error_highlight_at = get_mono_time() + error_flash_time
        self.error_highlight_on = true
        self.set_highlight
      elif HIGHLIGHT_ERROR.removed:
        self.toggle_error_highlight_at = MonoTime.high
        self.error_highlight_on = false
        self.set_highlight
      elif change.item == ASAP_MODE:
        if added:
          self.renderer.begin_asap()
          # Only external (EPHEMERAL) streams hold bakes: script builds cycle
          # ASAP forever (looping rebuilds) and would wedge the refcount, and
          # they draw named colors that need no bake anyway.
          if EPHEMERAL in self.model.global_flags and not self.holding_bakes:
            self.holding_bakes = true
            hold_bakes()
        elif removed:
          # One bake for everything the ASAP stream registered, landing with
          # the final paste. Interim periodic pastes may briefly mesh new
          # static colors as air; this remesh corrects them.
          self.renderer.end_asap()
          if self.holding_bakes:
            self.holding_bakes = false
            release_bakes()
          flush_registry()
          if self.show_deferred:
            self.show_current_frame()

    self.model.local_flags.watch:
      if change.item in {HIGHLIGHT, JOIN_TARGET}:
        self.set_highlight

    state.player.flags.watch:
      if change.item == GOD:
        self.set_visibility

    self.model.current_frame_value.watch:
      if added:
        self.show_current_frame()

    self.model.playback_value.watch:
      if added:
        self.show_current_frame()

    self.model.frame_order_value.watch:
      if added:
        self.model.target_shown_frame()
        self.frames.on_order_changed()
        self.show_current_frame()

    self.model.cull_down_faces_value.watch:
      if added:
        self.set_cull_down_faces(change.item)

    self.model.scale_value.watch:
      if added:
        # Scale lives in the model's transform.basis (set synchronously by
        # `scale=`); the node picks it up via transform_value below. Here we
        # adjust view distances for the new scale: max_view_distance caps
        # the terrain's own streaming, and viewer_distance_scale extends
        # each viewer's pairing range to cover the same WORLD distance —
        # without it, meshes on a 0.5-scale build stop at half the world
        # range the viewer asked for, leaving a visible ring of loaded but
        # never-meshed blocks (and stranding stale meshes) at the fringe.
        self.max_view_distance =
          int(self.default_view_distance.float / change.item)
        self.set_viewer_distance_scale(1.0 / change.item)

    self.transform_zid = self.model.transform_value.watch:
      if added:
        if self.positioned:
          self.pending_transform = some(change.item)
        else:
          # Apply the initial placement immediately so the build doesn't flash at
          # the origin for a frame; later (movement) changes defer to the physics
          # tick for smooth riding.
          self.transform = change.item
          self.positioned = true

    self.model.sight_query_value.watch:
      if added:
        var query = change.item
        let collision_layer = self.collision_layer
        self.collision_layer = 0
        query.run(self.model)
        self.collision_layer = collision_layer
        self.model.sight_query = query

  method exit_tree() =
    if self.display_registered:
      self.display_registered = false
      let i = display_nodes.find(VoxelTerrain(self))
      if i >= 0:
        display_nodes.delete i
    if self.holding_bakes:
      self.holding_bakes = false
      release_bakes()
      flush_registry()

  method physics_process(delta: float) =
    # Apply a recorded model transform on the physics tick, so a rider reading us
    # in its own physics_process samples a value that advanced on the same 60Hz
    # tick — no render-vs-physics jitter. Cleared after applying so it can't
    # overwrite a later node-side edit.
    if self.pending_transform.is_some:
      self.transform = self.pending_transform.get
      self.pending_transform = none(Transform)

  method process(delta: float) =
    if ?self.model:
      # Sync node->model only when the script isn't driving us this frame. While a
      # model->node update is pending (applied next physics_process), the node is
      # a frame stale, so writing it back would fight the script and bounce. With
      # no pending, this still carries node-side edits to the model.
      if self.model.code.owner == state.worker_ctx_name and
          self.pending_transform.is_none:
        self.model.transform_value.pause self.transform_zid:
          self.model.transform = self.transform

      if get_mono_time() > self.toggle_error_highlight_at:
        self.error_highlight_on = not self.error_highlight_on
        self.toggle_error_highlight_at = get_mono_time() + error_flash_time
        self.set_highlight()
      elif self.selected and not (
        HIGHLIGHT_ERROR in self.model.global_flags and self.error_highlight_on
      ):
        self.set_glow(max(self.model.glow, pulse_glow()))

      # Opt-in perf sampling (ENU_PERF_LOG): per-terrain cumulative counters.
      # `meshed` counts pipeline meshes actually applied — the number prefill
      # is meant to halve (born-with-data = 1 mesh vs empty + paint + remesh).
      if perf_log and get_mono_time() > self.next_stats_log:
        self.next_stats_log = get_mono_time() + init_duration(seconds = 2)
        let stats = self.get_statistics()
        info "TERRAIN", unit = self.model.id,
          meshed = parse_int($stats["updated_blocks"]),
          dropped_meshes = parse_int($stats["dropped_block_meshs"]),
          prefill_hits = self.prefill_hits,
          prefill_misses = self.prefill_misses,
          prefill_gated = self.prefill_gated,
          prefill_miss_with_data = self.prefill_miss_with_data

      if display_checks:
        self.check_display()

      # Frame playback: the server is the single advancing authority; the
      # synced current_frame drives rendering on every side. Each side runs its
      # own display/bake bookkeeping and harvests its miss set as bakes land.
      self.frames.tick()
      self.frames.advance_playback()

      let is_local = self.model.code.owner == state.worker_ctx_name
      let tick_start = get_mono_time()
      # Behind the loading splash nobody sees the drawing progress, and the
      # spawn gate is waiting on it.
      self.renderer.tick(is_local, eager = SPAWN_HELD in state.local_flags)
      flush_registry()
      let tick_took = (get_mono_time() - tick_start).in_milliseconds
      if tick_took > 10:
        warn "renderer tick slow", ms = tick_took, unit = self.model.id

      if is_local or self.publishes_pending:
        # Terrain pipeline backlog, plus 1 while the ASAP renderer holds a
        # buffered paste the terrain hasn't seen yet.
        var pending = int(self.get_pending_block_updates())
        if self.renderer.dirty:
          pending.inc
        if not self.has_stream_started():
          # The engine reads 0 pending before the required-block set has
          # been computed for a viewer — "not started" would be published
          # as "done", and loading-completion checks (the spawn gate,
          # wait_for_script) would release early.
          #
          # Bounded, because "not started" is only temporary while a viewer
          # is on its way: a terrain no viewer ever demands (out of range,
          # unreachable bounds, a viewer that never pairs) has nothing
          # coming, and an unbounded floor there is a wedge — a build that
          # published 1 and then went quiet held the whole spawn gate to its
          # timeout, splash up, with the level fully loaded behind it.
          if self.out_of_view():
            discard
          elif get_mono_time() < self.stream_floor_until:
            pending = max(pending, 1)
          elif not self.stream_floor_expired:
            self.stream_floor_expired = true
            notice "stream never started; dropping the loading floor",
              unit = self.model.id, has_generator = not self.generator.is_nil
        if ?self.frames and SPAWN_HELD in state.local_flags and
            self.frames.display_pending:
          # A frame display in flight (bakes bypass the terrain pipeline, so
          # the engine counter can't see them). Only counted while the spawn
          # gate is up: during it the displayed frame is static, so this
          # drains; during playback it would oscillate and confuse
          # wait_for_script-style checks.
          pending.inc
        if pending != self.model.pending_block_updates:
          self.model.pending_block_updates = pending

  proc out_of_view(): bool =
    ## Every paired viewer that wants meshes has worked out what it needs from
    ## this terrain, and it's nothing: the build is out of range, so its stream
    ## won't start until someone comes closer.
    let viewers = self.get_debug_paired_viewers()
    for i in 0 ..< viewers.len - 1: # the last entry is the terrain's bounds
      let viewer = viewers[i].as_dictionary
      if viewer["requires_meshes"].as_bool and
          viewer["view_distance_voxels"].as_int > 0:
        let size = viewer["mesh_box_size"].as_vector3
        if size.x > 0 and size.y > 0 and size.z > 0:
          return false
        result = true

  proc publishes_pending(): bool =
    ## Whether this machine's node is the authority for the build's synced
    ## pending_block_updates. Script-owned builds publish where the script
    ## runs (is_local). A build with no code owner — script-less units like
    ## the terrain, and every loaded unit before its script phase — belongs
    ## to the level, so the server instance publishes for it. Without this,
    ## such builds never publish at all and their pending sits at the init 0:
    ## every loading-completion check reads "done" for terrains that haven't
    ## requested a single block.
    self.model.code.owner == "" and
      state.server_ctx_name == state.worker_ctx_name

  proc setup*() =
    self.model.init_voxels_if_needed(watch_edits = false)
    self.model.target_shown_frame()

    # Static RGB colors resolve through the process-global library registry;
    # named indices pass through untouched (identity below STATIC_COLOR_BASE).
    set_registry_library(self.mesher.as(VoxelMesherBlocky).library)
    self.resolver = color_resolver(self.model)

    # Pre-register the build's whole palette (it syncs with the unit and
    # lists every static color the build will ever render), so a block
    # loading into view later never mints — and bakes — a new library entry.
    if ?self.model.shared:
      for color in self.model.shared.palette:
        discard slot_for(color)
      # Publish the resolved palette to the engine before any block streams in,
      # so the streaming thread can expand paged-in chunks. Republish on growth.
      self.publish_palette_slots()
      self.model.shared.palette.watch:
        if added:
          discard slot_for(change.item)
          self.publish_palette_slots()
      flush_registry() # no-op while an ephemeral stream holds bakes
    # Palette + slots are live; prefill may now serve resolvable chunks.
    self.palette_published = true

    # How long "hasn't started streaming" counts as still loading. Pairing a
    # viewer and computing its required set takes a frame or two; measured at
    # well under a second even for the biggest terrains in a debug build.
    self.stream_floor_until = get_mono_time() + init_duration(seconds = 3)
    if self.model.code.owner == state.worker_ctx_name or self.publishes_pending:
      # Publish the not-yet-started floor immediately: the model initializes
      # pending_block_updates to 0, and a loading-completion check can run
      # between this add and the node's first process() publish — reading
      # "done" for a terrain that hasn't requested a single block.
      self.model.pending_block_updates = 1
    block:
      # The store must wrap the *current* shared's edit tables — a stale
      # wrapper on a revived replica serves prefill from destroyed tables
      # (see init_voxels_if_needed).
      let snap_table = self.model.voxels.edit_snapshots
      debug "node voxels ready",
        unit = self.model.id,
        shared_id = self.model.shared.id,
        store_table_id = snap_table.id,
        store_table_valid = snap_table.valid,
        snapshots = (if snap_table.valid: snap_table.len else: -1)

    # Create renderer for ASAP mode buffer operations
    self.renderer = VoxelRenderer.init(self.get_voxel_tool(), self.resolver)

    # Frame playback reaches the terrain through the VoxelTerrain base and reads
    # the node's own loaded_chunks set (by pointer, same lifetime).
    self.frames = FramePlayer.init(
      terrain = self,
      model = self.model,
      renderer = self.renderer,
      resolver = self.resolver,
      loaded_chunks = addr self.loaded_chunks,
    )

    # Builds default to ASAP, so the flag is usually set before this node
    # exists — the ASAP_MODE.added watch never fires for it. Adopt the
    # current state here; the watch handles later transitions.
    if ASAP_MODE in self.model.global_flags:
      self.renderer.begin_asap()
      if EPHEMERAL in self.model.global_flags and not self.holding_bakes:
        self.holding_bakes = true
        hold_bakes()

    self.track_changes

    if not self.model.bot_collisions:
      var layer = 0
      layer.set_bits(2)
      self.collision_layer = layer

    if self.model.cull_down_faces:
      self.set_cull_down_faces(true)

    # Greedy meshing is always on (identical render, far fewer vertices). The
    # engine keeps the toggle in case we ever want to expose it again, but it
    # isn't a script- or model-level option.
    self.set_greedy_meshing(true)

    self.model.sight_ray = self.get_node("SightRay") as RayCast
    self.prepare_materials()
    if self.model.playback.fps > 0:
      self.frames.render(self.model.current_frame)

proc init*(_: type BuildNode): BuildNode =
  if not ?build_scene:
    build_scene = load("res://components/BuildNode.tscn") as PackedScene
    shader = load("res://shaders/terrain_voxel.shader") as Shader
    hidden_shader = load("res://shaders/terrain_voxel_hidden.shader") as Shader
  result = build_scene.instance() as BuildNode
