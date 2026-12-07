# Rules

Rules are how you control the behavior of things. Write a few commands, then a
`rules` line, then the rules that decide which command the thing is doing:

```nim
- boogie:
  position = position.fuzzed(0.5)

- shake:
  left 1
  right 1

- rest:
  sleep 5

rules

-> shake

if player.near:
  shake -> boogie

elif player.far(50):
  (rest, boogie) -> shake

elif player.far(200):
  (boogie, shake) -> rest
```

Everything above `rules` runs once, top to bottom, like any script.
Everything after it is checked over and over, for as long as the thing exists.
