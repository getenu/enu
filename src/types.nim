import std/[tables, monotimes, times, sets, options, macros, hashes]

type
  # A general way to run a query against a thing from another context (another
  # thread, or a remote process over the network). The asker fills in a
  # ThingQuery and sets the thing's `query` to it with state PENDING; the
  # context that owns the thing's behavior answers by writing the same value
  # back with `result`/`error` filled in and state DONE. Today only
  # EPHEMERAL bots subscribe for answers (see bots.nim and bot_node.nim), but the
  # slot exists on every thing.
  ThingQueryKind* = enum
    BLANK
    SCREENSHOT
    EVAL
    CONSOLE
    CLEAR_CONSOLE
    LEVEL_DIR
    WORLD_DIR
    PING

  ThingQueryState* = enum
    IDLE
    PENDING
    READY
    DONE

  ThingQuery* = object
    kind*: ThingQueryKind
    code*: string
    result*: string
    error*: string
    state*: ThingQueryState
    top_level*: bool
    thing_id*: string
    screenshot_from_player*: bool
    screenshot_with_ui*: bool
    screenshot_top_down*: bool
    screenshot_size*: float

import godotapi/[spatial, ray_cast]
import pkg/core/godotcoretypes except Color
import pkg/core/[vector3, basis, aabb, godotbase]
import pkg/compiler/[ast, lineinfos, semdata]
import ed
import models/colors, libs/[eval, coroutines, vm_exec_state, bake_sites]
export BakeSite

from pkg/godot import NimGodotObject

export Vector3, Transform, Basis, vector3, basis, AABB, aabb
export godotbase except print
export Interpreter
export lineinfos.`==`

const
  ChunkDim* = 16
  CHUNK_VOLUME* = ChunkDim * ChunkDim * ChunkDim # 4096
  ChunkSize* = vec3(16, 16, 16)
  MAX_BUILD_DIMENSION* = 65535 # VoxelBuffer.MAX_SIZE
  EMPTY_VOXEL* = 0'u16

  # Voxel color index ranges. 0..6 are the named `Colors`; 7..63 are reserved
  # for named-palette growth; STATIC_COLOR_BASE+ are per-Shared static RGB
  # palette entries (env-independent).
  STATIC_COLOR_BASE* = 64
  MAX_STATIC_COLORS* = 4096
  MAX_FRAMES* = 64
    ## Animation frame cap per build: frames persist across script re-runs
    ## (clearing is explicit via clear_frames), so an unguarded save
    ## in a loop would grow forever. Call 65 raises.

  # Delta thresholds
  MAX_CHANGES_FOR_DELTA* = 100
  MAX_DELTAS_BEFORE_SNAPSHOT* = 100

  MAIN_CHUNK_CACHE_CAP* = 256
    ## Max decoded chunks resident on the main thread (~2 MB at u16 cells).
    ## Main only runs interactive point queries, so a bounded LRU suffices;
    ## the worker is unbounded (see VoxelStore.cache_cap). Eviction is an
    ## O(cap) scan per miss-at-cap (see cached_chunk) — fine at this size,
    ## but rethink it (a real LRU list, or sampled eviction) before growing
    ## past ~512.

