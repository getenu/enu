lock = true
turn 180
up 1

# A page built by a script. Everything after `rules` runs again and again, and
# `page:` describes the whole page each time. Enu works out what changed.
# `md` adds Markdown to a page, and `on click:` runs when its element is
# clicked. The page is on the sign and, with `more`, in the side panel too.
let shop = say("Loading...", width = 3, height = 4.5)

rules

let store = page:
  style """
    button {
      box-sizing: border-box;
      width: 100%;
      padding: 0.4em;
      border: none;
      border-radius: 0.4em;
      background: #5b4b8a;
      color: white;
      font-size: 1em;
      cursor: pointer;
    }
    button:hover { background: #7a67b5; }
  """
  md "# Bot Shop\nEvery bot is **free**, and none of them can be returned."
  button "Make a bot":
    on click:
      # On the ground in front of the shop: the turtle is up by the sign.
      Walker.new(position = me.position + vec3(0, 0, 2))
  if Walker.all.len == 0:
    p "No bots yet."
  else:
    p $Walker.all.len & " bots sold. Here's how far each one has wandered off:"
    ul:
      var n = 0
      for bot in Walker.all:
        inc n
        let away = bot.position.distance_to(player.position)
        li "Walker " & $n & ": " & $int(away) & "m"

shop.page = store
shop.more = store
