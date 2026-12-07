import std/[strformat, strutils, strscans, os, json, sequtils]

const
  (target, lib_ext, exe_ext) =
    case host_os
    of "windows":
      ("windows", ".dll", ".exe")
    of "macosx":
      if get_env("TARGET") == "ios":
        ("iOS", ".a", "")
      else:
        ("osx", ".dylib", "")
    else:
      ("x11", ".so", "")
  arch_file = ".build_arch"

let machine_arch = gorge("uname -m").strip

proc parse_arch_arg(): string =
  for arg in command_line_params():
    if arg in ["amd64", "x86_64", "x64", "64", "arm64", "aarch64"]:
      return arg
  ""

proc get_persisted_arch(): string =
  if file_exists(arch_file):
    read_file(arch_file).strip
  else:
    ""

proc save_arch(arch: string) =
  write_file(arch_file, arch)

proc determine_cpu(): string =
  # Only apply arch logic on Linux
  if host_os != "linux":
    return if host_cpu == "arm64": "arm64" else: "64"

  let arg_arch = parse_arch_arg()
  if arg_arch != "":
    # Normalize arch names
    if arg_arch in ["amd64", "x86_64", "x64", "64"]:
      return "64"
    elif arg_arch in ["arm64", "aarch64"]:
      return "arm64"
    else:
      return arg_arch

  let persisted = get_persisted_arch()
  if persisted != "":
    return persisted

  # Default to native arch
  if machine_arch == "aarch64": "arm64" else: "64"

let
  cpu = determine_cpu()
  cross_compile =
    host_os == "linux" and machine_arch == "aarch64" and cpu == "64"
  cross_compile_opts =
    if cross_compile:
      "CC=x86_64-linux-gnu-gcc CXX=x86_64-linux-gnu-g++ module_webm_enabled=no "
    else:
      ""

# Set PKG_CONFIG_PATH for cross-compilation
if cross_compile:
  put_env("PKG_CONFIG_PATH", "/usr/lib/x86_64-linux-gnu/pkgconfig")

let
  generated_dir = "generated/godotapi"
  api_json = "api.json"
  generator = "tools/build_helpers"
  godot_build_url =
    "https://docs.godotengine.org/en/stable/development/compiling/index.html"
  gcc_dlls = ["libgcc_s_seh-1.dll", "libwinpthread-1.dll"]
  nim_dlls = ["pcre64.dll"]
  godot_opts = "target=debug"

let git_version = static_exec("git describe --tags HEAD").strip

proc godot_bin(target = target): string =
  result = this_dir() & &"/vendor/godot/bin/godot.{target}.tools.{cpu}{exe_ext}"
  if target == "server":
    result = result.replace("godot.server", "godot_server.x11")

proc capture(cmd: string): tuple[output: string, exitCode: int] =
  ## `gorge_ex` at task run time. Nim 2.4 runs a `gorge_ex` whose argument is a
  ## constant while this file compiles, so every `nim` invocation here would
  ## run it, whether or not its task was requested.
  gorge_ex(cmd)

var generator_path = ""
proc gen(): string =
  if generator_path == "":
    exec &"nim c -d:ssl {generator}"
    generator_path = find_exe generator
  generator_path

proc p(msg: varargs[string, `$`]) =
  let msg = msg.join
  let underline = "=".repeat(msg.len)
  echo ""
  if host_os == "windows":
    echo msg
    echo underline
  else:
    echo "\e[1;34m" & msg
    echo underline & "\e[00m"
  echo ""

proc build_godot(target = target, cpu = cpu, opts = godot_opts, force = false) =
  p "Building Godot..."
  if force or not file_exists("vendor/godot/.git"):
    exec "git submodule update --init"
  let
    scons = find_exe "scons"
    cores = gorge(gen() & " core_count")
  if scons == "":
    quit &"*** scons not found on path, and is required to build Godot. See {godot_build_url} ***"
  with_dir "vendor/godot":
    exec &"{scons} custom_modules=../modules platform={target} arch={cpu} {cross_compile_opts}{opts} -j{cores}"

proc build_mcp(opts = "", output = "bin/enu" & exe_ext) =
  # The MCP/CLI server (`enu mcp`) — a standalone `--define:no_godot` binary,
  # separate from the Godot-hosted game lib. `.mcp.json` points Claude at it.
  p "Building MCP server..."
  exec &"nim c -d:release {opts} -o:{output} bin/enu.nim"

task build_mcp, "Build the MCP/CLI server (bin/enu)":
  build_mcp()

task ios_prereqs, "Build godot for ios":
  with_dir "vendor/pcre":
    exec "./configure  --host=arm-apple-darwin10 --target=arm-apple-darwin10"
    exec "make"

  build_godot(target = "iphone", cpu = "arm64")

task ios, "Build ios":
  exec &"{gen()} write_export_presets --enu_version {git_version}"
  exec &"{godot_bin()} --path app --export-pack \"ios\" " & "ios"

const pages_dir = "rust/pages"

proc rust_triple(cpu = cpu): string =
  ## The Rust target for an Enu build. Must match `ew_triple` in
  ## src/pages/renderer.nim.
  result = if cpu == "arm64": "aarch64" else: "x86_64"
  result.add:
    case host_os
    of "macosx": "-apple-darwin"
    of "windows": "-pc-windows-gnu" # Enu builds with MinGW, not MSVC
    else: "-unknown-linux-gnu"

