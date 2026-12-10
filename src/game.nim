import std/[monotimes, os, json, math, random, net, strformat, strutils]
when defined(posix):
  from std/posix import kill, Pid, errno, ESRCH
import pkg/[godot, metrics, osdialog]
when defined(metrics):
  import metrics_server
from dotenv import nil
import
  godotapi/[
    input, input_event, gd_os, node, scene_tree, packed_scene, sprite, control,
    viewport, viewport_texture, texture, image, performance, label, theme,
    dynamic_font, resource_loader, main_loop, project_settings, input_map,
    input_event_action, input_event_key, input_event, global_constants,
    scroll_container, voxel_server, world_environment, camera, world, engine,
  ]

import ui/virtual_joystick
import
  core, types, gdutils, controllers, models/[serializers, things, colors, builds]
import libs/[fd_tracking, cycle_check]

var next_perf_log {.threadvar.}: MonoTime
var next_voxmem_log {.threadvar.}: MonoTime
var next_stats_update {.threadvar.}: MonoTime
var last_frame_at {.threadvar.}: MonoTime
var slow_frame_log {.threadvar.}: int ## 0 unread, 1 on, -1 off
var slow_frame_ms {.threadvar.}: float ## threshold; ENU_SLOW_FRAME_MS

# Immediate process exit that runs no atexit handlers, C++ destructors, or Nim
# GC teardown. Used to end test-mode runs without triggering Godot's headless
# teardown (which segfaults) or Nim's `quit` (which re-enters ed's locks while
# we're inside a flag-change callback, aborting on a recursive mutex).
proc c_exit(code: cint) {.importc: "_Exit", header: "<stdlib.h>".}

if file_exists(".env"):
  dotenv.overload()

when defined(metrics):
  set_system_metrics_automatic_update(false)

EdContext.init_metrics "main", "worker"

proc format_bytes(bytes: SomeNumber): string =
  let b = bytes.float
  if b < 1024:
    fmt"{b.int} B"
  elif b < 1024 * 1024:
    fmt"{(b / 1024):.1f} KB"
  else:
    fmt"{(b / 1024 / 1024):.2f} MB"

proc get_network_stats(): string =
  ## Get network bytes sent/received stats from worker thread via GameState
  let conn_count = state.net_connections
  let bytes_sent = state.net_bytes_sent
  let bytes_recv = state.net_bytes_received

  if conn_count == 0:
    result =
      \"net: no conn (sent: {format_bytes(bytes_sent)}, recv: {format_bytes(bytes_recv)})"
  else:
    result =
      \"net: {conn_count} conn, sent: {format_bytes(bytes_sent)}, recv: {format_bytes(bytes_recv)}"

# saved state when restarting worker thread
const savable_flags = {CONSOLE_VISIBLE, MOUSE_CAPTURED, ALT_FLY_SPEED}
const savable_player_flags = {FLYING, GOD, RUNNING}

const SPAWN_GATE_TIMEOUT = 10.seconds
  ## Backstop on how long the reveal waits for the pre-PLAYERS builds to
  ## report rendered after LOAD_SCREEN clears. Never the normal path — a
  ## wedged mesh task or a build that can't settle must not hold the splash
  ## forever. Settling is local meshing of already-loaded data: sub-second in
  ## practice, so anything near this is a bug, and the error names the units
  ## that were still holding it.

const SPAWN_GATE_WARM_TIMEOUT = 1.second
  ## Backstop on the warm-up half. It waits for two real draws behind the
  ## splash, which needs the engine to actually be drawing — a minimized or
  ## occluded window (every MCP-managed and test instance) stops incrementing
  ## frames_drawn entirely, and without this the splash never lifts at all.


var environment_cache {.threadvar.}: Table[string, Environment]

type SpawnGate = object
  ## Loading-splash + spawn-gate state for this machine, driven by process() and
  ## the LOAD_SCREEN watch. The LoadScreen covers the viewport from the first
  ## frame; once a load starts (or `boot_deadline` fires) control of the splash
  ## passes to the gate, which holds the player frozen at the spawn (SPAWN_HELD)
  ## until this machine's copy of the pre-PLAYERS units has rendered.
  booted: bool
    ## Set from the global_flags watch the moment a load begins (LOADING_LEVEL /
    ## LOAD_SCREEN added), or via boot_deadline as a backstop; the splash then
    ## follows SPAWN_HELD rather than staying up unconditionally.
  boot_deadline: MonoTime
    ## Hand the splash to the gate no later than this, so it can never stick on
    ## a client that never runs a local load.
  ids: seq[string]
    ## Build ids snapshotted the moment the server cleared LOAD_SCREEN — by ed
    ## ordering, exactly this machine's copy of the pre-PLAYERS units. SPAWN_HELD
    ## stays on until every one has rendered here.
  active: bool
    ## LOAD_SCREEN cleared: waiting for every gate unit to report rendered (the
    ## wait_for_script check — pending_block_updates == 0, honest via the
    ## engine's not-started floor) for two consecutive frames. The world stays
    ## fully live; later units keep loading and don't gate.
  warming: bool
    ## Gate units settled: the 3D viewport now renders behind the opaque splash.
    ## After two real draws the splash lifts — enabling and lifting in the same
    ## frame showed a near-empty first frame.
  settle_streak: int
  warm_drawn_at: int64
    ## get_frames_drawn() when warming began; lift at +2.
  warm_deadline: MonoTime
    ## Lift by this time even if the frame counter never advances.
  deadline: MonoTime
  started: MonoTime