type
  PackedVoxel* = uint16

  SnapshotData* = object
    data*: string

  DeltaUpdate* = object
    data*: string

  PackedChunk* = SnapshotData # Legacy alias

  VoxelKind* = enum
    ## Ordinals are persisted (JSON edits) and on the wire — keep positions.
    HOLE
    PERSISTED ## hand-style edits; saved with the unit and restored on load
    TRANSIENT ## dropped on script restart — the script regenerates them

  VoxelInfo* = tuple[kind: VoxelKind, color: Color]

  Pen* = tuple[position: Transform, color: Color, drawing: bool]
    ## A build's drawing context — turtle pose, color, pen-down state.
    ## Scripts capture and restore it through the `pen` accessor. A plain
    ## tuple for now; it will grow into an object.

  FrameData* = object
    ## One frame's blocks as packed chunks, outside the synced tables: the
    ## frame file format, and what playback reads a frame through.
    chunks*: Table[Vector3, SnapshotData]

  BakeEntry* = object
    ## One `bake` key's recorded blocks, relative to the turtle pose and frame
    ## its block started on.
    frames*: Table[int, FrameData]
      ## By frame offset. Chunks are in the start pose's space.
    end_pose*: Transform
      ## Where the turtle ended, relative to where it started.
    end_frame*: int
    color*: Option[Color]
      ## The pen color the body left, if it changed it.
    drawing*: Option[bool]
      ## Likewise whether the turtle draws.
    erasing*: HashSet[tuple[offset: int, chunk: Vector3]]
      ## The recorded chunks that erase somewhere: a replay onto an empty chunk
      ## can't take those as is. Worked out on record and load, not saved.

  BakeCapture* = object
    ## A `bake` block whose body is running: what it has drawn so far.
    key*: string
    start*: Transform
    start_frame*: int
    start_color*: Color
    start_drawing*: bool
    cells*: Table[int, Table[Vector3, array[CHUNK_VOLUME, PackedVoxel]]]

  BakeState* = object
    ## A build's `bake` bookkeeping. Host-local.
    entries*: Table[string, BakeEntry]
      ## What each `bake` key drew, so a run can replay it.
    running*: seq[BakeCapture]
      ## The `bake` blocks whose bodies are running, innermost last.
    key_sites*: Table[string, string]
      ## Where each keyed `bake` this run was called from, so two blocks can't
      ## share a key.
    serial*: int
      ## Changes with `entries`; the save writes them when it differs from
      ## `saved_serial`.
    saved_serial*: int

  AutoRamp* = object
    ## `speed = auto`'s ramp: `active` while the draw rate is ramping up,
    ## `started` once the first block anchors the clock at `start`, `done` after
    ## it has handed off to ASAP -- so a later `speed = auto` (e.g. an `asap:`
    ## block restoring the speed) doesn't restart a finished ramp.
    active*: bool
    started*: bool
    done*: bool
    start*: MonoTime

  DrawState* = object
    ## How a build's script is drawing. Host-local.
    drawing*: bool
      ## The pen is down: moves draw.
    voxels_per_frame*: float
    voxels_remaining_this_frame*: float
    ramp*: AutoRamp
    holes_settled*: bool
      ## This run's initial batch of drawing is over (see settle_holes).

  Playback* = object
    ## How a build plays its frames. One synced value, so a change -- a `play`
    ## or a `stop` -- arrives whole.
    fps*: float
      ## > 0 while playing; the server advances `current_frame` at this rate.
    loop*: bool = true
    first*: int
    last*: int
      ## The frames playback runs through; `play` checks none are missing.

  FrameChunk* = tuple[frame: int, loc: Vector3]
    ## A chunk of one frame. `frame` is a frame id, not an index: ids are
    ## stable while frames are inserted and deleted (see `frame_order`).

  EditKey* = tuple[id: string, frame: int, loc: Vector3]

  FrameOrder* = object
    ids*: seq[int]
    next_id*: int
      ## The id the next new frame gets. It travels with `ids` so every side
      ## agrees on it: an id handed out twice puts two frames' blocks in one.
    unvisited*: seq[int]
      ## Ids of frames the script hasn't moved to yet. Moving to one first
      ## gives it the manual blocks of the nearest visited frame before it.

