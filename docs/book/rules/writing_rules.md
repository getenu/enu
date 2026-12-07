# Rules

Rules can help manage the logic for your things. They let you run complicated
lists of commands and switch between them easily when situations change.

You can create your [own commands](commands.html), or you can use any of the
built-in Enu [commands](../coding/commands.html) like `forward`, `back`,
`turn`, `sleep`, etc.

A thing's rules always have one command they're running, which they run again
and again until you switch to another. The first thing the rules do is say
where to start, with an arrow and nothing on its left:

```nim
rules

-> forward
# I'll go forward forever!
```

A switch (`->`) switches from the command on its left to the command on its
right, if the command on the left has just finished. If no switch matches, the
command runs again.

We can control which switches happen by putting them in `if` statements. An
`if` applies the whole time its condition is true:

```nim
rules

-> forward
if player.far:
  forward -> back
if player.near:
  back -> forward
```

In the above example the rules start with `forward`, and keep going forward
until one of the conditions is met. If the player is far away (more than 100m)
and the command is `forward`, it switches to `back`. If the player is near (5m)
and the command is `back`, it switches to `forward`. If the player is near and
the command is `forward`, nothing changes: `if player.near` is true, but
`back -> forward` is ignored, since the current command isn't `back`.

To stop, switch to `done`:

```nim
rules

# Some commands can take parameters.
-> forward(10)
forward -> done
# I'll run `forward(10)` a single time, then stop.
```

## `on` and `off`

`if` applies for as long as something is true. `on` runs once, the moment it
becomes true, and `off` runs once, the moment it stops:

```nim
var visits = 0

rules

on player.hit:
  visits += 1
  say "Welcome, visitor number " & $visits
off:
  say "Come back soon!"
```

With `as`, `on` runs once for each thing that arrives, and `off` once for each
one that leaves:

```nim
rules

on Player.hit as p:
  p.bounce 2
```

## Switching now

Let's look at something more complicated, with `now` and switch blocks.

```nim
- wander:
  speed = 1
  forward 5..10
  turn -45..45

- charge:
  speed = 5
  turn player
  forward 1

- flee:
  speed = 3
  turn -player
  forward 1

- attack:
  player.bounce 5
  turn 360

var health = 3

rules

-> wander
if 1 in 50:
  # When each `wander` finishes there's a 1 in 50 (2%)
  # chance of our thing getting a sudden burst of energy
  # and switching to `charge`. Otherwise we keep
  # wandering.
  wander -> charge

if health == 0:
  # We died. Stop. We want this to happen right away,
  # not after the command finishes, so we add `now`. The
  # special `any` means it happens whatever the command.
  any -> done now

on player.hit:
  # If the player touches us while we're wandering, we
  # flee. We want it to happen the instant the player
  # touches us, not when our current `wander` is done, so
  # we add `now`.
  wander -> flee now:
    # This is a switch block. If the command switches
    # here, the switch block also runs once.
    health -= 1

  # If the player touches us while we're charging, we
  # attack right away.
  charge -> attack now

if player.far:
  # If the player is far and we're fleeing, go back to
  # wandering.
  flee -> wander

# Switch to wander when our attack is done. We always
# want this to happen, so it isn't in an `if`. It only
# does anything if the current command is `attack`, and
# only once the attack is done.
attack -> wander
```

## The first switch wins

The rules are checked from top to bottom. If more than one switch could
happen, the first one wins, and the others are ignored until next time. So put
the most important rules first. Everything else in the rules still runs.

`continue` skips the rest of the rules, until next time:

```nim
rules

-> sleep
if not ?player:
  any -> sleep now
  # The rules below need a player.
  continue
if player.near:
  sleep -> wave
```

<details class="note">
<summary>Under the hood</summary>

Rules are a state machine, and commands are its states. Enu runs on the
[Nim](https://nim-lang.org) language, and any Nim proc can be a state. If the
proc has a return value it will be discarded.

</details>
