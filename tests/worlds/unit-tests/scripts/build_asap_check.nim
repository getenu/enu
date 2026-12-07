import testing, builds_private

sleep 1.0 # let the other units load

suite "Scripts finishing":
  test "a script that quits while loading leaves ASAP":
    check not Build(find_by_id("build_quit_at_load")).asap_mode

  test "a script that only draws is shown once it finishes":
    let build = Build(find_by_id("build_draws_only"))
    check not build.asap_mode
    check not build.initializing

  test "an instance that finishes at once leaves ASAP":
    let box = quick_box.new(position = vec3(60, 0, -60))
    sleep 0.5
    check not box.asap_mode

  test "a bot instance walks at the usual speed":
    let walker = quick_walker.new(position = vec3(64, 0, -60))
    check walker.speed == 1.0

  test "a bot instance starts at the turtle":
    drawing = false
    forward 3
    right 2
    let turtle = me.draw_position
    let walker = quick_walker.new
    check walker.position.distance_to(turtle) < 0.01

  test "a bot instance moves smoothly, not in jumps":
    let walker = strider.new(position = vec3(68, 0, -60))
    sleep 0.5
    let start = walker.position
    sleep 0.5
    check walker.position.distance_to(start) > 0.5

  test "a bot instance made a block up settles on the ground":
    # Further up, a bot waits in the air until it has stood on something.
    let walker = quick_walker.new(position = vec3(72, 1, -60))
    sleep 3.0
    check walker.position.y < 0.5

  test "a prototype's all is the copies made of it":
    let before = quick_walker.all.len
    discard quick_walker.new(position = vec3(76, 0, -60))
    check quick_walker.all.len == before + 1
    for walker in quick_walker.all:
      check walker != quick_walker

test_summary()