proc build_pages(triple = rust_triple()) =
  ## Builds the web page renderer (Blitz, in Rust) for `triple`, and saves
  ## the system libraries it links against for src/pages/renderer.nim to pass on.
  if find_exe("cargo") == "":
    quit "Enu's signs and pages need Rust. Install it from https://rustup.rs " &
      "and run this again."
  if find_exe("rustup") != "":
    exec &"rustup target add {triple}"
  let
    manifest = &"--manifest-path {pages_dir}/Cargo.toml"
    libs_file = &"{pages_dir}/target/{triple}/release/native_libs.txt"
  when host_os == "macosx":
    put_env "MACOSX_DEPLOYMENT_TARGET", "11.0"
  if cross_compile:
    put_env "CARGO_TARGET_X86_64_UNKNOWN_LINUX_GNU_LINKER", "x86_64-linux-gnu-gcc"
  p &"Building the web page renderer for {triple}..."
  let (output, exit_code) = capture(
    &"cargo rustc {manifest} --release --lib --target {triple} -- " &
      "--print native-static-libs"
  )
  echo output
  if exit_code != 0:
    quit "Building the web page renderer failed."
  const marker = "native-static-libs: "
  for line in output.split_lines:
    let i = line.find(marker)
    if i >= 0:
      write_file libs_file, line[i + marker.len .. ^1].strip
  if not file_exists(libs_file):
    quit "cargo didn't report the libraries the web page renderer needs."

const arch_args = ["amd64", "x86_64", "x64", "64", "arm64", "aarch64"]

task build, "Build enu":
  when host_os == "linux":
    echo &"Target architecture: {cpu}" &
      (if cross_compile: " (cross-compiling)" else: "")
  let
    output = "app/enu" & lib_ext
    params = command_line_params()[1 ..^ 1].filterIt(it notin arch_args)
    extra =
      if params.len > 0:
        " " & params.join(" ")
      else:
        ""
    cross_opts =
      if cross_compile:
        " --cpu:amd64 --gcc.exe:x86_64-linux-gnu-gcc --gcc.linkerexe:x86_64-linux-gnu-gcc"
      elif cpu == "arm64" and target == "x11":
        " --cpu:arm64"
      else:
        ""
  exec &"nim c -o:{output}{cross_opts}{extra} src/enu.nim"
  # The MCP server (`bin/enu`) builds separately — `nim build_mcp`. dist_package
  # bundles it per-platform; the MCP tests compile it themselves (`nim r`).

task build_pages,
  "Build the web page renderer (rust/pages), for a Rust target triple if given. `nim prereqs` does this too":
  let triples = command_line_params()[1 ..^ 1].filter_it(not it.starts_with("-"))
  if triples.len == 0:
    build_pages()
  for triple in triples:
    build_pages(triple)

task build_godot, "Build godot. Use --force to re-init submodules":
  build_godot(force = "--force" in command_line_params())

task build_headless, "build headless godot":
  build_godot(target = "server use_static_cpp=no")

task test_unit, "run unit tests":
  exec "nim c -r tests/unit/script_ctx_test"
  exec "nim c -r tests/unit/voxel_packing_test"
  exec "nim c -r tests/unit/json_loading_test"
  exec "nim c -r tests/unit/serializers_test"
  exec "nim c -r tests/unit/build_speed_test"
  exec "nim c -r tests/unit/dependency_graph_test"
  exec "nim c -r tests/unit/tool_availability_test"
  exec "nim c -r tests/unit/players_test"
  exec "nim c -r tests/unit/ed_flags_test"
  exec "nim c -r tests/unit/path_safety_test"
  exec "nim c -r tests/unit/stroke_paint_test"
  exec "nim c -r tests/unit/bounds_test"
  exec "nim c -r tests/unit/block_rules_test"
  exec "nim c -r tests/unit/join_target_test"
  exec "nim c -r tests/unit/vmlib_globals_test"
  exec "nim c -r tests/unit/page_tree_test"
  exec "nim c -r tests/unit/page_guard_test"
  exec "nim c -r tests/unit/sign_page_test"

task test_vm, "run VM script tests":
  exec "nim c -r tests/vm/runner"

task test_godot, "run godot tests":
  exec "nim c tests/godot/tnode_factories"
  cd "tests/godot/app"
  exec this_dir() /
    &"vendor/godot/bin/godot_server.osx.opt.tools.{cpu} --quiet --script tests/tests.gdns"

task test_world,
  "run in-world tests (headless for server build, dist for dist build)":
  # Each level runs in sequence via `--enu-test`; test mode exits with a code
  # derived from script errors and signal_test_complete calls, and a non-zero
  # exit from any level fails the task. Add fixtures to test_levels below.
  let
    test_levels = @[
      this_dir() / "tests/worlds/unit-tests",
      this_dir() / "tests/worlds/bulk-spawn",
    ]
    params = command_line_params()
    headless = "headless" in params
    use_dist = "dist" in params

  let bin =
    if use_dist:
      case host_os
      of "macosx":
        this_dir() / "dist/Enu.app/Contents/MacOS/Enu"
      of "linux":
        this_dir() / &"dist/enu-{git_version}/bin/enu"
      of "windows":
        this_dir() / &"dist/enu-{git_version}/enu.exe"
      else:
        quit &"--dist not supported on {host_os}"
    elif headless:
      case host_os
      of "linux":
        godot_bin("server")
      else:
        quit "Headless tests are only supported on Linux (Godot 4 will support all platforms)"
    else:
      godot_bin()

  proc run_level(test_level, workdir: string) =
    let
      world = test_level.parent_dir
      level = test_level.split_path.tail
      flags = &" --world {world} --level {level} --enu-test --minimized"
    if use_dist:
      exec bin & flags & " " & workdir
    else:
      exec "cd app && " & bin & flags & " scenes/game.tscn " & workdir

  for test_level in test_levels:
    p &"Running world test: {test_level.split_path.tail}"
    run_level(test_level, "--temp-workdir")

  # A level saved by Enu 0.2.2 runs twice on one copy: the first run converts
  # it, the second loads what the first saved.
  let
    fixture = this_dir() / "tests/worlds/saved-by-0-2-2"
    workdir = this_dir() / "scratch/round-trip"
    copy = workdir / "worlds" / fixture.split_path.tail
  rm_dir workdir
  mk_dir copy.parent_dir
  cp_dir fixture, copy
  for pass in ["converting", "reloading"]:
    p &"Running world test: {fixture.split_path.tail} ({pass})"
    run_level(copy, "--workdir " & workdir)

