import types
export types

import ed/utils
import ed/lifecycle
export lifecycle
import
  std/[
    sequtils, strutils, sugar, macros, asyncfutures, importutils, typetraits,
    posix,
  ]
export utils, sequtils, strutils, sugar, importutils

### Globals ###

const enu_version* = static_exec("git describe --tags HEAD")
var state* {.threadvar.}: GameState
var saved_state* {.threadvar.}: SavedState
var display_mismatches* {.threadvar.}: int
  ## Chunks the main thread has seen the screen show differently from the
  ## model (build_node's `check_display`). A test run with any fails.
const animation_duration* = 0.3

### Sugar ###

from sugar import dup, dump, collect
import std/[with, sets, tables]
import std/times except seconds
import pkg/[pretty, flatty]

export with, sets, tables, pretty, flatty, times.`<`

template init*[K, V](_: type Table[K, V]): Table[K, V] =
  Table[K, V].default

### Debug

export dump

import pkg/chronicles
export chronicles

template nim_filename*(): string =
  instantiation_info(full_paths = true).filename

### options ###

import options
export options

proc `||=`*[T](opt: var Option[T], val: T): T {.discardable.} =
  if not opt.is_some:
    opt = some(val)
    result = val
  else:
    result = opt.get()

proc `||`*[T](a: Option[T], b: T): T =
  if ?a: a.get else: b

proc `||`*[T](a, b: T): T =
  if ?a: a else: b

converter from_option*[T](val: Option[T]): T =
  val.get()

proc optional_get*[T](self: var HashSet[T], key: T): Option[T] =
  if key in self:
    result = some(self[key])
  else:
    result = none(T)

### Vector3 ###

import core/godotcoretypes, core/vector3, core/vector2, math

const
  UP* = vec3(0, 1, 0)
  DOWN* = vec3(0, -1, 0)
  BACK* = vec3(0, 0, 1)
  FORWARD* = vec3(0, 0, -1)
  RIGHT* = vec3(1, 0, 0)
  LEFT* = vec3(-1, 0, 0)

proc vec3*(x, y, z: int): Vector3 {.inline.} =
  vec3(x.float, y.float, z.float)

proc vec3*(x: int | float): Vector3 {.inline.} =
  vec3(x, x, x)

proc vec2*(x: int | float): Vector2 {.inline.} =
  vec2(x, x)

proc trunc*(self: Vector3): Vector3 {.inline.} =
  vec3(trunc(self.x), trunc(self.y), trunc(self.z))

proc inverse_normalized*(self: Vector3): Vector3 {.inline.} =
  (self - vec3(self.length, self.length, self.length)) * -1

proc first*[T](arr: open_array[T], test: proc(x: T): bool): Option[T] =
  for item in arr:
    if test(item):
      return some(item)

proc round*(v: Vector3): Vector3 {.inline.} =
  vec3(v.x.round(), v.y.round(), v.z.round())

proc is_axis_aligned*(v: Vector3): bool {.inline.} =
  v in [UP, DOWN, LEFT, RIGHT, FORWARD, BACK]

proc limit_length*(self: Vector2, length: float): Vector2 =
  let l = self.length()
  result = self
  if l > 0 and length < l:
    result /= l
    result *= length

proc within*(
    self: Vector2, position: Vector2, size: Vector2, scale = vec2(1.0, 1.0)
): bool =
  let x = self.x >= position.x and self.x <= position.x + (size.x * scale.x)
  let y = self.y >= position.y and self.y <= position.y + (size.y * scale.y)
  result = x and y

# Basis

proc `x=`*(self: var Basis, value: Vector3) {.inline.} =
  self.elements[0].x = value.x
  self.elements[1].x = value.y
  self.elements[2].x = value.z

proc `y=`*(self: var Basis, value: Vector3) {.inline.} =
  self.elements[0].y = value.x
  self.elements[1].y = value.y
  self.elements[2].y = value.z

