lock = true
turn 180
up 1

# A sign's message is Markdown. `more` is more Markdown, shown in the side
# panel when the sign is clicked.
let text =
  """
  # Markdown

  Plain text with **bold**, *italics*, `code` and [links](https://getenu.com).

  - Lists
  - with
  - bullets

  Click for more.
  """

let more =
  """
  # More Markdown

  This is the sign's `more` text. It's still Markdown, and it gets the whole
  panel to itself, so it can be as long as it likes.

  ## Headings, quotes and rules

  > A quote, from a bot who swears they said it first.

  ---

  ## Numbered lists

  1. Write some Markdown
  2. Put it on a sign
  3. Feel clever

  ## Tables

  | Bot     | Job              | Good at it? |
  | ------- | ---------------- | ----------- |
  | Flicker | Lights           | Mostly      |
  | Walker  | Walking          | Very        |
  | Inky    | Being a squid    | Unclear     |

  ## Code

  ```nim
  say "# Hello!", "This part shows up in the panel."
  ```

  ## Links

  Links can go to the web, like the [Enu docs](https://getenu.com/docs), or
  run code, like [this one](<nim://echo "Hello from a link!">), which writes
  to the console.
  """

say text, more, width = 3, height = 4