task check_bakes,
  "check that every shipped level's saved bakes still match its scripts":
  # A stale bake doesn't break anything; the level just regenerates on its
  # first load, which for the welcome terrain and water takes minutes.
  for world in list_dirs(this_dir() / "share/worlds"):
    for level in list_dirs(world):
      var baked = false
      for unit in list_dirs(level / "data"):
        if file_exists(unit / "bakes.bin"):
          baked = true
          break
      if not baked:
        continue
      p &"Checking bakes: {world.split_path.tail}/{level.split_path.tail}"
      exec "cd app && " & godot_bin() & " --world " & world & " --level " &
        level.split_path.tail &
        " --check-bakes --minimized scenes/game.tscn --temp-workdir"

task client_smoke,
  "Two-instance smoke: server + partial-replica client; verify sync via logs":
  p "Building enu..."
  exec "nim build"

  p "Stopping previous harness-launched enu (if any)..."
  discard capture(
    "for f in /tmp/enu_server.pid /tmp/enu_client.pid; do test -f $f && kill $(cat $f) 2>/dev/null; rm -f $f; done; true"
  )
  discard capture("pkill -x enu || true")
  exec "sleep 1"
  let port_check = capture("lsof -i :9632 -sTCP:LISTEN 2>/dev/null | tail -n +2")
  if port_check.output.strip.len > 0:
    echo "Port 9632 is in use by an enu this harness didn't start — not killing it:"
    echo port_check.output
    quit 1

  let godot = godot_bin()
  p "Starting server..."
  exec &"cd app && ENU_LISTEN_ADDRESS=127.0.0.1 {godot} --verbose " &
    "scenes/game.tscn > /tmp/enu_server.log 2>&1 & echo $! > /tmp/enu_server.pid"
  exec "sleep 6"

  p "Starting client (partial replica)..."
  exec &"cd app && ENU_CONNECT_ADDRESS=127.0.0.1 {godot} --verbose " &
    "scenes/game.tscn --temp-workdir > /tmp/enu_client.log 2>&1 & echo $! > /tmp/enu_client.pid"
  exec "sleep 20" # boot + connect + initial sync + scripts

  p "Checking logs..."
  let client_log = capture("cat /tmp/enu_client.log").output
  let server_log = capture("cat /tmp/enu_server.log").output

  var failures: seq[string]
  template expect_check(cond: bool, msg: string) =
    if cond:
      echo "  ok: " & msg
    else:
      failures.add msg
      echo "  FAIL: " & msg

  expect_check "connected to server" in client_log, "client connected"
  expect_check "Unable to connect to server" notin client_log,
    "no connect timeout"
  expect_check "adding child" in client_log,
    "client renders things (add_to_scene)"
  expect_check client_log.count("player-") >= 2,
    "client sees both players (own + server's)"
  expect_check server_log.count("adding child") >= 1 and
    server_log.count("player-") >= 2,
    "server sees the client's player"
  expect_check "unowned Ed field" notin client_log, "client: no unowned fields"
  expect_check "unowned Ed field" notin server_log, "server: no unowned fields"
  expect_check "voxel paging" in client_log,
    "client pages voxel chunks (LAZY tables + view-driven request/release)"
  expect_check "SIGSEGV" notin client_log and "Traceback" notin client_log,
    "client: no crashes"
  expect_check "SIGSEGV" notin server_log and "Traceback" notin server_log,
    "server: no crashes"

  p "Stopping harness enu instances..."
  discard capture(
    "for f in /tmp/enu_server.pid /tmp/enu_client.pid; do test -f $f && kill $(cat $f) 2>/dev/null; rm -f $f; done; true"
  )

  if failures.len > 0:
    echo &"\nResult: FAIL ({failures.len} checks failed)"
    quit 1
  echo "\nResult: PASS"