proc `z=`*(self: var Basis, value: Vector3) {.inline.} =
  self.elements[0].z = value.x
  self.elements[1].z = value.y
  self.elements[2].z = value.z

proc surrounding*(point: Vector3): seq[Vector3] =
  collect(new_seq):
    for x in 0 .. 2:
      for y in 0 .. 2:
        for z in 0 .. 2:
          point + vec3(x - 1, y - 1, z - 1)

proc plane_cells_between*(a, b: Vector3, axis: int): seq[Vector3] =
  ## The cells crossed between `a` and `b` on the plane perpendicular to
  ## `axis`, exclusive of both endpoints. 4-connected, so a fast diagonal
  ## sweep fills with no pinholes.
  let (ua, va) =
    case axis
    of 0: (1, 2)
    of 1: (0, 2)
    else: (0, 1)
  var
    u = a[ua].int
    v = a[va].int
  let
    du = abs(b[ua].int - u)
    dv = abs(b[va].int - v)
    su = cmp(b[ua].int, u)
    sv = cmp(b[va].int, v)
  var err = du - dv
  for i in 1 .. du + dv:
    if err > 0:
      u += su
      err -= 2 * dv
    else:
      v += sv
      err += 2 * du
    if i < du + dv:
      var cell = a
      cell[ua] = u.float32
      cell[va] = v.float32
      result.add cell

# math

const CMP_EPSILON = 0.00001
proc roughly_zero[T](s: T): bool =
  abs(s) < CMP_EPSILON

proc lerp*(self, other, t: float): float {.inline.} =
  self + t * (other - self)

proc wrap*[T](value, min, max: T): float =
  let range = max - min
  if range.roughly_zero:
    min
  else:
    value - (range * floor((value - min) / range))

# output

proc logger*(level, msg: string) =
  if not state.logger.is_nil:
    state.logger(level, msg)
  else:
    error "logger not initialized", level, msg

proc debug*(self: GameState, args: varargs[string, `$`]) =
  logger("debug", args.join)

proc info*(self: GameState, args: varargs[string, `$`]) =
  logger("info", args.join)

proc err*(self: GameState, args: varargs[string, `$`]) =
  logger("err", \"[color=#FF0000]{args.join}[/color]")

proc strip_colors(s: string): string =
  ## Without the terminal's color codes, which the console shows as junk.
  var i = 0
  while i < s.len:
    if s[i] == '\e' and i + 1 < s.len and s[i + 1] == '[':
      i += 2
      while i < s.len and s[i] notin {'A' .. 'Z', 'a' .. 'z'}:
        inc i
      inc i
    else:
      result.add s[i]
      inc i

when not defined(no_godot):
  import pkg/godot

  when default_chronicles_stream.outputs.tuple_len > 0:
    default_chronicles_stream.outputs[0].writer = proc(
        log_level: LogLevel, msg: LogOutputStr
    ) {.gcsafe.} =
      try:
        # when defined(release):
        godot.print msg
        if log_level >= ERROR and not state.logger.is_nil:
          state.err(msg.strip_colors)
        # else:
        #   if log_level >= INFO:
        #     echo msg
      except Exception as e:
        error "Error in logging", error = e.msg

  when default_chronicles_stream.outputs.tuple_len > 1:
    discard default_chronicles_stream.outputs[1].open(
      \"logs/enu-{times.now().format(\"yyyyMMdd-HHmmss\")}.log", fm_append
    )

# misc

template breakpoint*() =
  {.line.}:
    discard `raise` SIGINT

proc resolve_level_name*(world, level: string, diff: int): string =
  var level = level
  let prefix = world & "-"
  level.remove_prefix(prefix)
  var og_num =
    try:
      level.parse_int
    except ValueError:
      1
  let num = og_num + diff
  result =
    if diff < 0 and num < 1:
      prefix & $og_num
    else:
      prefix & $num

proc init*(_: type Future, T: type, proc_name = ""): Future[T] =
  return new_future[T](proc_name)

