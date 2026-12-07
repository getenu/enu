import std/[os, with, tables, math]
import godotapi/spatial
from pkg/core/godotcoretypes import Basis
import core, models/[states, colors], libs/interpreters

proc fix_parents*(self: Thing, parent: Thing) =
  self.parent = parent
  for thing in self.things:
    thing.fix_parents(self)

proc init_shared*(self: Thing) =
  assert ?self.shared_value
  if ?self.parent:
    self.shared = self.parent.shared
  elif not ?self.shared:
    if ?self.shared_value.value:
      # Adopt the synced `Shared`. The root that constructed it published it into
      # `shared_value` (below), so it rides the wire as a real ref — every other
      # context (replicas, and re-entry after a reload) takes that same instance
      # rather than minting a shadow.
      self.shared = self.shared_value.value
    elif self.shared_value.loaded:
      # Construction: the root mints its tree's `Shared`, owns the edit tables
      # under it, and *publishes* it so the singleton syncs everywhere.
      var shared = Shared(id: generate_id())
      shared.id.own:
        shared.init_ed_fields
      debug "init_shared minted fresh shared",
        thing = self.id,
        shared_id = shared.id,
        snap_table_id = shared.edit_snapshots.id
      self.shared_value.value = shared
      self.shared = shared
    # else: narrow replica — `shared_value` is an unloaded placeholder; the
    # synced value is on its way. Leave `self.shared` nil; reads heal once the
    # fill lands and init_shared re-runs (via init_voxels_if_needed / join).
    if ?self.shared:
      # `Shared` is a standalone EdRef in no owned collection, so attribute it to
      # us explicitly. Re-derived locally on each context (mint *and* adopt), so
      # `destroy_owned(self.id)` on a reload tears `Shared` — and the edit tables
      # it owns — down everywhere, no synced ownership state required.
      Ed.thread_ctx.set_owner(self.shared, self.id)

proc init_thing*[T: Thing](self: T) =
  ## What every thing needs once `Ed.init` has created its fields.
  self.lifetime = new_lifetime()
  self.init_shared
  self.global_flags += VISIBLE
  self.global_flags += DIRTY

proc sync_ready*(self: Thing): bool =
  ## Ready to join the scene: the core containers hold real data. Locally
  ## created things always are; on a narrow (non-deep) partial replica they
  ## arrive as placeholders and fill once the deep fetch lands. SYNC_LOCAL
  ## fields never fill on replicas, so only scene-critical synced fields are
  ## checked.
  result = self.global_flags.loaded and self.transform_value.loaded and
    self.shared_value.loaded
  # A parented thing inherits `shared` from its parent (init_shared copies it).
  # On a replica the parent can join after us; joining now would copy a nil
  # `shared` and crash in init_voxels_if_needed. Wait for the parent to resolve
  # its own `shared` first. Parent chains bottom out at a root that mints or
  # adopts, so this converges within a few drain passes.
  if result and ?self.parent:
    result = ?self.parent.shared

proc pivot_local*(self: Thing): Vector3 =
  ## The thing's anchor pivot in parent-local coords (or world coords if
  ## the thing is GLOBAL). Defaults to `transform.origin` when no anchor
  ## has been set, since the anchor's identity Transform has origin = 0.
  self.transform.origin + self.transform.basis.xform(self.anchor.origin)

proc pivot_basis*(self: Thing): Basis =
  ## The basis the thing is "rotated to" from the user's perspective —
  ## i.e. the basis at the anchor pivot. Composes the stored transform
  ## basis with the anchor's basis offset.
  self.transform.basis * self.anchor.basis

proc set_pivot_local*(self: Thing, pivot_in_parent_local: Vector3) =
  ## Reposition the thing so its anchor pivot lands at the given
  ## parent-local coord. Leaves rotation/scale alone.
  self.transform_value.origin =
    pivot_in_parent_local - self.transform.basis.xform(self.anchor.origin)