task mcp_repro,
  "Build enu, restart it, and run MCP integration tests (repeat N times, default 5)":
  let
    params = command_line_params()
    # parse optional count argument, e.g. `nim mcp_repro 10`
    count_str = params.filter_it(it.all_chars_in_set({'0'..'9'}))
    iterations = if count_str.len > 0: count_str[0].parse_int else: 5

  p "Building enu..."
  exec "nim build"

  p "Stopping previous harness-launched enu (if any)..."
  # Only kill instances *this harness* started (pidfile) — never a manually
  # launched enu. If the port is still busy, fail loudly instead.
  discard capture(
    "test -f /tmp/enu_repro.pid && kill $(cat /tmp/enu_repro.pid) 2>/dev/null; rm -f /tmp/enu_repro.pid; true"
  )
  discard capture("pkill -x enu || true")
  exec "sleep 1"
  let port_check = capture("lsof -i :9632 -sTCP:LISTEN 2>/dev/null | tail -n +2")
  if port_check.output.strip.len > 0:
    echo "Port 9632 is in use by an enu this harness didn't start — not killing it:"
    echo port_check.output
    quit 1

  p &"Starting enu in background..."
  let godot = godot_bin()
  exec &"cd app && ENU_LISTEN_ADDRESS=127.0.0.1 {godot} --verbose scenes/game.tscn > /tmp/enu_repro.log 2>&1 & echo $! > /tmp/enu_repro.pid"
  exec "sleep 4"

  p &"Running MCP integration tests ({iterations} iterations)..."
  var pass_count = 0
  var fail_count = 0
  for i in 1 .. iterations:
    echo &"\n--- Iteration {i}/{iterations} ---"
    let result = capture(
      "ENU_CONNECT_ADDRESS=127.0.0.1 nim c -r tests/mcp/enu_mcp_test.nim 2>&1"
    )
    echo result.output
    if result.exit_code == 0:
      inc pass_count
      echo &"PASS ({pass_count} passed, {fail_count} failed so far)"
    else:
      inc fail_count
      echo &"FAIL ({pass_count} passed, {fail_count} failed so far)"
      # Stop early once we've reproduced the failure
      echo "Bug reproduced — stopping."
      break

  p "Stopping harness enu..."
  discard capture(
    "test -f /tmp/enu_repro.pid && kill $(cat /tmp/enu_repro.pid) 2>/dev/null; rm -f /tmp/enu_repro.pid; true"
  )

  echo &"\nResult: {pass_count}/{iterations} passed"
  if fail_count > 0:
    quit 1

task test_mcp, "run MCP integration tests (launches a private Enu)":
  # The test self-launches a minimized Enu on a free port and tears it down, so
  # no manually-running Enu is needed. It compiles + runs the MCP server itself
  # (`nim r ./bin/enu.nim mcp`), so it needs no prebuilt `bin/enu`; it does assume
  # the game lib is already built (`nim build`).
  exec "nim c -r tests/mcp/enu_mcp_test.nim"

task test_sandbox, "verify scripts can't reach host files/env from the VM":
  # Runs an isolated level whose scripts try `read_file` / `get_env`. The VM must
  # block these: the host-IO vmops aren't bridged in enu's build, so the calls
  # fall through to importc FFI, which the VM refuses -- an *uncatchable* abort.
  # The regression signal is therefore negative: a healthy sandbox prints no
  # `SANDBOX-LEAK`. We fail if that marker appears (a script reached host data)
  # or if the probe never loaded (can't vouch for a green we didn't observe).
  let
    level = this_dir() / "tests/worlds/sandbox-probe"
    params = command_line_params()
    use_dist = "dist" in params
    headless = "headless" in params
    bin =
      if use_dist:
        case host_os
        of "macosx": this_dir() / "dist/Enu.app/Contents/MacOS/Enu"
        of "linux": this_dir() / &"dist/enu-{git_version}/bin/enu"
        of "windows": this_dir() / &"dist/enu-{git_version}/enu.exe"
        else: quit &"--dist not supported on {host_os}"
      elif headless:
        case host_os
        of "linux": godot_bin("server")
        else: quit "Headless tests are only supported on Linux"
      else:
        godot_bin()
    loc = " --world " & level.parent_dir & " --level " & level.split_path.tail
    cmd =
      if use_dist:
        bin & loc & " --enu-test --minimized --temp-workdir"
      else:
        "cd app && " & bin & loc &
          " --enu-test --minimized scenes/game.tscn --temp-workdir"
  # The env probe reads this back via `get_env`; a non-empty return there means
  # get_env is bridged to the real host environment (a leak). The child godot/
  # Enu inherits our environment through gorge_ex.
  put_env "ENU_SANDBOX_CANARY", "enu-canary-must-not-be-readable-from-vm"
  p &"Running sandbox probe: {level.split_path.tail}"
  let r = capture(cmd)
  echo r.output
  if "SANDBOX-LEAK" in r.output:
    quit "SANDBOX ESCAPE: a script read host file/env data from the VM"
  if ["build_read_probe", "build_env_probe", "build_slurp_probe"].any_it(it notin r.output):
    quit "sandbox probe did not run (level failed to load); cannot verify"
  p "sandbox probe passed: scripts can't read host files or env"

proc run_tests(names: openArray[string]) =
  ## Run each `nim <name>` task in turn, echo its output, and fail the whole
  ## run (quit 1) if any of them fail.
  var failed: seq[string]
  for name in names:
    echo &"\n=== Running {name} ===\n"
    let r = capture("nim " & name)
    echo r.output
    if r.exit_code != 0:
      failed.add name
  echo "\n=== Test Summary ===\n"
  if failed.len > 0:
    echo "FAILED: " & failed.join(", ")
    quit 1
  echo "All tests passed!"

task test, "fast default tests (unit + vm); run test_all for the full suite":
  run_tests ["test_unit", "test_vm"]

