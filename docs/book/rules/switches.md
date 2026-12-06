# Switches

## `->` Switch

Switches from one command to another, after the first command has finished
running.

```nim
draw_box -> draw_stairs
```

## `-> ... now` Switch now

Switches from one command to another right away. It interrupts the running
command.

```nim
if player.near:
  sleep -> offer_quest now
```

## Starting and stopping

A switch with nothing on the left says where the rules start, and switching to
`done` stops them.

```nim
-> wander
if tired:
  wander -> done
```

## A block that runs as it switches

Put a block after a switch to run it once, at the moment of the switch.

```nim
if player.near:
  wander -> chase now:
    say "Hello!"
```