import pkg/core/transforms
export transforms

import pkg/godot

import ed
export ed

# In Nim, not through Godot's API: they work without Godot (unit tests), and
# run per voxel in queries.

proc apply*(t: Transform, point: Vector3): Vector3 =
  t.basis.xform(point) + t.origin

proc then_into*(inner, outer: Transform): Transform =
  ## `inner` followed by `outer`: Godot's `outer * inner`.
  result.basis = outer.basis * inner.basis
  result.origin = outer.apply(inner.origin)

proc inverted*(t: Transform): Transform =
  ## Undoes `t`, scale included.
  result.basis = t.basis.inverse
  result.origin = result.basis.xform(-t.origin)

proc world_transform*(thing: Thing): Transform =
  ## `thing`-local -> world: its transform and every parent's, whole
  ## (rotation and scale too, as its node shows it). A GLOBAL thing is placed
  ## in the world, so its parents don't move it.
  result = thing.transform
  var thing = thing
  while GLOBAL notin thing.global_flags and ?thing.parent:
    thing = thing.parent
    result = result.then_into(thing.transform)

proc world_from*(self: Vector3, thing: Thing): Vector3 =
  ## A point in `thing`'s space, in the world. Nil `thing` is the world.
  if thing.is_nil: self else: thing.world_transform.apply(self)

proc local_into*(self: Vector3, thing: Thing): Vector3 =
  ## Inverse of `world_from`: a world point in `thing`'s space.
  if thing.is_nil: self else: thing.world_transform.inverted.apply(self)

proc grid_aligned*(t: Transform): bool =
  ## Neither rotated nor scaled, so voxel cells line up with world cells.
  let b = t.basis
  for (v, axis) in [(b.x, vec3(1, 0, 0)), (b.y, vec3(0, 1, 0)), (b.z, vec3(0, 0, 1))]:
    if (v - axis).length > 0.001:
      return false
  true

proc `+=`*(self: Ed[string], str: string) =
  self.value = self.value & str

proc origin*(self: Ed[Transform]): Vector3 =
  self.value.origin

proc `origin=`*(self: Ed[Transform], value: Vector3) =
  var transform = self.value
  transform.origin = value
  self.value = transform

proc basis*(self: Ed[Transform]): Basis =
  self.value.basis

proc `basis=`*(self: Ed[Transform], value: Basis) =
  var transform = self.value
  transform.basis = value
  self.value = transform

proc init*(_: type Basis): Basis =
  init_basis()

proc yaw_basis*(degrees: float): Basis =
  init_basis(vec3(0.0, float32(deg_to_rad(degrees)), 0.0))

proc init*(_: type Transform, origin = vec3()): Transform =
  result = init_transform()
  result.origin = origin

proc init*(_: type Transform, origin: Vector3, yaw_deg: float): Transform =
  result.basis = yaw_basis(yaw_deg)
  result.origin = origin

proc write_file_if_changed*(path, content: string) =
  ## Skip the write when the on-disk content already matches, so unchanged
  ## saves don't bump the mtime. File watchers — including other Enu
  ## instances on the same level — treat any mtime change as a change, and
  ## rewriting identical content makes two instances reload-loop forever.
  try:
    if read_file(path) == content:
      return
  except OSError, IOError:
    discard
  write_file(path, content)

proc init*(_: type Code, nim: string, runner = state.server_ctx_name): Code =
  ## `runner` is the ed context that should run the code — the server's
  ## worker. It defaults to `state.server_ctx_name`, which is set on the
  ## server (and on server→server links). A plain client has no `state`, so
  ## a client authoring a unit's script passes the server's id explicitly
  ## (see `Enu.server_ctx_id`); the server's code watch only acts on a
  ## change whose `runner` matches its own context. On the server the owner
  ## is this worker; a client (nil state) owns it as the server too.
  let owner = if state.is_nil: runner else: state.worker_ctx_name
  Code(owner: owner, runner: runner, nim: nim)