task test_multiplayer,
  "run two-instance tests: a host, and a second Enu that joins it":
  # The host runs tests/worlds/multiplayer-pages with --enu-test. The second
  # Enu joins it and makes the clicks in ENU_TEST_PAGE_CLICKS on pages the
  # host built, the way a player would; the host checks they arrived. Both
  # log to files, and a watchdog stops them if the host hasn't finished in
  # six minutes. Not on Windows (it needs a shell to run the two at once).
  let
    world = this_dir() / "tests/worlds"
    bin = godot_bin()
    logs = this_dir() / "scratch"
    host_log = logs / "multiplayer-host.log"
    client_log = logs / "multiplayer-client.log"
    clicks =
      "sign build_remote_pages 0.5 0.5;panel build_remote_pages 0.5 0.5"
  mk_dir logs
  p &"Running multiplayer test (logs: {host_log}, {client_log})"
  let script = &"""
port=$((40000 + RANDOM % 20000))
{bin} --world {world} --level multiplayer-pages --enu-test --minimized \
  --listen 127.0.0.1:$port scenes/game.tscn --temp-workdir > {host_log} 2>&1 &
host=$!
sleep 8
ENU_TEST_PAGE_CLICKS='{clicks}' {bin} --connect 127.0.0.1:$port --minimized \
  --temp-workdir scenes/game.tscn > {client_log} 2>&1 &
client=$!
(sleep 360 && kill $host $client) > /dev/null 2>&1 &
watchdog=$!
wait $host
status=$?
pkill -P $watchdog 2>/dev/null
kill $client $watchdog 2>/dev/null
grep -E "\[OK\]|\[FAIL\]|was false|tests run" {host_log}
exit $status
"""
  exec "cd app && bash -c " & quote_shell(script)

task test_all, "full test suite (unit + vm + world + multiplayer + sandbox + mcp)":
  run_tests [
    "test_unit", "test_vm", "test_world", "test_multiplayer", "test_sandbox",
    "test_mcp", "check_bakes"
  ]

proc find_and_copy_dlls(dep_path, dest: string, dlls: varargs[string]) =
  for dep in dlls:
    cp_file dep_path.join_path(dep), join_path(dest, dep)

proc copy_fonts() =
  p "Copying fonts..."
  let dest = "app/themes"

  # IBM Plex Mono - monospace font (same on all platforms, OFL licensed)
  with_dir "fonts/ibm":
    cp_file "IBMPlexMono-Regular.otf", "../../" & dest / "mono.otf"
    cp_file "IBMPlexMono-Italic.otf", "../../" & dest / "mono-italic.otf"
    cp_file "IBMPlexMono-Bold.otf", "../../" & dest / "mono-bold.otf"
    cp_file "IBMPlexMono-BoldItalic.otf",
      "../../" & dest / "mono-bold-italic.otf"

  # Jost - proportional font (same on all platforms, OFL licensed)
  with_dir "fonts/jost":
    cp_file "Jost-400-Book.otf", "../../" & dest / "text.otf"
    cp_file "Jost-400-BookItalic.otf", "../../" & dest / "text-italic.otf"
    cp_file "Jost-700-Bold.otf", "../../" & dest / "text-bold.otf"
    cp_file "Jost-700-BoldItalic.otf", "../../" & dest / "text-bold-italic.otf"

    cp_file "Jost-400-Book.otf", "../../" & dest / "display.otf"
    cp_file "Jost-400-BookItalic.otf", "../../" & dest / "display-italic.otf"
    cp_file "Jost-700-Bold.otf", "../../" & dest / "display-bold.otf"
    cp_file "Jost-700-BoldItalic.otf",
      "../../" & dest / "display-bold-italic.otf"

  with_dir "fonts/fa":
    cp_file "Font Awesome 6 Free-Solid-900.otf", "../../" & dest / "icons.otf"

  # Noto Color Emoji - color emoji (COLRv1) for signs and pages (OFL licensed)
  with_dir "fonts/noto":
    cp_file "Noto-COLRv1.ttf", "../../" & dest / "emoji.ttf"

proc mingw_path(): string =
  var pre, match: string
  let shim_help = capture("gcc --shimgen-help")
  # chocolatey uses shim exes, so we need to parse shimgen-help to find the real
  # gcc path
  if shim_help.exit_code < 1 and
      shim_help.output.scanf("$+Target: '$+'", pre, match):
    match.parent_dir
  else:
    find_exe("gcc").parent_dir

proc gen_binding_and_copy_stdlib(target = target) =
  if host_os == "windows":
    # Assumes mingw
    find_and_copy_dlls mingw_path(), "app", gcc_dlls
    find_and_copy_dlls get_current_compiler_exe().parent_dir,
      join_path("vendor", "godot", "bin"), nim_dlls
  mk_dir generated_dir
  exec &"{godot_bin(target)} --verbose --gdnative-generate-json-api {join_path generated_dir, api_json}"
  exec &"{gen()} generate_api -d={generated_dir} -j={api_json}"
  exec &"{gen()} copy_stdlib -d=share/vmlib/stdlib"

task extract_dlls, "Extract Nim DLLs to compiler bin directory (Windows only)":
  when host_os == "windows":
    p "Extracting Nim DLLs..."
    let
      nim_bin = get_current_compiler_exe().parent_dir
      dlls_url = "https://nim-lang.org/download/dlls.zip"
      dlls_zip = "dlls.zip"

    with_dir nim_bin:
      exec &"curl -Lo {dlls_zip} {dlls_url}"
      exec &"unzip -o {dlls_zip}"
      rm_file dlls_zip

    echo &"DLLs extracted to: {nim_bin}"
  else:
    echo "extract_dlls is only needed on Windows"

