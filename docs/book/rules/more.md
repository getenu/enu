# More about Rules

### `as`

Sometimes you want to run the same command in different situations, and switch
to or from it by a different name. You could make a new command that calls the
first one, but you can also use `as` to give a command a different name.

```nim
# explore command and health var not shown.
- flee(distance = 100):
  turn -player
  forward distance

rules

-> explore

if player.near and health > 2:
  explore -> flee

elif player.near and health <= 2:
  explore -> flee(200) as fly_you_fool now

if player.far(25):
  flee -> explore

if player.far(150):
  fly_you_fool -> explore
```

### Switching from several commands

Often a switch goes from one command to another. Sometimes you want to switch
from several.

- `any -> some_command` - switch from any command to the target command. This
  switches (and runs any switch block) even if we're already running the target
  command. Without `now`, it still waits until the current command finishes.

- `others -> some_command` - Same as `any`, but leaves out the target command.

- `(command1, command2)` - Switch from several commands by listing them in
  brackets.

- `(any, -command2, -command3)` - Switch from any command except `command2` and
  `command3`.

### Asking which command is running

In rules, a command's name on its own asks whether it's the one running:

```nim
if not win_game and player.hit:
  say "Not yet! Find the gem first."
```

It also stands in for an exclusion list: `if not win_game: others -> hide`
switches to `hide` from anything but `win_game`, like
`(others, -win_game) -> hide`.

### When do rules run?

Rules are checked over and over: every frame while a command is running, again
when it finishes, and right away when something happens, like a player bumping
into the thing or clicking one of its signs.

Each time, they're checked from the top. The first switch that matches wins, and
the rest of the rules still run, but their switches are ignored until next
time.

When a command has rules of its own, the main rules are checked first, then
the command's.
