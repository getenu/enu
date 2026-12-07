lock = true
turn 180
up 1

# Lights Out: clicking a light flips it and its neighbours. Turn them all off
# to win. The game is a page, shown on the sign and in the side panel: click
# a light to play here, or anywhere else on the sign to open it in the panel.
# It's one page in two places, so they always agree. `raw` adds plain HTML.
const SIZE = 4

let board = say("Loading...", width = 3.5, height = 5)

var
  lights: array[SIZE, array[SIZE, bool]]
  moves = 0

proc flip(x, y: int) =
  for (dx, dy) in [(0, 0), (1, 0), (-1, 0), (0, 1), (0, -1)]:
    let (nx, ny) = (x + dx, y + dy)
    if nx >= 0 and nx < SIZE and ny >= 0 and ny < SIZE:
      lights[ny][nx] = not lights[ny][nx]

proc lit(): int =
  for row in lights:
    for light in row:
      if light:
        inc result

proc shuffle() =
  # Flipping from all-off means there's always a way back.
  while lit() == 0:
    12.times:
      flip(0 .. SIZE - 1, 0 .. SIZE - 1)
  moves = 0

shuffle()

rules

let game = page:
  style """
    h1 { margin: 0.2em 0; }
    .grid {
      display: grid;
      grid-template-columns: repeat(4, 1fr);
      gap: 0.4em;
      margin: 0.6em 0;
    }
    .light { height: 2.4em; border-radius: 0.5em; cursor: pointer; }
    .on { background: #ffd84a; }
    .off { background: #2b2440; }
    .on:hover { background: #fff3a8; }
    .off:hover { background: #4a3f6b; }
    button {
      box-sizing: border-box;
      width: 100%;
      padding: 0.4em;
      border: none;
      border-radius: 0.4em;
      background: #ffd84a;
      font-size: 1em;
      cursor: pointer;
    }
  """
  h1 "Lights Out"
  pane(class = "grid"):
    for y in 0 ..< SIZE:
      for x in 0 ..< SIZE:
        pane(class = if lights[y][x]: "light on" else: "light off"):
          on click:
            flip(x, y)
            inc moves
  if lit() == 0:
    raw "<p><b>All dark</b> in " & $moves & " moves. Flicker is thrilled.</p>"
    button "Again":
      on click:
        shuffle()
  else:
    p $lit() & " on, " & $moves & " moves so far."

board.page = game
board.more = game
