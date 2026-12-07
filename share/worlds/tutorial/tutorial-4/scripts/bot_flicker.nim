turn 180

# Flicker looks after the lights. It's not sure which way round they go.
let lines = [
  "I'm Flicker! I'm in charge of the lights. Please turn them all off. Or on. Off!",
  "Each light is connected to its neighbours. I did that. On purpose, probably.",
  "Saving power is very important. That's why I left them all on.",
  "If you get them all off, I get a gold star. I've never seen a gold star.",
  "The yellow ones are on. I checked twice and got two different answers.",
]

forever:
  say random(lines)
  sleep 8