proc set_pivot_basis*(self: Thing, new_pivot_basis: Basis) =
  ## Re-orient the thing so the anchor pivot adopts the given basis,
  ## keeping the pivot's parent-local position fixed.
  let pivot = self.pivot_local
  let new_basis = new_pivot_basis * self.anchor.basis.inverse
  var t = Transform.init
  t.basis = new_basis
  t.origin = pivot - new_basis.xform(self.anchor.origin)
  self.transform = t

proc position*(self: Thing): Vector3 =
  if GLOBAL in self.global_flags:
    self.pivot_local
  else:
    self.pivot_local.global_from(self.parent)

proc rotation*(self: Thing): float =
  ## Yaw in degrees. Players track yaw directly; everyone else derives it
  ## from the anchor-pivot basis.
  if self of Player:
    result = Player(self).rotation
  else:
    let b = self.pivot_basis.orthonormalized
    # Yaw around Y. Compute from basis columns directly:
    #   basis * (1, 0, 0) = (cos y, 0, -sin y)
    # so y = atan2(-basis[2][0], basis[0][0]). `basis.get_euler()` uses
    # arcsin and aliases ±180° yaw back to 0° (gimbal coincidence at
    # zero pitch); atan2 covers the full range.
    var degrees = rad_to_deg(arctan2(-b.elements[2].x, b.elements[0].x))
    # Normalize to (-180, 180]. atan2 of (-0.0, -1) returns -π so a
    # 180° rotation comes back as -180 without this clamp.
    while degrees > 180.0:
      degrees -= 360.0
    while degrees <= -180.0:
      degrees += 360.0
    result = degrees

proc move_to*(self: Thing, pos: Vector3, yaw_deg = 0.0) =
  ## Set the thing's position and yaw (no pitch).
  self.transform = Transform.init(pos, yaw_deg)
  if self of Player:
    Player(self).rotation = yaw_deg

proc `position=`*(self: Thing, pos: Vector3) =
  ## Move the thing to `pos`, keeping its orientation. Pairs with `position`.
  self.transform_value.origin = pos

proc `rotation=`*(self: Thing, degrees: float) =
  ## Set the thing's yaw in degrees, keeping its position. Pairs with `rotation`.
  self.transform_value.basis = yaw_basis(degrees)
  if self of Player:
    Player(self).rotation = degrees

