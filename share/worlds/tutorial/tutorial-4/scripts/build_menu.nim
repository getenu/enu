lock = true
turn 180
up 1

let blurb =
  """
  Signs in Enu are little web pages. Some here are written in Markdown, some
  in HTML, and some are built by a script that redraws them as things change.
  Click a sign to open it in the side panel, and open a sign's code to see how
  it's made.
  """

let text =
  \"""
  # Pages

  Signs are little web pages. Click one to open it.

  - Load Enu Welcome
  - Load Examples
  - Reset Pages
  """

let more =
  \"""
  # Menu

  {blurb}

  - [Load Enu Welcome](<nim://load_level("welcome")>) - Load the Enu Welcome level.

  - [Load Examples](<nim://load_level("tutorial-2")>) - Load the 0.2 examples.

  - [Reset Pages](<nim://reset_level()>) - Reset and reload this level. Be
    careful, all of your changes will be lost.
  """

say text, more, height = 3.5, width = 3