type
  EnuError* = object of CatchableError
  ResourceLimitError* = object of CatchableError
  PlayerFlags* = enum
    PLAYING
    FLYING
    GOD
    RUNNING
    FLY_DISABLED

  LocalStateFlags* = enum
    COMMAND_MODE
    EDITOR_VISIBLE
    CONSOLE_VISIBLE
    BLOCK_TARGET_VISIBLE
    RETICLE_VISIBLE
    DOCS_VISIBLE
    SETTINGS_VISIBLE
    MOUSE_CAPTURED
    PRIMARY_DOWN
    SECONDARY_DOWN
    EDITOR_FOCUSED
    CONSOLE_FOCUSED
    DOCS_FOCUSED
    SETTINGS_FOCUSED
    VIEWPORT_FOCUSED
    ALT_FLY_SPEED
    LOADING_SCRIPT
    SERVER
    QUITTING
    RESETTING_VM
    NEEDS_RESTART
    CONNECTING
    SCENE_READY
    TOUCH_CONTROLS
    FULL_WIDTH_PANELS
    EDITOR_OPENING
    EDITOR_CLOSING
    TEST_MODE
    CHECK_BAKES
      ## Test mode that only checks a level's saved bakes still match its
      ## scripts: a bake that would have to run its body fails it.
    CREATE_MODE
      ## The next block placed starts a new unit, whatever it's next to.
      ## Cleared once it has.
    SPAWN_HELD
      ## LOCAL (never synced): this main thread is holding its player at the
      ## spawn — frozen (no gravity/movement/look) with the splash up — until
      ## its own copy of the units ahead of the PLAYERS step has rendered. Each
      ## client releases independently; the server can't know a remote client's
      ## render state. game.process computes it from the synced LOAD_SCREEN
      ## signal plus the local render readiness of the gate units.

  GlobalStateFlags* = enum
    LOADING_LEVEL
    SPAWNING
      ## Unused; superseded by the local SPAWN_HELD spawn gate. Kept because
      ## these ordinals are on the wire — append, never reorder/remove.
    LOAD_SCREEN
      ## Server-authored "splash phase" signal: an opaque splash covers the
      ## viewport while the units ahead of the PLAYERS load_order step load.
      ## Set at load start when there are pre-PLAYERS units, cleared at the
      ## PLAYERS step — meaning "splash phase over; reveal once your local
      ## copy of those units has rendered." Each main thread turns it into
      ## its own local SPAWN_HELD (see game.process).

  LocalModelFlags* = enum
    HOVER
    TARGET_MOVED
    HIGHLIGHT
    JOIN_TARGET
      ## The unit a block placed now would go to. Glows like HIGHLIGHT.

  GlobalModelFlags* = enum
    GLOBAL
    VISIBLE
    LOCK
    READY
    SCRIPT_INITIALIZING
    SCRIPT_LOADING
    SCRIPT_RUNNING
    DIRTY
    RESETTING
    HIGHLIGHT_ERROR
    ASAP_MODE
    EPHEMERAL
      ## Set on things owned by a remote client context — the human's
      ## Player and any client-owned bot (MCP, scripted agents). Agent
      ## things survive level reloads (peer to the human), are skipped
      ## by level persistence (their lifecycle is the client's, not
      ## the level's), and get cleaned up when their owning context
      ## unsubscribes — matched on the thing's `owner_ctx` (the ctx that
      ## created it), which worker.nim reaps on unsubscribe.
    VOXEL_VIEWER
      ## The thing streams voxel terrain around itself: the server attaches
      ## a VoxelViewer node so chunks near the thing get meshed even when no
      ## player is nearby. Off by default — players bring their own viewer,
      ## and most things don't need one. Set it on agent bots that take
      ## screenshots away from the player.
    TRANSFERRING
      ## Transient: the thing is being moved between things collections (see
      ## `adopt`/`release`). The add isn't a new thing (no re-join or
      ## re-watch), and the GLOBAL change it brings reparents the node without
      ## the start_transform origin shift a script's own `global` toggle gets
      ## (the mover sets the transform). Synced, so every context sees it.

  Tools* = enum
    CODE_MODE
    BLUE_BLOCK
    RED_BLOCK
    GREEN_BLOCK
    BLACK_BLOCK
    WHITE_BLOCK
    BROWN_BLOCK
    PLACE_BOT
    NONE
    DISABLED

  TaskStates* = enum
    RUNNING
    DONE
    NEXT_TASK

  ConsoleModel* = ref object
    log*: Ed[seq[string]]

  GameNodes* = object
    ## The Godot nodes the game hands around. Each side has its own.
    game*: Node
    data*: Node
    player*: Node
    player_camera*: Node
    screenshot_camera*: Node
    screenshot_viewport*: Node

  GameState* {.ed.} = ref object
    local_flags* {.local.}: set[LocalStateFlags]
    wants* {.local.}: seq[LocalStateFlags]
    global_flags* {.id: "state_global_flags".}: set[GlobalStateFlags]
    config* {.local, id: "config".}: Config
    gravity* {.ignore.}: float = -80.0
    nodes* {.ignore.}: GameNodes
    screenshot_counter* {.ignore.}: int
    player* {.local.}: Player
    things* {.id: "root_things", owns_members.}: seq[Thing]
      ## OWNS_MEMBERS (ownerless): nothing cascades into root things, but ed
      ## indexes the members so partial subscribers get each thing's ownership
      ## closure pushed ahead of the collection (husk-free parse).
    ground* {.ignore.}: Ground
    console* {.ignore.}: ConsoleModel
    paused* {.local.}: bool
      ## Set on main (the pause key); script runs on the worker check it.
    show_prototypes* {.ignore.}: bool = true
    show_tools* {.ignore.}: bool = true
      ## level.json: false starts with no tools (script adds them)
    start_transform* {.ignore.}: Transform
      ## level.json: the spawn pose applied to every player at the PLAYERS
      ## load_order step (and, later, to mid-session joins).
    load_order* {.ignore.}: seq[string]
      ## The unit ids in level.json's load_order, as read at load. save_level
      ## regenerates the list but preserves this order where dependencies
      ## allow, appending genuinely new units at the end — so the order the
      ## level loads in (and, later, streams in) stays stable and authorable.
    frame_count* {.ignore.}: int
    disable_packed_chunks* {.ignore.}: bool # Runtime toggle for packed chunk format
    queued_action* {.local.}: string
    open_url* {.local.}: string
      ## A web link clicked in a page, for the main thread to open: the
      ## worker can't do it on every platform.
    scale_factor* {.ignore.}: float
    worker_ctx_name* {.ignore.}: string
    server_ctx_name* {.local.}: string
      ## Context running scripts (self if Server, remote otherwise)
    level_name* {.id: "level_name".}: string
    status_message* {.local.}: string
    voxel_tasks* {.local.}: int
    ignored_touches* {.ignore.}: set[byte]
    logger* {.ignore.}: proc(level, msg: string) {.gcsafe.}
    test_exit_code* {.local.}: int = -1
      ## -1 = not set, 0 = success, 1+ = failure count
    net_bytes_sent* {.local.}: int64
    net_bytes_received* {.local.}: int64
    net_connections* {.local.}: int
    ed_mem* {.local.}: int # worker ctx resident body bytes (evictor)

  Model* {.ed.} = ref object of EdRef
    target_point* {.ignore.}: Vector3
    target_normal* {.ignore.}: Vector3
    local_flags* {.local.}: set[LocalModelFlags]
    global_flags*: set[GlobalModelFlags]
    node* {.ignore.}: Spatial

  Ground* = ref object of Model

  Shared* {.ed.} = ref object of EdRef
    materials* {.ignore.}: seq[ShaderMaterial]
      ## Node-side Godot refs, shared across the unit tree's nodes. Godot refs
      ## can't sync.
    emission_colors* {.ignore.}: seq[godot.Color]
    edit_snapshots*: Table[EditKey, SnapshotData]
    edit_deltas*: Table[EditKey, Ed[seq[DeltaUpdate]]]
    palette*: seq[Color]
      ## Static (non-named) voxel colors for this unit tree, in allocation
      ## order. A packed color_index >= STATIC_COLOR_BASE indexes this seq.
      ## Append-only; not persisted (edit JSON stores hex, load re-allocates).
    palette_cache* {.ignore.}: Table[Color, int]
      ## Local color -> palette index cache; rebuilt when out of sync.

  CachedChunk* = ref object
    ## One decoded chunk in a VoxelStore's read-through cache: the dense cell
    ## array composed from the synced tables (packed ⊕ deltas ⊕ pending).
    cells*: array[CHUNK_VOLUME, PackedVoxel]
    count*: int ## non-empty cells — the flush gate / has-voxels signal
    tick*: int ## LRU touch stamp (only enforced where cache_cap > 0)

  VoxelStore* = ref object
    # Local per-side render wrapper. The synced tables (`packed_chunks`,
    # `chunk_deltas`) are owned by the Build (Build Ed fields) and merely
    # referenced here; the rest (`chunk_cache`, `pending_*`, …) is local state
    # decoded on demand per side.
    ctx* {.cursor.}: EdContext
      # back-ref; the Build owns this VoxelStore, ctx outlives it
    thing_id*: string # For edit key construction
    immediate*: bool
      ## Apply draws straight to the synced `chunk_deltas`/`edit_deltas` tables
      ## instead of buffering into `pending_*` for a later `flush_dirty_*`. The
      ## app's worker batches through the buffer; an external client that draws
      ## without a flush loop sets this so its voxels sync as they're drawn —
      ## the same path the in-process "main" context already takes.
    # Back-ref to the owning Build (cursor — the Build outlives its wrapper). The
    # synced tables `packed_chunks`/`chunk_deltas` are read LIVE from it via procs
    # (see voxels.nim), not cached — a reload reincarnates those Ed fields, and a
    # cached copy would dangle on the destroyed table (ed revives the Build's
    # field in place, so reading through it always sees the current table).
    build* {.cursor.}: Build
    edit_snapshots*: Ed[Table[EditKey, SnapshotData]]
    edit_deltas*: Ed[Table[EditKey, Ed[seq[DeltaUpdate]]]]
    frame_id*: int
      ## The frame point reads and writes go to: the one the script draws
      ## into on the worker, the one on screen on main.
    chunk_cache*: Table[FrameChunk, CachedChunk]
      ## Lazily decoded chunks (see `cached_chunk` in voxels.nim). Point reads
      ## and writes go through here; snapshot arrival invalidates, delta
      ## arrival pokes. Bulk iteration composes throwaway arrays instead so a
      ## full-build scan can't flush the hot set.
    cache_cap*: int
      ## Max cached chunks; 0 = unbounded. Small on main (bounded working
      ## set for interactive point queries); unbounded on the worker (its
      ## scripts and saves touch everything anyway).
    cache_tick*: int
    local_edits*: Table[FrameChunk, Table[Vector3, VoxelInfo]]
      ## Decoded edits, per chunk, filled on first use from the synced edit
      ## tables (`load_edits`). The worker keeps them until a row changes
      ## elsewhere (`edit_row_changed`); main reads them again each frame.
    edits_loaded*: HashSet[FrameChunk]
    edits_frame*: int
      ## Main only: the `state.frame_count` its decoded edits were read in.
    writing_rows*: bool
      ## Set while this side writes the synced voxel or edit tables, so its
      ## own writes don't count as changes made elsewhere.
    hole_chunks*: Table[FrameChunk, bool]
      ## Whether each chunk's edits hold a hole, where known.
    hole_free_frames*: HashSet[int]
      ## Frames known to hold no holes at all.
    restored_frames*: HashSet[int]
      ## Frames whose blocks are known to be just their restored edits: no
      ## computed block since the last restore.
    pending_chunks*:
      Table[FrameChunk, seq[tuple[pos: Vector3, voxel: PackedVoxel]]]
    pending_snapshots*: Table[FrameChunk, SnapshotData]
      ## Whole chunks staged by the bulk load path (adopt_edit_chunks),
      ## published by the same paced flush_dirty_chunks the per-voxel buffer
      ## uses. Value = the stored blob to publish verbatim, or empty to
      ## re-encode from the cache (holes/deltas changed it). Publishing all
      ## chunks eagerly at load overshot the sync channel in one burst.
    pending_edits*:
      Table[FrameChunk, seq[tuple[pos: Vector3, voxel: PackedVoxel]]]
    on_chunk_created*: proc(chunk_id: Vector3) {.gcsafe.}
    snapshots_flushed*: int
    deltas_flushed*: int

  ColorIndexResolver* = proc(color_index: int): int64 {.gcsafe.}
    ## Maps a packed color_index to the voxel library slot the engine should
    ## render. Identity for named colors; static palette entries resolve to
    ## runtime-registered library slots.

  VoxelRenderer* = ref object
    voxel_tool*: VoxelTool
    resolver*: ColorIndexResolver
    buffer*: VoxelBuffer
    min_pos*: Vector3
    max_pos*: Vector3
    buffer_size*: Vector3
    dirty*: bool
    asap_active*: bool
    last_paste_time*: MonoTime
    last_write_time*: MonoTime

  ScriptError* = tuple[msg: string, info: TLineInfo, location: string, log: bool]
  ScriptErrors* = Ed[seq[ScriptError]]

  SightQuery* = object
    target*: Thing
    distance*: float
    answer*: Option[bool]

  Thing* {.ed.} = ref object of Model
    parent* {.cursor, ignore.}: Thing
      # back-ref; the parent owns this child via `things`
    things* {.owns_members.}: seq[Thing]
    start_transform*: Transform = Transform.init
    scale*: float = 1.0
    glow*: float
    speed*: float
    code*: Code
    script_ctx* {.ignore.}: ScriptCtx
    disabled* {.ignore.}: bool
    velocity*: Vector3
    transform*: Transform = Transform.init
    clone_of* {.ignore.}: Thing
    spawned_by* {.ignore.}: string
      ## Id of the thing whose script `.new()`'d this instance, set once at
      ## creation and never changed. Distinguishes *my* instances from foreign
      ## ones (both have `clone_of`): when a thing is destroyed, only children
      ## with `spawned_by == self.id` go down with it; everything else (real
      ## things, the player, instances spawned elsewhere) is re-rooted.
    collisions* {.local.}: seq[tuple[id: string, normal: Vector3]]
    shared*: Shared
    start_color*: Color
    color*: Color
    sight_ray* {.ignore.}: RayCast
    frame_created* {.ignore.}: int
    errors*: seq[ScriptError]
    current_line*: int
    sight_query* {.local.}: SightQuery
    eval* {.local.}: string
    anchor*: Transform = Transform.init
    rendered_voxel_count*: int
    pending_block_updates*: int
    query*: ThingQuery
    owner_ctx*: string = Ed.thread_ctx.id
      ## The context that created the thing, so the authority can reap
      ## EPHEMERAL things when that context drops, without encoding the
      ## context in the id. Replicas are built by sync, not `init`.

  BlockLogEntry* =
    tuple[
      thing_id: string,
      color: Color,
      local_position: Vector3,
      global_position: Vector3,
      timestamp: MonoTime,
    ]

  Player* {.ed.} = ref object of Thing
    colliders* {.ignore.}: HashSet[Model]
    rotation*: float
    boost*: Vector3
      ## Script-driven launch impulse (player.boost). Touched, not set, so
      ## identical repeat boosts still fire; the player node consumes it in
      ## its physics step (the walk controller rebuilds horizontal velocity
      ## from input every frame, so a plain velocity write can't launch).
    input_direction*: Vector3
    cursor_position*: tuple[line: int, col: int]
    block_log_entries* {.local.}: seq[BlockLogEntry]
    tool*: Tools
    tools*: set[Tools]
    tool_colors*: seq[Color]
      ## The block tools' colors, BLUE_BLOCK .. BROWN_BLOCK in order.
    flags*: set[PlayerFlags]
    coding*: Thing
    open_sign*: Sign
    page_clicks*: string
      ## This player's recent clicks on pages another machine's scripts built,
      ## one per line: serial, sign id, path. Whoever built the page reads them.

  Bot* {.ed.} = ref object of Thing
    animation*: string

  Sign* {.ed.} = ref object of Thing
    message*, more*: string
    width*, height*: float
    size*: float ## text height in blocks (see sign_node)
    billboard*: bool
    owner*: Thing
    text_only*: bool
    page*: string
      ## A page a script built for this sign, as a description (see
      ## page_tree), so every player's copy can show it. Empty for a plain
      ## sign, which shows its message.
    more_page*: string
      ## A page a script built for the side panel (`sign.more = some_page`),
      ## as a description. Empty when `more` is Markdown, or there's none.

  Build* {.ed.} = ref object of Thing
    # The synced voxel tables ride the build's closure as real Ed fields (like
    # `things`) — reconnected by reference after sync, with generated ids. So they
    # need no id lookup, and a reload gets fresh ids (no destroy+recreate-same-id
    # race). `voxels` is the LOCAL render wrapper (rebuilt per-side) that points
    # at these.
    packed_chunks*: Table[FrameChunk, SnapshotData]
    chunk_deltas*: Table[FrameChunk, Ed[seq[DeltaUpdate]]]
    voxels* {.ignore.}: VoxelStore
    draw_transform* {.unsynced.}: Transform = Transform.init
    # draw_transform mirrored for the render side (turtle indicator). A separate
    # field because draw_transform is written per voxel — syncing it directly
    # would flood the context queue during ASAP draws. This one is written once
    # per batch (see sync_turtle).
    turtle_transform*: Transform = Transform.init
    draw_state* {.ignore.}: DrawState
    bounds*: AABB
    bot_collisions*: bool
    frame_order*: FrameOrder = FrameOrder(ids: @[0], next_id: 1)
      ## The frames, in order, by id. Every voxel row is keyed by frame id, so
      ## inserting, deleting or moving a frame only rewrites this list.
      ## Replaced whole on change: ed's positional seq ops don't sync
      ## order-safely.
    saved_frames_hash* {.ignore.}: Hash
      ## Host-local: `frames_hash` as of the last frame save or load. Loaded
      ## frames start clean: re-encoding 24 untouched frames on every level
      ## save dominated debug-build load times.
    run_from_frame* {.ignore.}: Option[int]
      ## Host-local: the frame on screen when this run started, which the
      ## run's first move to a new frame takes its blocks from.
    bakes* {.ignore.}: BakeState
    current_frame*: int
      ## The frame on screen, by index. Playback moves it; otherwise it
      ## follows `frame`. Hand edits go to it.
    frame* {.ignore.}: int
      ## The frame the script draws into, by index. A script run starts on
      ## frame 0.
    playback*: Playback
    display_checked_frame*: int = -1
      ## The frame on screen, once the main thread's display check (build_node's
      ## `check_display`) has seen every loaded chunk show it; -1 until then.
      ## Tests wait on it.
    sealed_frames*: bool = true
      ## Bake frame meshes self-contained: chunk borders treated as open,
      ## so every chunk mesh carries its own boundary skin and any mix of
      ## displayed frames is visually closed — no seams, ever, at the cost
      ## of ~a third more (invisible, backface-culled) border quads and no
      ## neighbor-aware ambient occlusion at chunk edges. Off: meshes bake
      ## against the frame's real neighbor content — fewer quads, exact AO,
      ## but chunks displaying different frames (temporal LOD bands,
      ## catch-up after movement) can show transient seams.
    cull_down_faces*: bool
      ## Sheet hint: skip downward faces when meshing. An ocean slab's
      ## underside is never visible but costs ~a third of its geometry.
      ## Set it before drawing/playing — cached frame meshes don't rebake.

  Config* = object
    font_size*: int
    world*: string
    level*: string
    toolbar_size*: float
    show_stats*: bool
    megapixels*: float
    megapixels_override*: float
    environment*: string
    environment_override*: string
    world_dir*: string
    level_dir*: string
    data_dir*: string
    script_dir*: string
    scene*: string
    lib_dir*: string
    full_screen*: bool
    semicolon_as_colon*: bool
    listen_address*: string
    listen_address_override*: string
    connect_address*: string
    connect_address_override*: string
    run_server*: bool
    player_color*: Color
    work_dir*: string
    walk_speed*: int
    fly_speed*: int
    alt_walk_speed*: int
    alt_fly_speed*: int
    mouse_sensitivity*: float
    gamepad_sensitivity*: float
    invert_gamepad_y_axis*: bool
    screen_scale*: float
    auto_show_console*: bool

  UserConfig* = object
    font_size*: Option[int]
    toolbar_size*: Option[float]
    world*: Option[string]
    level*: Option[string]
    environment*: Option[string]
    show_stats*: Option[bool]
    god_mode*: Option[bool]
    megapixels*: Option[float]
    full_screen*: Option[bool]
    semicolon_as_colon*: Option[bool]
    run_server*: Option[bool]
    player_color*: Option[colortypes.Color]
    walk_speed*: Option[int]
    fly_speed*: Option[int]
    alt_walk_speed*: Option[int]
    alt_fly_speed*: Option[int]
    mouse_sensitivity*: Option[float]
    gamepad_sensitivity*: Option[float]
    invert_gamepad_y_axis*: Option[bool]
    listen_address*: Option[string]
    connect_address*: Option[string]
    auto_show_console*: Option[bool]

  Code* = object
    owner*: string
    runner*: string
    nim*: string

  ScriptTask* = ref object
    ## One coroutine running VM code for a script, with its own VM stack.
    coroutine*: Coroutine
    exec*: ExecState
    # Running module top-level code (a load or an eval) rather than a proc.
    top_level*: bool
    # Held to the script's time limit. Loads aren't: they compile, which can
    # be slow on a cold start.
    timed*: bool
    # Parked at a host call once it has run `park_after` without yielding,
    # rather than failing at the time limit. Not evals: their caller wants
    # the value back now.
    can_park*: bool
    result*: PNode
    # Started once this task finishes, e.g. a script's body after its load.
    then*: proc() {.gcsafe.}

  ScriptCtx* = ref object
    script*: string
    timer*: MonoTime
    # Instruction budget for the non-yielding-script watchdog: decremented by
    # the VM exec hook, TIMEOUT when exhausted. Deterministic (the same script
    # costs the same count on any machine or build type), unlike the wall-clock
    # deadline it replaces — a cold or busy machine could stall a legitimate
    # compile past any wall-clock limit, and a timeout aborting a module load
    # poisons the interpreter's import graph.
    fuel*: int64
    # Immediate draw calls (box/sphere/cylinder/draw_voxel) since the last
    # yield. The logo APIs yield naturally (they animate in-engine); the
    # immediate APIs do all their work in the bridged call, so a build script
    # could otherwise run its whole control flow in one unyielding resume.
    # Every draw_yield_interval calls the bridge requests a pause — bounding
    # the worker stall per resume and re-arming `fuel` on resume, so no
    # legitimate drawing script can exhaust the budget.
    unyielded_draws*: int
    # Running work, innermost last: the script itself, and on top of it
    # anything started while it was parked (an eval, an instance's ctor).
    tasks: seq[ScriptTask]
    # How long the script may run between yields, checked at host calls. The
    # fuel budget covers loops that never call the host. Zero is no limit.
    time_limit*: Duration
    # How long a task that can park runs before a host call parks it, so a
    # host-heavy loop shares the worker instead of hitting the time limit.
    park_after*: Duration
    resumed_at: MonoTime
    current_line*: TLineInfo
    pause_requested: bool
    module_name*: string
    file_name*: string
    exit_code*: Option[int]
    callback*: Callback
    saved_callback*: Callback
    action_running*: bool
    running*: bool
    interpreter*: Interpreter
    code*: string
    pass_context*: PContext
    last_ran*: MonoTime
    file_index*: int
    dependencies*: seq[string]
    bake_sites*: seq[BakeSite]
      ## The `bake` blocks in this script, as last compiled.
    bakes_known*: bool
      ## `bake_sites` is filled: the script has compiled at least once.
    compiled_now*: bool
      ## The current run got past compiling.
    source_keys*: Table[string, string]
      ## Hashes of the script files keyless bakes depend on, by path, since
      ## the last compile.
    compiled*: proc() {.gcsafe.}
      ## Called once the script has compiled, before any of it runs.
    last_saved_mtime*: Time
    last_saved_json_mtime*: Time

  VMError* = object of CatchableError
  QuitKind* = enum
    UNKNOWN
    TIMEOUT
    LIBRARY ## in Enu's own script library, not the script

  VMQuit* = object of VMError
    info*: TLineInfo
    kind*: QuitKind
    location*: string

  ScriptExit* = object of CatchableError
    ## Unwinds a script's coroutine after it calls `exit`.

  Callback* = proc(delta: float, timeout: MonoTime): TaskStates {.gcsafe.}

  ScriptController* = ref object
    worker_thread*: system.Thread[tuple[ctx: EdContext, state: GameState]]

  Worker* = ref object
    # Things that arrived before their data (narrow partial replica): the worker
    # join is deferred until their core containers fill. Drained per loop tick.
    pending_things*: seq[Thing]
    retry_failures*: bool
    library_error*: tuple[msg, location: string]
      ## The first error in Enu's own script library. Every script that fails
      ## afterwards shows it, since the library can't recover until restart.
    interpreter*: Interpreter
    # Use `active_thing`/`active_thing=` (scripting.nim): setting it also
    # tells the VM, which reads it from a global instead of asking the host.
    active_thing_value*: Thing
    active_handle_global*: PSym
    active_handle_interpreter*: Interpreter
    # Things cross the VM bridge as integer handles (0 is nil). Indexed by
    # handle; handles aren't reused, so a stale one can't alias a new thing.
    handle_things*: seq[Thing]
    thing_handles*: Table[Thing, int]
    failed*: seq[tuple[thing: Thing, e: ref VMQuit]]
    last_exception*: ref Exception
    player_cache*: Table[string, Player]
    module_names*: HashSet[string]
    renaming*: HashSet[string]
      ## Modules of prototypes that renamed themselves, until the rename's
      ## files move. Nothing new imports them.
    pending_renames*: HashSet[string]
      ## New ids of renamed prototypes the file watcher hasn't loaded yet.
    rename_dependents*: seq[Thing]
    base_module_names*: HashSet[string]
      ## What `module_names` held once the base API loaded; a level switch
      ## that keeps the VM goes back to it.
    first_level_handle*: int
      ## The first handle a level's things got. Earlier ones (the player)
      ## outlive a level switch.
      ## Scripts that use a renamed prototype, or failed while one was
      ## pending. They run again once it's loaded under its new name.
    watch_files_at*: MonoTime
    orphan_scripts_reported*: HashSet[string]
    eval_proc*: proc(
      code: string, top_level: bool, thing_id: string
    ): tuple[result: string, error: string] {.gcsafe.}
    update_files_proc*: proc() {.gcsafe.}
    # Test-mode result accounting, aggregated across all scripts as they
    # report (see report_test_results). Membership of state.things is not a
    # reliable "are we done" signal in test mode — the ed sync layer removes
    # finished test things — so completion is inferred from quiescence
    # (test_last_activity) and the exit code from these running totals.
    test_pass_count*: int
    test_fail_count*: int
    test_run_count*: int
    test_error_count*: int # scripts that failed to load/run (permanent)
    test_report_count*: int # scripts that reported a summary
    test_last_activity*: MonoTime

  NodeController* = ref object
    # Things that arrived before their data (narrow partial replica): the scene
    # add is deferred until their core containers fill. Drained per frame.
    pending*: seq[Thing]

  SavedState* = object
    transform*: Transform
    rotation*: float
    flags*: set[LocalStateFlags]
    player_flags*: set[PlayerFlags]
    restarting*: bool
    connect_address*: string
    error_message*: string

proc from_flatty*[N: NimGodotObject](s: string, i: var int, n: N) =
  discard

proc to_flatty*[N: NimGodotObject](s: var string, n: N) =
  discard

proc from_flatty*(s: string, i: var int, n: var ScriptCtx) =
  discard

proc to_flatty*(s: var string, n: ScriptCtx) =
  discard

proc from_flatty*(s: string, i: var int, n: var EdContext) =
  discard

proc to_flatty*(s: var string, n: EdContext) =
  discard

proc packed_chunks*(self: VoxelStore): Ed[Table[FrameChunk, SnapshotData]] =
  ## Read the Build's table live — never cache it: a reload reincarnates the Ed
  ## field (ed revives it in place), so reading through the Build always sees the
  ## current table; a cached copy would dangle on the destroyed one.
  self.build.packed_chunks

proc chunk_deltas*(self: VoxelStore): Ed[Table[FrameChunk, Ed[seq[DeltaUpdate]]]] =
  self.build.chunk_deltas

Ed.register(Player, constructor = false)
Ed.register(Build, constructor = false)
Ed.register(Sign, constructor = false)
Ed.register(Bot, constructor = false)
Ed.register(Shared)
Ed.build_accessors(GameState)
