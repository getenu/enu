# Run by `nim test_multiplayer` on the host, with a second Enu connected. The
# second Enu (ENU_TEST_PAGE_CLICKS) clicks this sign's page, then opens it in
# its side panel and clicks there. Both clicks have to come back here.
import testing

let board = say("Waiting", width = 4.0, height = 2.0)

suite "Pages from another machine":
  test "clicks on a sign and in the side panel reach the page":
    var clicks = 0
    var passes = 0
    loop:
      inc passes
      let p = page:
        button(id = "go", style = "width: 100%; height: 2000px"):
          text "Clicks: " & $clicks
          on click:
            inc clicks
      board.page = p
      board.more = p
      # The second Enu takes a while to start and join.
      if clicks >= 2 or passes >= 360:
        break
    check clicks == 2

test_summary()
