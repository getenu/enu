import testing

sleep 1.0 # let the other units load

suite "Rotated builds":
  test "the turtle's world position turns with the build":
    me.rotation = 90
    drawing = false
    forward 3
    let turtle = me.draw_position
    check abs(turtle.distance_to(me.position) - 3.0) < 0.01
    # Where it would be if the build weren't turned.
    check turtle.distance_to(me.position + vec3(0, 0, -3)) > 1.0

  test "a bot made at the turtle of a turned build appears there":
    let walker = quick_walker.new
    check walker.position.distance_to(me.draw_position) < 0.01

  test "moving the turtle to a world position puts it there":
    let target = me.position + vec3(2, 0, 0)
    me.draw_position = target
    check me.draw_position.distance_to(target) < 0.01

test_summary()