proc dep_dir(repo: string): string =
  ## Resolve where atlas installed a dependency from atlas.lock's `dir` field --
  ## the source of truth. atlas's on-disk naming has changed across versions (the
  ## getenu/Nim fork was once deps/Nim.getenu.github.com, now deps/nim), so match
  ## the dep by its repo name (the last path segment of its url) and read the dir
  ## rather than hardcoding a name that drifts. atlas has no query command for it.
  let lock = parse_json(read_file("atlas.lock"))
  for _, item in lock["items"].pairs:
    if item["url"].get_str.split('/')[^1] == repo:
      return item["dir"].get_str.replace("$deps", "deps")
  raise new_exception(IOError, "dependency not found in atlas.lock: " & repo)

task setup_checksums, "setup checksum module in nim dependency":
  p "Setting up Nim checksums..."
  with_dir dep_dir("Nim"):
    exec "nim c koch"
    # explicit relative path: cmd won't search the current dir when
    # NoDefaultCurrentDirectoryInExePath is set
    let koch_cmd = if host_os == "windows": ".\\koch.exe" else: "./koch"
    exec koch_cmd & " checksums"

task prereqs,
  "Build godot, verify fonts, generate binding and stdlib. Use 'amd64' or 'arm64' to set target. Use --force to re-init submodules":
  # Persist arch if specified
  when host_os == "linux":
    if parse_arch_arg() != "":
      save_arch(cpu)
    echo &"Target architecture: {cpu}" &
      (if cross_compile: " (cross-compiling)" else: "")
  exec "atlas rep"
  setup_checksums_task()
  when host_os == "windows":
    extract_dlls_task()
  build_godot(force = "--force" in command_line_params())
  copy_fonts()
  gen_binding_and_copy_stdlib()
  if get_env("TARGET") == "ios":
    # Untested: iOS is out of 0.3, and nothing builds it yet.
    echo "Build the page renderer with `nim build_pages aarch64-apple-ios`."
  else:
    build_pages()

task import_assets,
  "Import Godot assets. Only required if you're not using the Godot editor":
  p "Importing assets..."
  exec godot_bin() & " app/project.godot --editor --quit"

task clean, "Remove files produced by build":
  rm_dir generated_dir
  rm_dir ".nimcache"

task edit, "Edit project in Godot":
  exec godot_bin() & " app/project.godot &"

task start, "Run Enu. Open a level by name (nim start loops) or ENU_LEVEL=<dir>":
  # A bare level name is looked up under share/worlds/*/<name>. (Paths can't
  # be passed as task arguments — nim's CLI treats them as project files.)
  # ENU_LEVEL=<dir> overrides with an explicit level directory; its parent is
  # the world (the world is always the thing with a path, the level a name).
  var extra = ""
  var world_dir = ""
  var level = ""
  let env_level = get_env("ENU_LEVEL")
  if env_level != "":
    var ld = env_level
    if not ld.is_absolute:
      ld = this_dir() / ld
    world_dir = ld.parent_dir
    level = ld.split_path.tail
  else:
    for param in command_line_params()[1 ..^ 1]:
      if not param.starts_with("-"):
        for world in list_dirs(this_dir() / "share/worlds"):
          if dir_exists(world / param):
            world_dir = world
            level = param
  if world_dir != "":
    extra =
      " --world " & quote_shell(world_dir) & " --level " & quote_shell(level)
  cd "app"
  exec godot_bin() & " --verbose scenes/game.tscn" & extra

task build_and_start, "Build and start":
  exec "nim build"
  start_task()

task gen, "Generate build_helpers":
  discard gen()

proc code_sign(id, path: string) =
  exec &"codesign --force -s '{id}' --options runtime {path} -v"

task dist_prereqs, "Build godot debug and release versions, and verify fonts":
  p "Buiding distribution prereqs..."
  exec "atlas rep"
  setup_checksums_task()
  when host_os == "windows":
    extract_dlls_task()
  if target == "x11":
    build_godot(target = "server")
  else:
    build_godot()

  let release_opts = "target=release tools=no"
  build_godot(cpu = "64", opts = release_opts)
  when host_os == "macosx":
    build_godot(cpu = "arm64", opts = release_opts)

proc copy_share(src, dest: string) =
  cp_dir src, dest

task build_installer, "Build Windows installer (requires dist files to exist)":
  when host_os == "windows":
    p "Building installer..."
    exec &"iscc /DVersion={git_version} installer/enu.iss"
  else:
    echo "build_installer is only available on Windows"