proc look_at*(self: Thing, target: Vector3) =
  ## Aim the thing at `target` from its current position — yaw plus
  ## up/down pitch, like godot's `Spatial.look_at`. Builds the look basis
  ## directly (forward / right / up) so off-axis angles don't roll the
  ## horizon.
  let
    pos = self.transform.origin
    dir = target - pos
    horiz = sqrt(dir.x * dir.x + dir.z * dir.z)
    yaw = arctan2(float(dir.x), -float(dir.z))
    pitch = -arctan2(float(dir.y), float(horiz))
    cy = cos(yaw)
    sy = sin(yaw)
    cp = cos(pitch)
    sp = sin(pitch)
    forward = vec3(float32(sy * cp), float32(-sp), float32(-cy * cp))
    right = vec3(float32(cy), 0'f32, float32(sy))
    up = right.cross(forward)
  var t = Transform()
  t.basis = init_basis(
    vec3(right.x, up.x, -forward.x),
    vec3(right.y, up.y, -forward.y),
    vec3(right.z, up.z, -forward.z),
  )
  t.origin = pos
  self.transform = t
  if self of Player:
    Player(self).rotation = rad_to_deg(yaw)

proc frame*(
    target: Vector3, distance, height, angle: float
): tuple[pos: Vector3, yaw_deg: float] =
  ## A camera pose that frames `target` from `distance` away, `height`
  ## above, swung `angle` degrees around it (0 = south). Returns where to
  ## stand and the yaw to face; `look_at(target)` from there supplies the
  ## downward pitch.
  let
    angle_rad = deg_to_rad(angle)
    pos = vec3(
      target.x + distance * sin(angle_rad),
      target.y + height,
      target.z + distance * cos(angle_rad),
    )
    dir = target - pos
  (pos, rad_to_deg(arctan2(float(dir.x), -float(dir.z))))

proc step_toward*(
    self: Thing, pos: Vector3, yaw: float, max_dist, max_degrees: float
): bool =
  ## Advance one bounded step toward a goal pose — at most `max_dist`
  ## things and `max_degrees` of yaw, taking the short way around. True on
  ## the step that arrives, so a caller can step once per frame until done.
  let
    origin = self.transform.origin
    dist = origin.distance_to(pos)
    arrived = dist <= max_dist
    step = if arrived: pos else: origin + (pos - origin) * (max_dist / dist)
  var turn = yaw - self.rotation
  turn -= round(turn / 360.0) * 360.0
  self.move_to(step, self.rotation + clamp(turn, -max_degrees, max_degrees))
  arrived and abs(turn) <= max_degrees

template get_or_init*[T](
    things: Ed[seq[Thing]], _: typedesc[T], thing_id: string, init: untyped
): T =
  ## The thing with `thing_id` in `things`, or `init` evaluated and added —
  ## Ruby's `||=` for a thing collection.
  block:
    var found: T
    for u in things:
      if u.id == thing_id and u of T:
        found = T(u)
        break
    if found.is_nil:
      found = init
      things.add found
    found

proc query*(self: Thing, q: ThingQuery): Ed[ThingQuery] =
  ## File a cross-context query against this thing and return the slot its
  ## answer arrives in — watch for `state == DONE`. Whichever context owns
  ## the thing's behavior answers (today: the server, for ephemeral bots).
  var pending = q
  pending.state = PENDING
  self.query = pending
  self.query_value

proc query*(
    self: Thing,
    kind: ThingQueryKind,
    code = "",
    top_level = false,
    thing_id = "",
): Ed[ThingQuery] =
  self.query ThingQuery(
    kind: kind, code: code, top_level: top_level, thing_id: thing_id
  )

proc find_root*(self: Thing, all_clones = false): Thing =
  result = self
  var parent = self.parent

  while parent != nil:
    result = parent

    if (all_clones and not ?parent.clone_of) or
        (not all_clones and GLOBAL in parent.global_flags):
      parent = nil
    else:
      parent = parent.parent

proc walk_tree*(things: seq[Thing], callback: proc(thing: Thing) {.gcsafe.}) =
  for thing in things:
    walk_tree(thing.things.value, callback)
    callback(thing)

proc walk_tree*(root: Thing, callback: proc(thing: Thing) {.gcsafe.}) =
  walk_tree(@[root], callback)

proc data_dir*(self: Thing): string =
  ## Always top-level: a thing's on-disk data lives at `config.data_dir/<id>/`
  ## regardless of in-memory nesting (adopt, instances). Reparenting a thing
  ## never moves its files, and the file watcher finds every thing at a stable,
  ## flat path — so an adopted (nested) thing isn't mistaken for a deleted one.
  state.config.data_dir / self.id

proc data_file*(self: Thing): string =
  self.data_dir / self.id & ".json"

method main_thread_joined*(self: Thing) {.base, gcsafe.} =
  discard

method worker_thread_joined*(self: Thing, worker: Worker) {.base, gcsafe.} =
  discard

method batch_changes*(self: Thing): bool {.base, gcsafe.} =
  discard

method apply_changes*(self: Thing) {.base, gcsafe.} =
  discard

method on_begin_move*(
    self: Thing, direction: Vector3, steps: float, move_mode: int
): Callback {.base, gcsafe.} =
  fail "override me"

method on_begin_turn*(
    self: Thing, direction: Vector3, degrees: float, lean: bool, move_mode: int
): Callback {.base, gcsafe.} =
  fail "override me"

proc code_source*(self: Thing): Thing =
  ## The thing whose code decides where this one runs: itself, or for a copy
  ## made with `.new` (which has no code of its own), the thing that made it.
  ## Uses `parent`, not `clone_of`, which only the worker knows.
  result = self
  while result.code.owner == "" and ?result.parent:
    result = result.parent

method clone*(self: Thing, clone_to: Thing, id: string): Thing {.base, gcsafe.} =
  fail "override me"

method code_template*(self: Thing, imports: string): string {.base, gcsafe.} =
  read_file self.script_ctx.script

method reset*(self: Thing) {.base, gcsafe.} =
  discard

method collect_garbage*(self: Thing) {.base, gcsafe.} =
  # Edit garbage collection now happens via the packed format
  # The edit_snapshots are re-encoded when changes are made
  discard

method ensure_visible*(self: Thing) {.base, gcsafe.} =
  discard

method on_collision*(
    self: Model, partner: Model, normal: Vector3
) {.base, gcsafe.} =
  discard

method off_collision*(self: Model, partner: Model) {.base, gcsafe.} =
  discard

proc reparent_to_root*(self: Thing) =
  ## Move `self` out of its current parent's `things` into the top-level
  ## `state.things`, re-rooting its node and restoring its world transform — the
  ## reverse of `adopt`. Also used to evacuate a non-owned child when its parent
  ## is destroyed. `TRANSFERRING` marks the collection move (see its doc); it's
  ## cleared on the next tick.
  let parent = self.parent
  if parent.is_nil:
    return
  self.global_flags += TRANSFERRING
  state.things.add self
  parent.things -= self
  self.parent = nil
  self.global_flags += GLOBAL
  # Local -> world through the parent chain's full transforms: an origin-only
  # sum would restore the position the thing had before the parent ever rotated.
  self.transform_value.origin = self.transform.origin.world_from(parent)
  after_boop:
    self.global_flags -= TRANSFERRING

proc check_fields_owned[T: Thing](self: T) =
  # Dev safety net: every direct Ed container should have been attributed to us
  # (via `id.own:` at construction). One that wasn't is a forgotten own-scope —
  # it'd leak silently, so surface it loudly.
  for field in self[].fields:
    when field is Ed:
      # Skip unloaded placeholders: on a narrow replica the closure may not
      # have arrived, and ownership stamps ride with it.
      if ?field and field.loaded:
        let fid = field.id
        if fid notin Ed.thread_ctx.owned_by.getOrDefault(self.id):
          const field_type = $typeof(field)
          error "unowned Ed field at destroy (missing id.own:/own:?)",
            thing = self.id, field_id = fid, field_type

proc destroy_impl*(self: Thing) =
  if self.destroyed:
    return

  when not defined(release):
    if self of Build: Build(self).check_fields_owned
    elif self of Bot: Bot(self).check_fields_owned
    elif self of Sign: Sign(self).check_fields_owned
    else: self.check_fields_owned

  # An external client (the MCP server, a test) has no game state; it destroys
  # its copies when the destroy arrives from Enu.
  if not state.is_nil:
    if state.player.coding == self:
      state.player.coding = nil

    if self of Sign and state.player.open_sign_value.valid and
        state.player.open_sign == Sign(self):
      state.player.open_sign = nil

  # Unlink (syncs REMOVED). The context that destroys a thing is the one that
  # removes it; every other context tears its copy down when the destroy
  # arrives (`on_destroy`), and a removal on its own is only a move.
  if ?self.parent:
    self.parent.things -= self
  elif not state.is_nil and self in state.things:
    state.things -= self

  # Everything else is ownership: the EdRef teardown finishes our lifetime
  # (callbacks) and destroys all we own — our containers, the child things (the
  # OWNS_MEMBERS `things` collection cascades through their destroy), and, on
  # the root, the shared voxel-edit tables (created in our `id.own:` scope).
  proc_call EdRef(self).destroy()

method destroy*(self: Thing) {.gcsafe.} =
  # Override of ed's EdRef base: enu's cleanup, then ed's teardown. Here rather
  # than on each kind of thing so a process that doesn't link the kinds' own
  # code (the MCP server, a test client) still tears down what it receives.
  self.destroy_impl

proc destroy_all*(things: Ed[seq[Thing]]) =
  for thing in things.value:
    thing.destroy

proc clear_all*(things: Ed[seq[Thing]]) =
  for thing in things.value:
    # EPHEMERAL things (the human's Player + client-owned bots like MCP)
    # survive level reloads. Their lifecycle belongs to the owning
    # remote context, not the loaded level.
    if EPHEMERAL notin thing.global_flags:
      thing.destroy