proc update_action_index*(state: GameState, change: int) =
  # Cycle through the available tools only, skipping NONE/DISABLED and any tool
  # the scripts have hidden.
  let available = to_seq(CODE_MODE .. PLACE_BOT).filter_it(it in state.player.tools)
  if available.len == 0:
    return

  var index = available.find(state.player.tool)
  if index == -1:
    # Not currently on an available tool (e.g. NONE) — step in from the edge.
    index = if change >= 0: -1 else: 0
  index = (index + change) mod available.len
  if index < 0:
    index += available.len

  state.player.tool = available[index]

proc require_lifetime*(thing: Thing): Lifetime =
  ## The Thing's owner Lifetime, created on demand. Locally built things get one in
  ## `init_thing`, but things arriving via sync are reconstructed through flatty's
  ## `parse` (which skips `init_thing`), so their lifetime is nil until first use.
  ## Any code binding a watcher to a thing goes through here, so a synced thing
  ## still gets a real Lifetime the moment it's watched.
  if thing.lifetime.is_nil:
    thing.lifetime = new_lifetime()
  thing.lifetime

template watch*[T](zen: Ed[T], thing: untyped, body: untyped) =
  when thing is Thing:
    mixin thread_ctx
    let zid = zen.changes:
      # The CLOSED a finished lifetime sends isn't a change, and by then the
      # thing may be partway through its teardown.
      if not closed():
        body
    zen.bind_lifetime(thing.require_lifetime, zid)
    make_discardable(zid)
  else:
    {.
      error:
        "Watch needs a Thing object to bind its lifetime to. The Thing " &
        "can be passed explicitly, or found implicitly by evaluating " &
        "`self.model`, then `self`."
    .}

template watch*[T](zen: Ed[T], body: untyped) =
  when compiles(self.model):
    watch(zen, self.model, body)
  else:
    watch(zen, self, body)

# from https://forum.nim-lang.org/t/5481#34239
macro enum_fields*(n: typed): untyped =
  let impl = get_type(n)
  expect_kind impl[1], nnk_enum_ty
  result = nnk_bracket.new_tree()
  for f in impl[1]:
    case f.kind
    of nnk_sym, nnk_ident:
      result.add new_lit(f.str_val)
    else:
      discard

template value*[T](self: Ed[T], body: untyped) {.dirty.} =
  block:
    var value = self.value
    with value:
      body
    self.value = value

var deferred {.threadvar.}: seq[proc() {.closure, gcsafe.}]
template after_boop*(body: untyped) =
  deferred.add proc() =
    body

proc run_deferred*() =
  # A deferred proc may itself `after_boop` more work (e.g. load_level defers
  # change_loaded_level, whose reload defers scene adds). Snapshot and clear the
  # queue before running so those additions land in a fresh queue for the next
  # tick, rather than mutating the seq we're iterating (which trips the
  # "length changed while iterating" assertion and kills the worker thread).
  if deferred.len == 0:
    return
  let batch = deferred
  deferred = @[]
  for fn in batch:
    fn()

const environments* = {
  "default": 0.0,
  "blue": 0.0,
  "bright": 0.0,
  "bw": 0.0,
  "bw2": 0.0,
  "bw3": 0.0,
  "noir": 0.0,
  "dream": 0.0,
  "opposite": 0.0,
  "none": 0.0,
  "arcade": 0.1,
  "gb": 0.02,
  "gb2": 0.02,
  "strange": 0.5,
  "wild_imagination": 0.3,
}.to_table

template `?=`*[T](a: var T, b: T) =
  if not ?a:
    a = b

template `?`*[T](self: seq[T]): bool =
  self.len > 0

template `?`*(self: Table): bool =
  self.len > 0

template `?`*(self: tuple): bool =
  self != self.type.default

template `?`*(self: bool): bool =
  self

proc first_key*[K, V](self: Table[K, V]): K =
  for key in self.keys:
    return key
