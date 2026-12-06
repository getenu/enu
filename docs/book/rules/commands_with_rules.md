# Commands with Rules

Sometimes you want a command with rules of its own. Imagine we have a thing
that does two complicated commands, `find_treasure` and `fight_monster`.
`find_treasure` might need to `navigate` an area, `locate` items of interest,
`interact` with them, then return to `home_base` to drop them off.
`fight_monster` could need commands like `evade`, `attack`, `hide`, and
`flee`.

Putting all of this in one set of rules would give us a lot of commands, many
of which have nothing to do with each other, and the switches could get very
complicated. Making them completely separate isn't ideal either: there's
probably some shared behavior (die if our health gets too low, respawn if we
get stuck), and we need to switch between the two.

A good way to manage this is to give `find_treasure` and `fight_monster` rules
of their own. A command whose block has rules in it (switches, `on` or `off`)
is a set of rules itself. We can switch to it like any other command, and once
we do, its rules run. The main rules keep running alongside, so they can switch
away from it with `now` when something comes up, without either needing to know
about the other.

```nim
- find_treasure:
  # Our treasure rules go here. These don't stop.
  -> look_for_chest
  if treasure_found:
    # We found it. Start looking again. This switches
    # from any command apart from `look_for_chest`.
    others -> look_for_chest now

- fight_monster:
  # Fight rules here. These stop when the monster dies.
  -> attack
  if monster.dead:
    any -> done now

rules

# We want our thing to find treasure forever.
# `find_treasure` never switches to `done`.
-> find_treasure
if monster.near:
  # find_treasure doesn't need to know anything about
  # monsters. We can switch away from it with `now` if we
  # meet one.
  find_treasure -> fight_monster now

# fight_monster does stop (when the monster dies), so we
# can wait for it to finish, then go back to finding
# treasure.
fight_monster -> find_treasure

if health == 0:
  # If our health drops to 0, it doesn't matter what else
  # we're doing. Die right away, from any command except
  # die.
  (any, -die) -> die now

  # this would also work:
  # others -> die now

if stuck:
  # Respawn if we're stuck, but only from our two
  # commands with rules. We don't want to respawn if we're
  # already respawning, or we're dead. `respawn` isn't
  # shown.
  (find_treasure, fight_monster) -> respawn now

# We're done respawning. Treasure time!
respawn -> find_treasure
```

Commands with rules can switch to other commands with rules, and any of the
rules above can switch away with `now`. There's no limit to how deep they go.