task dist_package, "Build distribution binaries":
  p "Packaging distribution..."
  copy_fonts()
  rm_dir "dist"
  mk_dir "dist"

  when host_os == "windows":
    extract_dlls_task()
    gen_binding_and_copy_stdlib()
    build_pages()
    let release_bin = &"vendor/godot/bin/godot.{target}.opt.{cpu}{exe_ext}"
    let root = &"dist/enu-{git_version}"
    mk_dir root
    exec "strip " & release_bin
    cp_file release_bin, root & "/enu.exe"
    exec &"ResourceHacker -open {root}/enu.exe -save {root}/enu.exe -action addoverwrite -res media/enu_icon.ico -mask ICONGROUP,GODOT_ICON"
    exec &"{gen()} write_export_presets --enu_version {git_version}"

    let pck_path = &"{this_dir()}/{root}/enu.pck"
    exec &"{godot_bin()} --verbose --path app --export-pack \"win\" " & pck_path

    exec "nim build -d:release -d:dist"
    cp_file "app/enu.dll", root & "/enu.dll"
    find_and_copy_dlls mingw_path(), root, gcc_dlls
    find_and_copy_dlls get_current_compiler_exe().parent_dir, root, nim_dlls
    copy_share "share", root & "/share"
    # MCP server — resolves to <root>/bin/enu.exe (lib_dir.parent/bin); the
    # bin/ subdir avoids colliding with the enu.exe launcher at the root.
    mk_dir root & "/bin"
    build_mcp("-d:dist", root & "/bin/enu.exe")
    with_dir "dist":
      exec &"zip -r enu-{git_version}-windows-x64.zip enu-{git_version}"
  elif host_os == "macosx":
    gen_binding_and_copy_stdlib()
    proc nim_build(target, cpu: string) =
      rm_dir ".nim_cache"
      let cmd =
        &"nim c --cpu:{cpu} -l:'-target {target}-apple-macos11' " &
        &"-t:'-target {target}-apple-macos11' -d:release -d:dist " &
        &"-o:dist/Enu.app/Contents/Frameworks/enu.dylib.{target} src/enu.nim"
      exec cmd

    build_pages("x86_64-apple-darwin")
    build_pages("aarch64-apple-darwin")
    exec "cp -r installer/Enu.app dist/Enu.app"
    exec "mkdir -p dist/Enu.app/Contents/MacOS"
    exec "mkdir -p dist/Enu.app/Contents/Frameworks"
    exec &"{gen()} write_export_presets --enu_version {git_version}"
    exec &"{gen()} write_info_plist --enu_version {git_version}"

    var release_bin = &"vendor/godot/bin/godot.{target}.opt.64{exe_ext}"
    exec &"cp {release_bin} dist/Enu.app/Contents/MacOS/Enu.x86_64"
    nim_build "x86_64", "amd64"

    release_bin = &"vendor/godot/bin/godot.{target}.opt.arm64{exe_ext}"
    exec &"cp {release_bin} dist/Enu.app/Contents/MacOS/Enu.arm64"
    nim_build "arm64", "arm64"

    if not "dist_config.json".file_exists:
      exec &"cp dist_config.example.json dist_config.json"

    let config = read_file("dist_config.json").parse_json
    let pck_path = this_dir() & "/dist/Enu.app/Contents/Resources/Enu.pck"

    exec &"{godot_bin()} --path app --export-pack \"mac\" " & pck_path

    exec "lipo -create dist/Enu.app/Contents/Frameworks/enu.dylib.x86_64 dist/Enu.app/Contents/Frameworks/enu.dylib.arm64 -output dist/Enu.app/Contents/Frameworks/enu.dylib"
    exec "rm dist/Enu.app/Contents/Frameworks/enu.dylib.*"

    exec "lipo -create dist/Enu.app/Contents/MacOS/Enu.x86_64 dist/Enu.app/Contents/MacOS/Enu.arm64 -output dist/Enu.app/Contents/MacOS/Enu"
    exec "rm dist/Enu.app/Contents/MacOS/Enu.*"

    copy_share "share", "dist/Enu.app/Contents/Resources/share"

    # MCP server, universal — resolves to <Resources>/bin/enu (lib_dir.parent/bin).
    mk_dir "dist/Enu.app/Contents/Resources/bin"
    build_mcp(
      "-d:dist --cpu:amd64 -l:'-target x86_64-apple-macos11' -t:'-target x86_64-apple-macos11'",
      "dist/mcp.x86_64",
    )
    build_mcp(
      "-d:dist --cpu:arm64 -l:'-target arm64-apple-macos11' -t:'-target arm64-apple-macos11'",
      "dist/mcp.arm64",
    )
    exec "lipo -create dist/mcp.x86_64 dist/mcp.arm64 -output dist/Enu.app/Contents/Resources/bin/enu"
    exec "rm dist/mcp.x86_64 dist/mcp.arm64"

    if config["sign"].get_bool:
      let id = config["id"].get_str
      if "keychain" in config:
        let keychain = config["keychain"].get_str
        let password = config["keychain-password"].get_str
        exec &"security unlock-keychain -p \"{password}\" {keychain}"
      code_sign(id, "dist/Enu.app/Contents/Frameworks/enu.dylib")
      code_sign(id, "dist/Enu.app/Contents/Resources/bin/enu")
      code_sign(id, "dist/Enu.app")

    let package_name = &"enu-{git_version}.dmg"
    if config["package"].get_bool:
      exec "ln -s /Applications dist/Applications"
      exec &"hdiutil create {package_name} -ov -volname Enu -fs HFS+ -srcfolder dist"
      exec &"mv {package_name} dist"

    if config["notarize"].get_bool:
      if "notarize-profile" in config:
        let profile = config["notarize-profile"].get_str
        exec &"xcrun notarytool submit \"dist/{package_name}\" --keychain-profile \"{profile}\" --wait"
      else:
        let
          username = config["notarize-username"].get_str
          password = config["notarize-password"].get_str

        exec &"xcrun altool --notarize-app --primary-bundle-id 'com.getenu.enu'  --username '{username}' --password '{password}' --file dist/{package_name}"
  elif host_os == "linux":
    gen_binding_and_copy_stdlib("server")
    build_pages()
    let release_bin = &"vendor/godot/bin/godot.{target}.opt.{cpu}{exe_ext}"
    let root = &"dist/enu-{git_version}"
    mk_dir root & "/bin"
    mk_dir root & "/lib"
    exec "nim build -d:release -d:dist"
    exec "strip " & release_bin
    cp_file release_bin, root & "/bin/enu"
    cp_file "app/enu.so", root & "/lib/enu.so"
    copy_share "share", root & "/lib/share"
    # MCP server — resolves to <root>/lib/bin/enu (lib_dir.parent/bin).
    mk_dir root & "/lib/bin"
    build_mcp("-d:dist", root & "/lib/bin/enu")
    exec "chmod +x " & root & "/lib/bin/enu"
    exec "chmod +x " & root & "/bin/enu"
    exec &"{gen()} write_export_presets --enu_version {git_version}"
    let pck_path = this_dir() & "/" & root & "/enu.pck"
    exec &"{godot_bin(\"server\")} --verbose --path app --export-pack \"x11\" " &
      pck_path
    with_dir "dist":
      exec &"tar -czvf enu-{git_version}-linux-x64.tar.gz enu-{git_version}"

    let app_dir = "dist/Enu.AppDir"
    exec &"cp -r installer/Enu.AppDir {app_dir}"
    exec &"cp -r {root}/bin {app_dir}/bin"
    exec &"cp -r {root}/lib {app_dir}/lib"
    exec &"cp {root}/enu.pck {app_dir}/bin/enu.pck"

    with_dir("dist"):
      exec "curl -OJL https://github.com/AppImage/AppImageKit/releases/download/continuous/appimagetool-x86_64.AppImage"
      exec "chmod a+x appimagetool-x86_64.AppImage"
      exec &"./appimagetool-x86_64.AppImage Enu.AppDir enu-{git_version}-x86_64.AppImage"
  else:
    quit &"dist is currently unsupported on {host_os}"