gdobj Game of Node:
  var
    reticle: Control
    load_screen: Control
    scaled_viewport: Viewport
    triggered = false
    saved_mouse_captured_state = false
    stats: Label
    last_tool = BLUE_BLOCK
    saved_mouse_position: Vector2
    rescale_at = get_mono_time()
    update_metrics_at = get_mono_time()
    force_quit_at = MonoTime.high
    # --exit-with: a launcher that owns this instance (a test, an MCP server);
    # we quit when it's gone, however it went
    launcher_pid: int
    launcher_check_at = MonoTime.high
    node_controller: NodeController
    script_controller: ScriptController
    left_stick: VirtualJoystick
    gate: SpawnGate
    screenshot_camera_node: Camera
    screenshot_viewport_node: Viewport

  method process*(delta: float) =
    if state.is_nil or state.nodes.game != self:
      # A scene reload (the NEEDS_RESTART worker-restart path) instantiates a
      # fresh Game whose init replaces the global `state`; this superseded
      # node can still get a frame or two before teardown. It must not touch
      # the shared state — its node_controller's pending things would
      # add_to_scene against the new instance's half-initialized nodes
      # (state.nodes.data is nil until the new ready() runs): a nil-parent
      # SIGSEGV observed when a client self-restarted mid-join.
      return
    Ed.thread_ctx.tick

    # Spawn gate: the world stays fully live — the reveal just waits until
    # every pre-PLAYERS unit reports rendered, then gives the renderer two
    # real draws behind the splash before lifting it. The deadline is a
    # loud backstop, never the normal path.
    if self.gate.active:
      let time = get_mono_time()
      if not self.gate.warming:
        var blocking: seq[string]
        state.things.value.walk_tree proc(thing: Thing) =
          if thing of Build and thing.id in self.gate.ids and
              thing.pending_block_updates != 0:
            # Only wait on builds that have content to render: a content-less
            # build never starts streaming, so its not-started floor of 1
            # would hold the gate open forever.
            let b = Build(thing)
            if b.packed_chunks.len > 0 or b.chunk_deltas.len > 0:
              blocking.add thing.id & "=" & $thing.pending_block_updates
        if blocking.len == 0:
          inc self.gate.settle_streak
        else:
          self.gate.settle_streak = 0
        if self.gate.settle_streak >= 2 or time > self.gate.deadline:
          if self.gate.settle_streak < 2:
            # Name the units and their counts: settling is local meshing of
            # data that's already in memory, so a unit still pending here has
            # something wrong with it specifically, not with the level.
            error "spawn gate: deadline exceeded; revealing anyway",
              blocking = blocking, gate_ids = self.gate.ids
          self.gate.warming = true # the splash block enables the viewport
          self.gate.warm_drawn_at = get_frames_drawn()
          self.gate.warm_deadline = time + SPAWN_GATE_WARM_TIMEOUT
      elif get_frames_drawn() >= self.gate.warm_drawn_at + 2 or
          time > self.gate.warm_deadline:
        if get_frames_drawn() < self.gate.warm_drawn_at + 2:
          # Nothing was drawn during the warm-up: the window can't draw
          # (minimized/occluded), so waiting on the frame counter would hold
          # the splash forever. Lift it — there's nothing to warm.
          notice "spawn gate: no draws during warm-up; revealing anyway",
            drawn = get_frames_drawn()
        info "spawn gate: released",
          waited_ms = (time - self.gate.started).in_milliseconds
        self.gate.active = false
        self.gate.warming = false
        self.gate.ids = @[]
        state.pop_flag SPAWN_HELD
    inc state.frame_count
    self.node_controller.drain_pending()

    let time = get_mono_time()
    when defined(metrics):
      if self.update_metrics_at < time:
        update_thread_metrics()
        self.update_metrics_at = time + 10.seconds

    # Opt-in hitch log (same env as PERF): every frame gap over 100 ms is a
    # stutter the player felt — log each one with its true length, since the
    # 2s PERF sampling undercounts short hitches. One clock compare per frame.
    if slow_frame_log == 0:
      slow_frame_log = if get_env("ENU_PERF_LOG") != "": 1 else: -1
      slow_frame_ms = 100.0
      try:
        let t = get_env("ENU_SLOW_FRAME_MS")
        if t != "":
          slow_frame_ms = t.parse_float
      except ValueError:
        discard
    if slow_frame_log == 1:
      if last_frame_at != MonoTime():
        let gap = (time - last_frame_at).in_milliseconds.float
        if gap > slow_frame_ms:
          info "SLOW_FRAME", ms = gap
      last_frame_at = time

    # Opt-in perf sampling (ENU_PERF_LOG=1): one "PERF" line every ~2s with
    # render-side metrics for before/after comparisons (e.g. greedy meshing).
    # vertex_mem / draw_calls / objects are the geometry cost; fps / frame_ms
    # the resulting cost. Off by default — the env check only runs on the 2s
    # tick, never per frame.
    if time > next_perf_log and get_env("ENU_PERF_LOG") != "":
      next_perf_log = time + 2.seconds
      let vtasks = get_stats()["tasks"].as_dictionary
      info "PERF",
        fps = get_monitor(TIME_FPS),
        frame_ms = get_monitor(TIME_PROCESS) * 1000.0,
        vertex_mem_kb = (get_monitor(RENDER_VERTEX_MEM_USED) / 1024.0).int,
        objects = get_monitor(RENDER_OBJECTS_IN_FRAME).int,
        draw_calls = get_monitor(RENDER_DRAW_CALLS_IN_FRAME).int,
        # 2D (GUI) cost; canvas batching shows up as draw_calls_2d well below
        # items_2d.
        items_2d = get_monitor(RENDER_2D_ITEMS_IN_FRAME).int,
        draw_calls_2d = get_monitor(RENDER_2D_DRAW_CALLS_IN_FRAME).int,
        video_mem_mb = (get_monitor(RENDER_VIDEO_MEM_USED) / 1048576.0).int,
        # VoxelServer in-flight task gauges (live counts, not cumulative —
        # for totals, sum the per-terrain TERRAIN `meshed` counter instead).
        mesh_queue = parse_int($vtasks["meshing"]),
        gen_queue = parse_int($vtasks["generation"])

    # Opt-in resident voxel memory sampling (ENU_VOXEL_MEM_LOG=1): thread-heap
    # occupancy + per-store counters, for before/after comparisons of the
    # resident voxel representation. Same pattern as ENU_PERF_LOG above.
    if time > next_voxmem_log and get_env("ENU_VOXEL_MEM_LOG") != "":
      next_voxmem_log = time + 5.seconds
      let s = voxel_mem_stats(state.things)
      info "VOXMEM main",
        occupied_kb = get_occupied_mem() div 1024,
        builds = s.builds,
        lv_chunks = s.lv_chunks,
        lv_voxels = s.lv_voxels,
        packed = s.packed,
        edit_chunks = s.edit_chunks,
        edit_voxels = s.edit_voxels

    # Wait for the level's config (level_dir/data_dir set by load_level) before
    # syncing window state: this is a whole-Config read-modify-write, and doing
    # it from a pre-load copy would clobber the worker's paths (lost update).
    if state.config.data_dir != "" and
        state.config.full_screen != is_window_fullscreen():
      state.config_value.value:
        full_screen = not state.config.full_Screen

    if state.config.show_stats:
      # Refresh the overlay at ~10 Hz, not every frame: the tree walk and full
      # string interpolation below are a per-frame main-thread cost, and the
      # label re-emitting its whole text every frame is a canvas upload the
      # render thread doesn't need — a stats readout reads identically to the
      # eye at 10 Hz. The 300-frame leak log keeps its own cadence, so only
      # walk the tree when at least one consumer is due.
      let stats_due = time > next_stats_update
      let log_due = state.frame_count mod 300 == 0
      if stats_due or log_due:
        var thing_count = 0
        # Loaded chunk entries across all builds — the number voxel paging
        # actually moves (chunk values live inside their tables, so the object
        # count doesn't reflect page-in/out).
        var chunk_count = 0
        state.things.value.walk_tree proc(thing: Thing) =
          inc thing_count
          if thing of Build and ?Build(thing).voxels:
            chunk_count += Build(thing).voxels.packed_chunks.len
            chunk_count += Build(thing).voxels.chunk_deltas.len

        if stats_due:
          next_stats_update = time + 100.milliseconds
          let fps = get_monitor(TIME_FPS)
          let vram = get_monitor(RENDER_VIDEO_MEM_USED)
          self.stats.text =
            \"""
            FPS: {fps}
            scale_factor: {state.scale_factor}
            vram: {vram}
            things: {thing_count}
            ed objects: {Ed.thread_ctx.len}
            chunks: {chunk_count}
            ed mem: {state.ed_mem div 1024} KiB
            level: {state.level_name}
            {get_network_stats()}
            {get_stats()}
            """

        # Periodic main-thread counterpart of "worker stats": ed object growth
        # here is how reload/sync leaks surface (see docs/notes on the reload
        # leaks) — keep it greppable.
        if log_due:
          info "main stats", ed_objects = Ed.thread_ctx.len, things = thing_count,
            chunks = chunk_count
    state.voxel_tasks =
      parse_int($get_stats()["tasks"].as_dictionary["main_thread"])

    if time > self.rescale_at:
      self.rescale_at = MonoTime.high
      self.rescale()

    if time > self.force_quit_at:
      state.pop_flag QUITTING

    if time > self.launcher_check_at:
      self.launcher_check_at = time + 1.seconds
      when defined(posix):
        if posix.kill(Pid(self.launcher_pid), 0) != 0 and errno == ESRCH:
          notice "launcher is gone; quitting", launcher = self.launcher_pid
          self.launcher_check_at = MonoTime.high
          state.push_flag QUITTING

    if SCENE_READY notin state.local_flags:
      state.push_flag SCENE_READY

    # Loading splash. The LoadScreen node ships visible, so the boot goes
    # straight from Godot's own splash into ours — no flash of empty scene +
    # UI. It stays up unconditionally until a load actually starts (or an 8s
    # safety timeout), then follows this machine's spawn gate: up and 3D
    # render off while the player is held at the spawn, revealed the frame
    # the gate releases.
    if not self.load_screen.is_nil:
      # `booted` is set from the global_flags watch the moment a load begins
      # (LOADING_LEVEL/LOAD_SCREEN added). That's edge-triggered and ordered, so
      # a fast load — added and removed before this thread next runs — still
      # flips it; a per-frame `x in state.global_flags` membership test here used
      # to miss exactly that, leaving the splash up until the deadline below.
      if not self.gate.booted and time > self.gate.boot_deadline:
        self.gate.booted = true
      let show =
        if self.gate.booted: SPAWN_HELD in state.local_flags else: true
      if self.load_screen.visible != show:
        self.load_screen.visible = show
      # The splash is opaque, so don't spend the GPU drawing the 3D viewport
      # behind it while it's up — except during the gate warm-up, when the
      # point is to render the finished scene behind the splash before lifting.
      if not self.scaled_viewport.is_nil:
        let mode =
          if show and not self.gate.warming: UPDATE_DISABLED
          else: UPDATE_ALWAYS
        if self.scaled_viewport.render_target_update_mode != mode:
          self.scaled_viewport.render_target_update_mode = mode

  proc rescale*() =
    let vp = self.get_viewport().size
    let megapixels =
      if ?state.config.megapixels_override:
        state.config.megapixels_override
      else:
        state.config.megapixels
    state.scale_factor = sqrt(megapixels * 1_000_000.0 / (vp.x * vp.y))

    self.scaled_viewport.size = vp * state.scale_factor
    self.scaled_viewport.get_texture.flags =
      if megapixels >= 1.0: FLAG_FILTER else: 0

    info "Rescaled viewport", size = self.scaled_viewport.size

  method notification*(what: int) =
    if what == main_loop.NOTIFICATION_WM_QUIT_REQUEST:
      state.push_flag QUITTING

    if what == main_loop.NOTIFICATION_WM_ABOUT:
      alert \"Enu {enu_version}\n\n© 2025 Scott Wadden", "Enu"

  proc add_platform_input_actions() =
    let suffix = "." & host_os
    for action in get_actions():
      let action = action.as_string()
      if suffix in action:
        let name = action.replace(suffix, "")
        if has_action(name):
          erase_action(name)
        add_action(name)
        for event in get_action_list(action):
          let event = event.as_object(InputEvent)
          action_add_event(name, event)
        erase_action(action)

  proc init*() =
    info "game.init() starting"
    self.process_priority = -100

    let screen_scale =
      if host_os == "macos":
        get_screen_scale(-1)
      else:
        get_screen_dpi(-1).float / 96.0

    var args = get_cmdline_args().to_seq
    var temp_workdir = false
    var isolated = true
    let work_dir = block:
      let i = args.find("--temp-workdir")
      if i > -1:
        temp_workdir = true
        args.delete(i)
        let temp = get_temp_dir() / ("enu-test-" & $get_current_process_id())
        create_dir temp
        temp
      elif (let w = args.find("--workdir"); w > -1 and w + 1 < args.len):
        # Like --temp-workdir, but a dir that outlives the run, so a test can
        # reopen what an earlier run saved.
        let dir = absolute_path(args[w + 1])
        args.delete(w .. w + 1)
        create_dir dir
        dir
      else:
        isolated = false
        get_user_data_dir()

    var initial_user_config = load_user_config(work_dir)

    echo "== WORKDIR " & work_dir

    Ed.thread_ctx = EdContext.init(
      id = \"main-{generate_id()}",
      chan_size = 2000,
      buffer = true,
      label = "main",
      max_recv_duration = (1.0 / 30.0).seconds,
      # No mem_limit: the node ctx is a full clone (subscribes partial = false),
      # and full clones never evict — everything they hold is synced state
      # something may read back, so there's no safe residue to drop. Voxel
      # memory is managed at the worker (the partial replica), which caches
      # chunks per-key and sheds under its own budget. (ed enforces this: a
      # full clone ignores mem_limit. See interest-tiers-design.md.)
    )

    state = GameState.init
    state.nodes.game = self

    var uc = initial_user_config
    assert not state.is_nil

    randomize()

    var connect_address_override = ""
    var listen_address_override = ""
    var test_mode = false
    var minimized = false

    block:
      let i = args.find("--connect")
      if i > -1 and args.len > i + 1:
        connect_address_override = args[i + 1]
        args.delete(i .. i + 1)
    block:
      let i = args.find("--listen")
      if i > -1:
        if args.len > i + 1:
          listen_address_override = args[i + 1]
          args.delete(i .. i + 1)
        else:
          listen_address_override = "0.0.0.0"
          args.delete(i)
    block:
      let i = args.find("--enu-test")
      if i > -1:
        test_mode = true
        args.delete(i)
    var check_bakes = false
    block:
      let i = args.find("--check-bakes")
      if i > -1:
        test_mode = true
        check_bakes = true
        args.delete(i)
    if test_mode and not isolated:
      # Test runs save, so they'd dirty whatever world they opened.
      stderr.write_line "--enu-test and --check-bakes need --temp-workdir or " &
        "--workdir <dir>"
      flush_file stderr
      c_exit(2)
    block:
      let i = args.find("--minimized")
      if i > -1:
        minimized = true
        args.delete(i)
    # --world is a path (the world is the thing with a path); --level is a plain
    # name for a level inside it. A bare --world name is normalized to a work-dir
    # path by the config resolution below, same as config.json's `world`. Kept as
    # explicit overrides (not folded into uc yet) so the resolution can tell an
    # explicit request from a saved value.
    var world_override = ""
    var level_override = ""
    block:
      let i = args.find("--exit-with")
      if i > -1 and args.len > i + 1:
        self.launcher_pid = parse_int(args[i + 1])
        self.launcher_check_at = get_mono_time()
        args.delete(i .. i + 1)
    block:
      let i = args.find("--world")
      if i > -1 and args.len > i + 1:
        world_override = args[i + 1]
        args.delete(i .. i + 1)
    block:
      let i = args.find("--level")
      if i > -1 and args.len > i + 1:
        level_override = args[i + 1]
        args.delete(i .. i + 1)

    raise_fd_limit()

    if ?get_env("ENU_LISTEN_ADDRESS") and not ?listen_address_override:
      listen_address_override = get_env("ENU_LISTEN_ADDRESS")
    if ?get_env("ENU_CONNECT_ADDRESS") and not ?connect_address_override:
      connect_address_override = get_env("ENU_CONNECT_ADDRESS")
    if ?listen_address_override and ?connect_address_override:
      let msg =
        "Enu can't listen and connect at once (--listen/ENU_LISTEN_ADDRESS " &
        "and --connect/ENU_CONNECT_ADDRESS). A client joins a host's world, " &
        "so only the host listens."
      error "game.init() failed", msg
      stderr.write_line msg
      flush_file stderr
      c_exit(1)

    if ?saved_state.connect_address:
      connect_address_override = saved_state.connect_address

    if host_os == "macosx" and not saved_state.restarting:
      # File first, so the bar reads Enu | File | Help. A client joined to
      # someone else's world can't open one of its own, so it gets neither the
      # File menu nor the welcome item (same test as below).
      if connect_address_override == "":
        global_menu_add_item("File", "Open...", "open".to_variant, "".to_variant)
      global_menu_add_item(
        "Help", "Documentation", "help".to_variant, "".to_variant
      )
      global_menu_add_item("Help", "Web Site", "site".to_variant, "".to_variant)
      if connect_address_override == "":
        global_menu_add_separator("Help")
        global_menu_add_item(
          "Help", "Enu Welcome", "welcome".to_variant, "".to_variant
        )

    when host_os == "ios":
      state.push_flag TOUCH_CONTROLS
      let share = join_path(get_executable_path().parent_dir(), "share")
    else:
      # state.push_flag TOUCH_CONTROLS
      let share =
        join_path(get_executable_path().parent_dir(), "..", "..", "..", "share")

    # The world is the thing with a path; the level is a name inside it.
    # world_dir is authoritative — resolve it first (an explicit --world path,
    # else the saved world, else the default tutorial world), derive the world
    # name from it, then pick the level: an explicit --level, else the saved
    # level *only when we're reopening the same world it was saved with* (so a
    # saved level never leaks into a different world), else world.json's
    # initial_level, else "default". A fresh boot lands on the default tutorial
    # world, whose world.json names "welcome" — no special-casing here.
    let saved_world_dir =
      if ?uc.world and ?uc.world.get:
        resolve_world_dir(work_dir, uc.world.get)
      else:
        ""
    var resolved_world_dir =
      if ?world_override:
        resolve_world_dir(work_dir, world_override)
      elif ?saved_world_dir:
        saved_world_dir
      else:
        resolve_world_dir(work_dir, "tutorial")
    let resolved_world = resolved_world_dir.last_path_part
    let resolved_level =
      if ?level_override:
        level_override
      elif resolved_world_dir == saved_world_dir and ?uc.level and ?uc.level.get:
        uc.level.get
      else:
        let init =
          read_world_initial_level(resolved_world_dir, share, resolved_world)
        if ?init: init else: "default"

    if temp_workdir:
      # Isolate from the source: copy the whole world into the temp work dir and
      # run against the copy, so a test run never modifies the real world.
      let temp_world_dir = join_path(work_dir, resolved_world)
      if dir_exists(resolved_world_dir) and resolved_world_dir != temp_world_dir:
        copy_dir(resolved_world_dir, temp_world_dir)
      resolved_world_dir = temp_world_dir

    uc.world = some(resolved_world_dir)
    uc.level = some(resolved_level)

    state.config_value.value:
      screen_scale = screen_scale
      work_dir = work_dir
      font_size = uc.font_size ||= 20
      toolbar_size = uc.toolbar_size ||= 100
      world = resolved_world
      level = resolved_level
      run_server = uc.run_server ||= false
      show_stats = uc.show_stats ||= false
      megapixels = uc.megapixels ||= 2.0
      full_screen = uc.full_screen ||= true
      semicolon_as_colon = uc.semicolon_as_colon ||= false
      lib_dir = share
      connect_address = uc.connect_address ||= ""
      listen_address = uc.listen_address ||= ""
      player_color = uc.player_color ||= color(rand(1.0), rand(1.0), rand(1.0))
      world_dir = resolved_world_dir
      level_dir = join_path(resolved_world_dir, resolved_level)
      walk_speed = uc.walk_speed ||= 500
      fly_speed = uc.fly_speed ||= 1500
      alt_walk_speed = uc.alt_walk_speed ||= 1000
      alt_fly_speed = uc.alt_fly_speed ||= 250
      mouse_sensitivity = uc.mouse_sensitivity ||= 5.0
      gamepad_sensitivity = uc.gamepad_sensitivity ||= 2.5
      invert_gamepad_y_axis = uc.invert_gamepad_y_axis ||= false
      environment = uc.environment ||= "default"
      auto_show_console = uc.auto_show_console ||= true
      megapixels_override = environments[value.environment]

    if ?listen_address_override:
      state.config_value.value:
        listen_address_override = listen_address_override

    if ?connect_address_override:
      state.config_value.value:
        connect_address_override = connect_address_override

    if test_mode:
      notice "test mode enabled"
      state.push_flag TEST_MODE
    if check_bakes:
      state.push_flag CHECK_BAKES

    let god_mode = uc.god_mode ||= false

    if minimized:
      # Launch out of the way (test runs, MCP-managed instances): minimize and
      # skip fullscreen. The screenshot path force-draws a minimized window, so
      # captures still work.
      set_window_minimized true
    else:
      set_window_fullscreen state.config.full_screen
    when defined(metrics):
      let metrics_port =
        if ?get_env("ENU_METRICS_PORT"):
          get_env("ENU_METRICS_PORT").parse_int
        else:
          8000
      start_metrics_server("0.0.0.0", metrics_port)

    self.add_platform_input_actions()

    when defined(dist):
      let exe_dir = parent_dir get_executable_path()
      if host_os == "macosx":
        state.config_value.value:
          lib_dir = join_path(exe_dir.parent_dir, "Resources", "share")
      elif host_os == "windows":
        state.config_value.value:
          lib_dir = join_path(exe_dir, "share")
      elif host_os == "linux":
        state.config_value.value:
          lib_dir = join_path(exe_dir.parent_dir, "lib", "share")

    self.node_controller = NodeController.init
    self.script_controller = ScriptController.init
    # The worker made this instance's player before launch_worker returned.
    # Take it in now, so everything built from here on can use it.
    while state.player.is_nil:
      Ed.thread_ctx.tick
    state.watch_player
    if god_mode:
      state.player.flags += GOD
    if saved_state.restarting:
      state.player.transform = saved_state.transform
      state.player.rotation = saved_state.rotation
      for flag in saved_state.flags:
        state.push_flag(flag)
      for flag in saved_state.player_flags:
        state.player.flags += flag
      saved_state.restarting = false

    save_user_config(uc)
    info "game.init() complete"

  proc set_panel_width() =
    let
      theme = self.find_node("LeftPanel").as(Container).theme
      mono_font = theme.get_font("font", "MonoButton").as(DynamicFont)
      font_width = mono_font.get_string_size(" ".repeat(34)).x
      viewport_width = self.get_viewport().size.x

    if font_width > viewport_width / 2.0:
      state.push_flag FULL_WIDTH_PANELS
    else:
      state.pop_flag FULL_WIDTH_PANELS

  proc set_font_size(size: int) =
    if state.config.font_size != size:
      var user_config = load_user_config()
      state.config_value.value:
        font_size = size

    let
      theme = find("LeftPanel", Container).theme
      font = theme.default_font.as(DynamicFont)
      bold_font = theme.get_font("bold_font", "RichTextLabel").as(DynamicFont)
      icon_font = theme.get_font("font", "IconButton").as(DynamicFont)
      mono_font = theme.get_font("font", "MonoButton").as(DynamicFont)
      label_font = theme.get_font("font", "Label").as(DynamicFont)
      normal_font = theme.get_font("font", "LineEdit").as(DynamicFont)

    font.size = (size.float * state.config.screen_scale).int
    bold_font.size = font.size
    icon_font.size = font.size
    mono_font.size = font.size
    label_font.size = font.size
    normal_font.size = font.size

    self.set_panel_width()

  method on_gui_input*(event: InputEvent, name: string) =
    if event of InputEventMouseButton:
      case name
      of "Editor":
        debug "pushing EDITOR_FOCUSED", topics = "state"
        state.push_flag EDITOR_FOCUSED
      of "Console":
        debug "pushing CONSOLE_FOCUSED", topics = "state"
        state.push_flag CONSOLE_FOCUSED
      of "Settings":
        debug "pushing SETTINGS_FOCUSED", topics = "state"
        state.push_flag SETTINGS_FOCUSED
      of "RightPanel":
        debug "pushing DOCS_FOCUSED", topics = "state"
        state.push_flag DOCS_FOCUSED
      else:
        warn "Couldn't focus control", name

  method load_environment(environment: string) =
    let env =
      state.nodes.game.find_node("Level").get_node("WorldEnvironment") as
      WorldEnvironment
    if environment notin environment_cache:
      let res = \"res://environments/{environment}.tres"

      var environment_res: Environment = nil
      if environment != "none":
        environment_res = load(res) as Environment
        if not ?environment_res:
          logger("err", \"Environment {environment} not found")
          return
      environment_cache[environment] = environment_res
    env.environment = environment_cache[environment]
    state.config_value.value:
      megapixels_override = environments[environment]
    info "Changed game mode", environment

  method ready*() =
    try:
      info "game.ready() starting"
      state.nodes.data = state.nodes.game.find_node("Level").get_node("data")
      assert not state.nodes.data.is_nil
      self.scaled_viewport =
        self.get_node("ViewportContainer/Viewport") as Viewport
      self.screenshot_viewport_node = gdnew[Viewport]()
      self.screenshot_viewport_node.name = "ScreenshotViewport"
      self.screenshot_viewport_node.size = vec2(640, 360)
      self.screenshot_viewport_node.render_target_update_mode = UPDATE_ALWAYS
      self.add_child(self.screenshot_viewport_node)
      self.screenshot_viewport_node.world = self.scaled_viewport.find_world()
      self.screenshot_camera_node = gdnew[Camera]()
      self.screenshot_camera_node.name = "ScreenshotCamera"
      self.screenshot_viewport_node.add_child(self.screenshot_camera_node)
      self.screenshot_camera_node.make_current()
      state.nodes.screenshot_camera = self.screenshot_camera_node
      state.nodes.screenshot_viewport = self.screenshot_viewport_node

      self.bind_signals(self.get_viewport(), "size_changed")
      self.bind_signals(self.get_tree(), "global_menu_action")
      assert not self.scaled_viewport.is_nil
      self.get_tree().auto_accept_quit = false
      self.set_font_size(state.config.font_size)
      info "loading environment", env = state.config.environment
      self.load_environment(state.config.environment)
      info "config", config = state.config
      self.reticle = self.find_node("Reticle").as(Control)
      self.load_screen = self.find_node("LoadScreen").as(Control)
      # Hand the splash over to the LOAD_SCREEN flag once a load starts, or
      # after this timeout so it can never stick (e.g. a client that never runs
      # a local load).
      self.gate.boot_deadline = get_mono_time() + 8.seconds
      self.stats = self.find_node("stats").as(Label)
      self.left_stick = find("LeftStick", VirtualJoystick)
      self.stats.visible = state.config.show_stats
    except Exception as e:
      error "game.ready() failed", msg = e.msg, stacktrace = e.get_stack_trace()
      raise e

    state.config_value.changes:
      if change.item.full_screen != state.config.full_screen:
        set_window_fullscreen state.config.full_screen
      if change.item.environment != state.config.environment or
          change.item.environment_override != state.config.environment_override:
        let env =
          if ?state.config.environment_override:
            state.config.environment_override
          else:
            state.config.environment
        self.load_environment(env)

      if change.item.megapixels != state.config.megapixels:
        state.config_value.value:
          megapixels_override = 0.0
        self.rescale_at = get_mono_time()

      if change.item.megapixels_override != state.config.megapixels_override:
        self.rescale_at = get_mono_time()

      if change.item.font_size != state.config.font_size:
        self.set_font_size(state.config.font_size)

    state.global_flags.changes:
      if LOADING_LEVEL.added or LOAD_SCREEN.added:
        # A load has begun — the boot splash hands off to the spawn gate. Edge-
        # triggered (not a per-frame membership test) so a fast load whose flags
        # are added and removed between this thread's frames still flips it.
        self.gate.booted = true
      if LOAD_SCREEN.added:
        # Splash phase: hold this machine's player frozen at the spawn while
        # the units ahead of the PLAYERS load_order step load and run.
        self.gate.active = false
        self.gate.warming = false
        self.gate.settle_streak = 0
        self.gate.ids = @[]
        state.push_flag SPAWN_HELD
      elif LOAD_SCREEN.removed:
        # The worker pops this flag at the PLAYERS load_order step: every unit
        # before it is fully loaded and running. By ed's ordering all of that
        # is applied locally right now, so the builds present ARE the gate
        # set — wait for them to report rendered, then reveal (see
        # gate.active in process()).
        var ids: seq[string]
        state.things.value.walk_tree proc(thing: Thing) =
          if thing of Build:
            ids.add thing.id
        self.gate.ids = ids
        self.gate.active = true
        self.gate.warming = false
        self.gate.settle_streak = 0
        self.gate.started = get_mono_time()
        self.gate.deadline = self.gate.started + SPAWN_GATE_TIMEOUT
        info "spawn gate: waiting for local render", gate_ids = ids

    state.local_flags.changes(false):
      if QUITTING.added:
        # We don't quit until the worker thread acks by popping the `Quitting`
        # flag, giving it a chance to save and cleanup. If the worker thread is
        # stuck, killed, or hasn't fully started because it's trying to connect
        # to a server, it won't pop the flag, so we force it after a timeout.
        if TEST_MODE in state.local_flags:
          # In test mode, pop immediately - test_exit_code is an Ed so it syncs with the flag
          state.pop_flag QUITTING
        else:
          self.force_quit_at = get_mono_time() + 2.seconds
      elif QUITTING.removed:
        var exit_code =
          if TEST_MODE in state.local_flags and state.test_exit_code >= 0:
            state.test_exit_code
          else:
            0
        if TEST_MODE in state.local_flags and display_mismatches > 0:
          error "the screen didn't show the model", chunks = display_mismatches
          exit_code = max(exit_code, 1)
        if TEST_MODE in state.local_flags:
          let cycles = cyclic_objects_freed()
          if cycles > 0:
            error "reference cycles, which leak under --mm:arc",
              thread = "main", objects = cycles
            exit_code = max(exit_code, 1)
        if TEST_MODE in state.local_flags:
          # Headless Godot's dummy rasterizer segfaults during teardown,
          # freeing render resources it never allocated (NULL RID frees in
          # visual_server_raster). The tests have already finished and their
          # exit code is known, so exit the process directly rather than
          # letting Godot's shutdown crash and mask the result. We're inside a
          # flag-change callback holding ed's lock, so we can't use Nim's
          # `quit` (its teardown re-enters the lock); c_exit terminates with
          # no cleanup.
          flush_file stdout
          flush_file stderr
          c_exit(exit_code.cint)
        self.get_tree().quit(exit_code)

      if NEEDS_RESTART.removed:
        saved_state.transform = state.player.transform
        saved_state.rotation = state.player.rotation
        saved_state.connect_address = state.config.connect_address

        saved_state.flags = state.local_flags.value * savable_flags
        saved_state.player_flags = state.player.flags.value * savable_player_flags

        saved_state.restarting = true
        discard self.get_tree.reload_current_scene()

      if CONNECTING.added:
        state.status_message =
          \"""
          # Connecting...

          Trying to connect to {state.config.connect_address}.
          """
      elif CONNECTING.removed:
        state.status_message = ""

      if MOUSE_CAPTURED.added:
        let center = self.get_viewport().get_visible_rect().size * 0.5
        self.saved_mouse_position = self.get_viewport().get_mouse_position()
        warp_mouse_position(center)
        set_mouse_mode MOUSE_MODE_CAPTURED
      elif MOUSE_CAPTURED.removed:
        set_mouse_mode MOUSE_MODE_VISIBLE
        warp_mouse_position(self.saved_mouse_position)

      if RETICLE_VISIBLE.added:
        self.reticle.visible = true
      elif RETICLE_VISIBLE.removed:
        self.reticle.visible = false

    if TOUCH_CONTROLS notin state.local_flags:
      state.push_flag MOUSE_CAPTURED
    state.push_flag VIEWPORT_FOCUSED

    state.queued_action_value.changes:
      if added and change.item != "":
        # First byte is the edge: '+' press, '-' release (see
        # press_action/release_action in host_bridge).
        let queued = state.queued_action
        state.queued_action = ""
        var ev = gdnew[InputEventAction]()
        ev.action = queued[1 .. ^1]
        ev.pressed = queued[0] == '+'
        parse_input_event(ev)

  method on_size_changed() =
    self.rescale_at = get_mono_time()
    self.set_panel_width()

  method on_global_menu_action(action: string, id: string) =
    if action == "help":
      discard shell_open("http://getenu.com/docs/intro.html")
    elif action == "site":
      discard shell_open("http://getenu.com")
    elif action == "settings":
      state.push_flag SETTINGS_VISIBLE
    elif action == "openurl":
      logger("info", \"Open URL: {id}")
    elif action == "open":
      self.open_world()
    elif action == "welcome":
      state.config_value.value:
        level_dir = ""
      state.player.transform = Transform.init(origin = vec3(0, 2, 0))
      state.player.rotation = 0
      change_loaded_level("welcome", "tutorial")
    else:
      warn "Unknown action", action, id

  proc open_world() =
    ## File > Open... (macOS only, from the menu or ⌘O). The same native
    ## directory picker as Settings > Level > Open..., and the same rules for
    ## what a picked directory means. The dialog is modal on the main thread, so
    ## release the pointer first — otherwise the mouse stays captured by a game
    ## the player can't see behind the dialog.
    state.pop_flag MOUSE_CAPTURED
    let picked = file_dialog(fdOpenDir, path = state.config.world_dir)
    if ?picked:
      open_picked_dir(picked)

  proc switch_world(diff: int) =
    var config = state.config
    if diff != 0:
      change_loaded_level(
        resolve_level_name(state.config.world, state.config.level, diff),
        state.config.world_dir,
      )
    else:
      # force a reload of the current world
      let current_level = state.config.level_dir
      state.config_value.value:
        level_dir = ""
      state.config_value.value:
        level_dir = current_level

  method unhandled_input*(event: InputEvent) =
    if event of InputEventKey:
      let event = InputEventKey(event)
      # Left alt support. raw_code is an enu specific addition
      if (host_os == "macosx" and event.raw_code == 58) or
          (host_os == "windows" and event.raw_code == 56) or
          (host_os == "linux" and event.raw_code == 65513):
        if event.pressed:
          state.push_flag COMMAND_MODE
        else:
          state.pop_flag COMMAND_MODE

    if EDITOR_VISIBLE in state.local_flags or DOCS_VISIBLE in state.local_flags or
        CONSOLE_VISIBLE in state.local_flags:
      if event.is_action_pressed("zoom_in"):
        state.config_value.value:
          font_size = state.config.font_size + 1
      elif event.is_action_pressed("zoom_out"):
        state.config_value.value:
          font_size = state.config.font_size - 1
    else:
      if event.is_action_pressed("next"):
        state.update_action_index(1)

      if event.is_action_pressed("previous"):
        state.update_action_index(-1)

    # NOTE: alt+enter isn't being picked up on windows if the editor is
    # open. Needs investigation.
    if event.is_action_pressed("toggle_fullscreen") or (
      host_os == "windows" and COMMAND_MODE in state.local_flags and
      EDITOR_VISIBLE in state.local_flags and event of InputEventKey and
      event.as(InputEventKey).scancode == KEY_ENTER
    ):
      state.config_value.value:
        full_screen = not state.config.full_screen
    elif event.is_action_pressed("open_world"):
      # Bound on macOS only (⌘O); the base action ships with no events, so this
      # never fires elsewhere.
      self.open_world()
      self.get_tree().set_input_as_handled()
    elif event.is_action_pressed("settings"):
      state.set_flag SETTINGS_VISIBLE, SETTINGS_VISIBLE notin state.local_flags
    elif event.is_action_pressed("next_level"):
      self.switch_world(+1)
    elif event.is_action_pressed("prev_level"):
      self.switch_world(-1)
    elif event.is_action_pressed("save_and_reload"):
      state.player.flags -= PLAYING
      state.push_flag RESETTING_VM
      self.switch_world(0)
      state.pop_flag RESETTING_VM
      self.get_tree().set_input_as_handled()
    elif event.is_action_pressed("pause"):
      state.paused = not state.paused
    elif event.is_action_pressed("clear_console"):
      state.console.log.clear()
    elif event.is_action_pressed("toggle_console"):
      if CONSOLE_VISIBLE in state.local_flags:
        state.pop_flags CONSOLE_VISIBLE, CONSOLE_FOCUSED
      else:
        state.push_flags CONSOLE_VISIBLE, CONSOLE_FOCUSED
    elif event.is_action_pressed("quit"):
      if host_os != "macosx":
        state.push_flag QUITTING
    elif event.is_action_pressed("change_mode"):
      var mode = state.config.environment
      let keys = environments.keys.to_seq
      while (mode = keys.sample; mode == state.config.environment):
        discard
      state.config_value.value:
        environment = mode
    elif EDITOR_VISIBLE notin state.local_flags:
      if event.is_action_pressed("toggle_mouse_captured"):
        state.set_flag MOUSE_CAPTURED, MOUSE_CAPTURED notin state.local_flags
        self.get_tree().set_input_as_handled()

    if state.player.tool != DISABLED:
      if event.is_action_pressed("toggle_code_mode"):
        if state.player.tool != CODE_MODE:
          if state.player.tool in state.player.tools:
            self.last_tool = state.player.tool
          state.player.select_tool CODE_MODE
        else:
          state.player.select_tool self.last_tool
      elif event.is_action_pressed("mode_1"):
        state.player.select_tool CODE_MODE
      elif event.is_action_pressed("mode_2"):
        state.select_or_modify BLUE_BLOCK
      elif event.is_action_pressed("mode_3"):
        state.select_or_modify RED_BLOCK
      elif event.is_action_pressed("mode_4"):
        state.select_or_modify GREEN_BLOCK
      elif event.is_action_pressed("mode_5"):
        state.select_or_modify BLACK_BLOCK
      elif event.is_action_pressed("mode_6"):
        state.select_or_modify WHITE_BLOCK
      elif event.is_action_pressed("mode_7"):
        state.select_or_modify BROWN_BLOCK
      elif event.is_action_pressed("mode_8"):
        state.player.select_tool PLACE_BOT
      elif event.is_action_pressed("stack_up"):
        state.set_create_mode true
      elif event.is_action_pressed("stack_down"):
        state.set_create_mode false

  method on_meta_clicked(url: string) =
    if url.starts_with("nim://"):
      assert ?state.player.open_sign
      state.player.open_sign.owner.eval = url[6 ..^ 1]
    elif url.starts_with("thing://"):
      let id = url[7 ..^ 1]
      for thing in state.things:
        if thing.id == id:
          state.player.coding = thing
          return
      logger("err", \"Unable to open thing {id}")
    elif shell_open(url) != godotcoretypes.Error.OK:
      logger("err", \"Unable to open url {url}")
