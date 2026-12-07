lock = true

turn 180
let blurb =
  """
  Here are some things you can build with Enu. Play with their code, or build
  something new from scratch.
  """

let text =
  \"""
  # Examples

  {blurb}

  - Load Enu Welcome
  - Load Tutorial
  - Load Pages Examples
  - Clear Changes and Reset Examples
  """

let more =
  \"""
  # Menu

  {blurb}

  - [Load Enu Welcome](<nim://load_level("welcome")>) - Load the Enu Welcome level.

  - [Load Tutorial](<nim://load_level("tutorial-1")>) - Leave this level and
    load the Enu tutorial.

  - [Load Pages Examples](<nim://load_level("tutorial-4")>) - Signs and
    panels made from Markdown, HTML and scripts, and a little game.

  - [Clear Changes and Reset Examples](<nim://reset_level()>) - Reset and reload
    this level. Be careful, all of your changes will be lost.

  - [Load Inky: Isolation](<nim://load_level("tutorial-3")>) - Load
    `Inky: Isolation`, a simple game made with Enu.
  """

say text, more, height = 4, width = 3