task dist, "Build distribution":
  dist_prereqs_task()
  dist_package_task()

proc generate_api_json() =
  # jsondoc JSON consumed by the API reference pages in docs/book/api
  rm_dir "docs/book/api/json"
  let modules = [
    ("ed", "deps/ed/src/ed/types.nim"),
    ("ed/zens", "deps/ed/src/ed/zens/initializers.nim"),
    ("ed/zens", "deps/ed/src/ed/zens/operations.nim"),
    ("ed/zens", "deps/ed/src/ed/zens/contexts.nim"),
    ("ed/zens", "deps/ed/src/ed/zens/validations.nim"),
    ("enu", "share/vmlib/enu/types.nim"),
    ("enu", "share/vmlib/enu/vectors.nim"),
    ("enu", "share/vmlib/enu/base_bridge.nim"),
    ("enu", "share/vmlib/enu/core.nim"),
    ("enu", "share/vmlib/enu/builds.nim"),
    ("enu", "share/vmlib/enu/bots.nim"),
    ("enu", "share/vmlib/enu/players.nim"),
    ("enu", "share/vmlib/enu/signs.nim"),
    ("enu", "share/vmlib/enu/state_machine.nim"),
    ("enu", "share/vmlib/enu/worlds.nim"),
    ("enu", "share/vmlib/enu/testing.nim"),
  ]
  for (out_sub, module) in modules:
    let out_dir = "docs/book/api/json/" & out_sub
    mk_dir out_dir
    exec &"nim --hints:off --warnings:off jsondoc --outdir:{out_dir} {module}"

task docs, "Build docs":
  exec "rm -rf dist/docs"
  generate_api_json()
  with_dir "docs":
    exec "nim r book.nim init"
    exec "nim r book.nim build"
    exec "nim r ed.nim build"
  exec "cp -r docs/book/assets dist/docs"
  exec "cp media/*.{png,webp} dist/docs/assets"
  exec "rm -rf dist/docs/assets/fonts"
  exec "mkdir -p dist/docs/assets/fonts"
  exec "cp -r fonts/jost dist/docs/assets/fonts/"
  exec "cp -r fonts/ibm dist/docs/assets/fonts/"
  # Copy Ed docs to /ed/ for https://getenu.com/ed. Keep the original file
  # names too, since the baked-in sidebar links use them.
  exec "mkdir -p dist/docs/ed"
  exec "cp dist/docs/api/ed_readme.html dist/docs/ed/index.html"
  exec "cp dist/docs/api/ed_readme.html dist/docs/ed/ed_readme.html"
  exec "cp dist/docs/api/ed_api.html dist/docs/ed/api.html"
  exec "cp dist/docs/api/ed_api.html dist/docs/ed/ed_api.html"

task export_docs, "Build docs and copy them to ../enu-site/docs":
  docs_task()
  exec "rm -rf ../enu-site/docs"
  exec "cp -r dist/docs ../enu-site"

task build_bin, "Build all nim files in bin/":
  p "Building bin/ tools..."
  for file in list_files("bin"):
    if file.ends_with(".nim"):
      let name = file.split_file.name
      echo &"  Building {name}..."
      exec &"nim c bin/{name}.nim"

task build_docs, "Build all documentation (enu, godot, godot-voxel)":
  echo "Required tools: python3, mkdocs, sphinx-build"
  echo "  pip install mkdocs sphinx sphinx_rtd_theme"
  echo ""

  p "Building Godot class reference..."
  with_dir "vendor/godot/doc":
    exec "python3 tools/make_rst.py -o _build/rst classes/ ../modules/"
    exec "sphinx-build -b html _build/rst _build/html"

  p "Building godot-voxel docs..."
  with_dir "vendor/modules/voxel/doc":
    exec "mkdocs build"

  p "Building Enu docs..."
  export_docs_task()
