// repipe: gives a dual-pipe display (6K, high refresh) its second display pipe back on an Apple
// Silicon Mac after another monitor took it, without replugging anything.
//
//   repipe status      displays and pipes as macOS's display manager sees them
//   repipe check       dry run: is a pipe stolen, and would the repair work? (nothing changes)
//   repipe fix         repair now if a pipe is stolen, then restore the remembered mode
//   repipe watch       stay running: repair and restore after every display change and wake
//   repipe install     run `repipe watch` at login (LaunchAgent local.repipe)
//   repipe uninstall   remove the LaunchAgent
//
// Build: swiftc -O repipe.swift -o repipe. See README.md and docs/how-it-works.md.

import AppKit
import CoreGraphics
import Foundation

// MARK: - Paths and logging

let home = FileManager.default.homeDirectoryForCurrentUser
let supportDir = home.appendingPathComponent("Library/Application Support/repipe", isDirectory: true)
let modesURL = supportDir.appendingPathComponent("modes.json")
let lockPath = supportDir.appendingPathComponent("watch.lock").path
let logPath = home.appendingPathComponent("Library/Logs/repipe.log").path
let label = "local.repipe"
let plistURL = home.appendingPathComponent("Library/LaunchAgents/\(label).plist")

let stamp: DateFormatter = { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"; return f }()
func log(_ s: String) { FileHandle.standardError.write(Data("\(stamp.string(from: Date())) \(s)\n".utf8)) }
/// Seconds since boot. Used for all timing (no Date arithmetic).
func uptime() -> Double { ProcessInfo.processInfo.systemUptime }
func hex(_ r: Int32) -> String { r == 0 ? "ok" : String(format: "0x%08x", UInt32(bitPattern: r)) }

// MARK: - AED (the kernel's AppleDisplayManager), through IOMobileFramebuffer
//
// Private calls; the struct layouts are in docs/how-it-works.md. All three are what
// WindowServer itself uses, and MappingSet has a test-only mode.

typealias ADMOpen = @convention(c) (UnsafeMutablePointer<UnsafeMutableRawPointer?>) -> Int32
typealias ADMCall = @convention(c) (UnsafeMutableRawPointer, UnsafeMutableRawPointer) -> Int32

/// What a test-only MappingSet returns when the crossbar found a plan: the plan itself succeeds,
/// and the validation that follows fails because test mode changed nothing.
let kIOReturnError = Int32(bitPattern: 0xe000_02bc)

enum AED {
  struct Display: CustomStringConvertible {
    var pipes: UInt32, maxPipes: UInt32, name: String, productID: UInt32
    /// CoreGraphics reports the same product ID byte-swapped.
    var cgModel: UInt32 { UInt32(UInt16(truncatingIfNeeded: productID).byteSwapped) }
    func same(_ o: Display) -> Bool { o.name == name && o.productID == productID }
    var description: String { "\(name) (\(pipes) of \(maxPipes) pipe\(maxPipes == 1 ? "" : "s"))" }
  }

  struct Allocation: CustomStringConvertible {
    var fb: UInt32, bwAllocated: UInt64, bwAvailable: UInt64, widthAllocated: UInt32, widthAvailable: UInt32
    /// AED would give this framebuffer more (a free peer pipe) if a mode needed it.
    var canGrow: Bool { bwAvailable > bwAllocated || widthAvailable > widthAllocated }
    var description: String { "fb\(fb) width \(widthAllocated)/\(widthAvailable) bw \(bwAllocated)/\(bwAvailable)" }
  }

  private static let lib = dlopen("/System/Library/PrivateFrameworks/IOMobileFramebuffer.framework/IOMobileFramebuffer", RTLD_NOW)

  private static let handle: UnsafeMutableRawPointer? = {
    guard let lib, let p = dlsym(lib, "AppleDisplayManagerOpenDefault") else { return nil }
    var h: UnsafeMutableRawPointer?
    // The framework prints "Found ADM service" to stdout; keep it out of our output.
    fflush(stdout)
    let saved = dup(1), null = open("/dev/null", O_WRONLY)
    dup2(null, 1)
    let r = unsafeBitCast(p, to: ADMOpen.self)(&h)
    fflush(stdout)
    dup2(saved, 1); close(saved); close(null)
    return r == 0 ? h : nil
  }()

  private static func call(_ name: String, _ buf: inout [UInt8]) -> Int32 {
    guard let lib, let h = handle, let p = dlsym(lib, name) else { return -1 }
    let f = unsafeBitCast(p, to: ADMCall.self)
    return buf.withUnsafeMutableBytes { f(h, $0.baseAddress!) }
  }

  private static func u(_ b: [UInt8], _ at: Int, _ n: Int) -> UInt64 {
    (0..<n).reduce(0) { $0 | UInt64(b[at + $1]) << (8 * UInt64($1)) }
  }

  /// MappingGet: u8 count, 16 × { u32 pipes, u32 max pipes, char name[32], u32 product id }.
  static func mapping() -> [Display]? {
    var b = [UInt8](repeating: 0, count: 0x2c1)
    guard call("AppleDisplayManagerMappingGet", &b) == 0 else { return nil }
    return (0..<min(Int(b[0]), 16)).map { k -> Display in
      let e = 1 + 44 * k
      let name = String(decoding: b[(e + 8)..<(e + 40)].prefix { $0 != 0 }, as: UTF8.self)
      return Display(pipes: UInt32(u(b, e, 4)), maxPipes: UInt32(u(b, e + 4, 4)), name: name,
                     productID: UInt32(u(b, e + 40, 4)))
    }.filter { !$0.name.isEmpty || $0.productID != 0 }
  }

  /// AllocationGetV2: u8 count, 16 × { u32 fb, u64 bw allocated, u64 bw available, u64 bw sync,
  /// u32 width allocated, u32 width available, u32 width sync }.
  static func allocations() -> [Allocation]? {
    var b = [UInt8](repeating: 0, count: 0x281)
    guard call("AppleDisplayManagerAllocationGetV2", &b) == 0 else { return nil }
    return (0..<min(Int(b[0]), 16)).map { k in
      let e = 1 + 40 * k
      return Allocation(fb: UInt32(u(b, e, 4)), bwAllocated: u(b, e + 4, 8), bwAvailable: u(b, e + 12, 8),
                        widthAllocated: UInt32(u(b, e + 28, 4)), widthAvailable: UInt32(u(b, e + 32, 4)))
    }
  }

  /// MappingSet (AED's set_config): u8 count, 16 × { u8 index, u8 pipes, char name[32],
  /// u32 product id }, u8 test only, u8 identified (1: match displays by name and product id).
  static func setPipes(_ want: [(Display, UInt8)], testOnly: Bool) -> Int32 {
    var b = [UInt8](repeating: 0, count: 0x263)
    b[0] = UInt8(min(want.count, 16))
    for (k, (d, pipes)) in want.prefix(16).enumerated() {
      let o = 1 + 38 * k
      b[o + 1] = pipes
      for (i, c) in d.name.utf8.prefix(31).enumerated() { b[o + 2 + i] = c }
      for i in 0..<4 { b[o + 34 + i] = UInt8(truncatingIfNeeded: d.productID >> (8 * UInt32(i))) }
    }
    b[0x261] = testOnly ? 1 : 0
    b[0x262] = 1
    return call("AppleDisplayManagerMappingSet", &b)
  }
}

// MARK: - Finding and repairing a stolen pipe

struct Plan { let target: AED.Display, other: AED.Display }

/// A pipe is stolen when the one dual-pipe display runs on fewer pipes than it can use and AED
/// says no framebuffer can grow (its peer pipe is held by the other display). Returns the swap
/// to make, or nil and why not.
func stolen() -> (Plan?, String) {
  guard let m = AED.mapping() else { return (nil, "macOS's display manager isn't reachable") }
  let duals = m.filter { $0.maxPipes >= 2 }
  guard let t = duals.first else { return (nil, "no dual-pipe display connected") }
  guard duals.count == 1 else { return (nil, "more than one dual-pipe display (not handled)") }
  guard t.pipes < t.maxPipes else { return (nil, "\(t.name) has all its pipes") }
  guard t.pipes >= 1 else { return (nil, "\(t.name) has no pipe (asleep or coming up)") }
  let others = m.filter { $0.maxPipes < 2 }
  guard others.count == 1, let o = others.first else {
    return (nil, "\(t.name) is short of a pipe, but repipe only handles one other display (found \(others.count))")
  }
  guard let a = AED.allocations() else { return (nil, "AED allocations unavailable") }
  if a.contains(where: \.canGrow) { return (nil, "\(t.name) can get its second pipe by itself") }
  return (Plan(target: t, other: o), "\(o.name) holds \(t.name)'s second pipe")
}

/// The swap: other display 0 pipes, dual-pipe display 2. The crossbar detaches both, gives the
/// dual-pipe display the pipe pair, and reconnects the other display to the free pipe by
/// itself. Both screens blank for about half a second.
func swapDryRun(_ p: Plan) -> Int32 { AED.setPipes([(p.other, 0), (p.target, 2)], testOnly: true) }

func repair(_ p: Plan, _ why: String) -> Bool {
  let dry = swapDryRun(p)
  guard dry == kIOReturnError else {
    log("[\(why)] dry run: the crossbar has no plan (\(hex(dry))); leaving the pipes alone")
    return false
  }
  let t0 = uptime()
  let r = AED.setPipes([(p.other, 0), (p.target, 2)], testOnly: false)
  log("[\(why)] re-planned pipes (\(p.other.name) 0, \(p.target.name) 2): \(hex(r))")
  Thread.sleep(forTimeInterval: 1.5)
  if AED.mapping()?.first(where: { $0.same(p.other) && $0.pipes > 0 }) == nil {
    let back = AED.setPipes([(p.other, 1)], testOnly: false)
    log("[\(why)] \(p.other.name) didn't reconnect by itself; asked for its pipe: \(hex(back))")
    Thread.sleep(forTimeInterval: 1)
  }
  let now = AED.mapping() ?? []
  let ok = now.contains { $0.same(p.target) && $0.pipes >= 2 }
  log("[\(why)] repair \(ok ? "worked" : "didn't work") in \(String(format: "%.1f", uptime() - t0)) s: \(now)")
  return ok
}

// MARK: - Remembering the dual-pipe display's mode
//
// After a repair (and after many plain reconnects) macOS brings the display back at a 60 Hz
// mode. repipe remembers the mode you use while the display has all its pipes and puts it back.

struct Mode: Codable, Equatable, CustomStringConvertible {
  var w: Int, h: Int, pw: Int, ph: Int, hz: Int, id: Int32
  init(_ m: CGDisplayMode) {
    (w, h, pw, ph, hz, id) = (m.width, m.height, m.pixelWidth, m.pixelHeight, Int(m.refreshRate.rounded()), m.ioDisplayModeID)
  }
  func sameShape(_ m: CGDisplayMode) -> Bool {
    m.width == w && m.height == h && m.pixelWidth == pw && m.pixelHeight == ph && Int(m.refreshRate.rounded()) == hz
  }
  var description: String { "\(w)×\(h)\(pw > w ? " HiDPI" : "") @\(hz)Hz" }
}

func loadModes() -> [String: Mode] {
  (try? JSONDecoder().decode([String: Mode].self, from: Data(contentsOf: modesURL))) ?? [:]
}

func saveModes(_ m: [String: Mode]) {
  try? FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
  let enc = JSONEncoder()
  enc.outputFormatting = [.prettyPrinted, .sortedKeys]
  try? enc.encode(m).write(to: modesURL, options: .atomic)
}

func key(_ id: CGDirectDisplayID) -> String { String(format: "%04x:%04x", CGDisplayVendorNumber(id), CGDisplayModelNumber(id)) }

/// The dual-pipe display, if it has all its pipes now, and its CoreGraphics id.
func fullDualDisplay() -> (AED.Display, CGDirectDisplayID)? {
  guard let d = AED.mapping()?.first(where: { $0.maxPipes >= 2 && $0.pipes >= $0.maxPipes }) else { return nil }
  var n: UInt32 = 0
  CGGetOnlineDisplayList(0, nil, &n)
  var ids = [CGDirectDisplayID](repeating: 0, count: Int(n))
  CGGetOnlineDisplayList(n, &ids, &n)
  guard let id = ids.first(where: { CGDisplayModelNumber($0) == d.cgModel && CGDisplayCopyDisplayMode($0) != nil }) else { return nil }
  return (d, id)
}

var ownChangesUntil = 0.0

/// Saves the current mode as your choice (only while the display has all its pipes).
func record(_ why: String) {
  guard let (d, id) = fullDualDisplay(), let cur = CGDisplayCopyDisplayMode(id) else { return }
  var modes = loadModes()
  let m = Mode(cur)
  guard modes[key(id)] != m else { return }
  modes[key(id)] = m
  saveModes(modes)
  log("[\(why)] remembering \(d.name) at \(m)")
}

/// Puts the remembered mode back if the display has all its pipes and runs something else.
func restore(_ why: String) {
  guard let (d, id) = fullDualDisplay(), let cur = CGDisplayCopyDisplayMode(id), let want = loadModes()[key(id)] else { return }
  let opts = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue] as CFDictionary
  let same = ((CGDisplayCopyAllDisplayModes(id, opts) as? [CGDisplayMode]) ?? []).filter { want.sameShape($0) && $0.isUsableForDesktopGUI() }
  guard let m = same.first(where: { $0.ioDisplayModeID == want.id }) ?? same.first else {
    log("[\(why)] \(d.name): \(want) isn't offered"); return
  }
  guard m.ioDisplayModeID != cur.ioDisplayModeID else { return }
  var cfg: CGDisplayConfigRef?
  guard CGBeginDisplayConfiguration(&cfg) == .success else { return }
  CGConfigureDisplayWithDisplayMode(cfg, id, m, nil)
  ownChangesUntil = uptime() + 4
  let e = CGCompleteDisplayConfiguration(cfg, .permanently)
  log("[\(why)] \(d.name): \(Mode(cur)) → \(want)\(e == .success ? "" : " (error \(e.rawValue))")")
}

// MARK: - Watching

var repairTried = false  // one attempt per steal; reset once the pipes are back
var repairing = false

func handle(_ why: String) {
  guard !repairing else { return }
  let (plan, reason) = stolen()
  guard let plan else {
    if fullDualDisplay() != nil { repairTried = false; restore(why) }
    return
  }
  guard !repairTried else {
    log("[\(why)] \(reason); the repair already failed once. Unplug \(plan.other.name) for 10 s to recover.")
    return
  }
  repairTried = true
  repairing = true
  log("[\(why)] \(reason); repairing")
  DispatchQueue.global(qos: .userInitiated).async {
    _ = repair(plan, why)
    // Then restore the mode (macOS brings the display back at 60 Hz).
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { repairing = false; handle("repaired") }
  }
}

let settleDelay = 2.5      // quiet time after the last display event
let recheckDelay = 10.0    // second look after a plug/unplug
let topologyGrace = 20.0   // mode changes this soon after a plug/unplug are the system's, not yours
let topologyFlags: CGDisplayChangeSummaryFlags = [.addFlag, .removeFlag, .enabledFlag, .disabledFlag]
var pendingFlags: CGDisplayChangeSummaryFlags = []
var settleWork: DispatchWorkItem?
var topologyUntil = 0.0

func after(_ s: Double, _ f: @escaping () -> Void) -> DispatchWorkItem {
  let w = DispatchWorkItem(block: f)
  DispatchQueue.main.asyncAfter(deadline: .now() + s, execute: w)
  return w
}

func settled() {
  let flags = pendingFlags
  pendingFlags = []
  let now = uptime()
  if !flags.intersection(topologyFlags).isEmpty {
    topologyUntil = now + topologyGrace
    handle("reconnect")
    _ = after(recheckDelay) { handle("recheck") }
  } else if now < ownChangesUntil {
    return
  } else if now < topologyUntil {
    handle("system change")
  } else {
    record("you changed the mode")
  }
}

func watch() {
  try? FileManager.default.createDirectory(at: supportDir, withIntermediateDirectories: true)
  let fd = open(lockPath, O_CREAT | O_RDWR, 0o644)
  guard fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0 else { log("repipe is already running"); exit(0) }
  log("repipe watching; \(stolen().1)")
  // WindowServer only delivers display callbacks to a process with an NSApplication.
  let app = NSApplication.shared
  app.setActivationPolicy(.prohibited)
  CGDisplayRegisterReconfigurationCallback({ _, flags, _ in
    if flags.contains(.beginConfigurationFlag) { return }
    DispatchQueue.main.async {
      pendingFlags.formUnion(flags)
      settleWork?.cancel()
      settleWork = after(settleDelay) { settled() }
    }
  }, nil)
  NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { _ in
    topologyUntil = uptime() + topologyGrace
    _ = after(3) { handle("wake") }
  }
  _ = after(3) { handle("start"); if fullDualDisplay() != nil, loadModes().isEmpty { record("start") } }
  app.run()
}

// MARK: - LaunchAgent

func launchctl(_ args: [String]) -> Int32 {
  let p = Process()
  p.executableURL = URL(fileURLWithPath: "/bin/launchctl")
  p.arguments = args
  p.standardOutput = FileHandle.nullDevice
  p.standardError = FileHandle.nullDevice
  try? p.run()
  p.waitUntilExit()
  return p.terminationStatus
}

func install() {
  let bin = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().standardizedFileURL.path
  let plist: [String: Any] = [
    "Label": label, "ProgramArguments": [bin, "watch"], "RunAtLoad": true, "KeepAlive": true,
    "LimitLoadToSessionType": "Aqua", "ProcessType": "Interactive",
    "StandardErrorPath": logPath, "StandardOutPath": logPath,
  ]
  try? FileManager.default.createDirectory(at: plistURL.deletingLastPathComponent(), withIntermediateDirectories: true)
  try! PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: plistURL, options: .atomic)
  _ = launchctl(["bootout", "gui/\(getuid())/\(label)"])
  let rc = launchctl(["bootstrap", "gui/\(getuid())", plistURL.path])
  print(rc == 0 ? "installed \(plistURL.path) → \(bin) watch\nlog: \(logPath)" : "launchctl bootstrap failed (\(rc))")
}

// MARK: - Main

func status() {
  guard let m = AED.mapping() else { print("macOS's display manager isn't reachable"); exit(1) }
  print("displays:")
  for d in m { print("  \(d)") }
  if let a = AED.allocations() { print("allocations:"); for x in a { print("  \(x)\(x.canGrow ? "  (can grow)" : "")") } }
  print("verdict: \(stolen().1)")
  let modes = loadModes()
  if !modes.isEmpty { print("remembered modes:"); for (k, v) in modes.sorted(by: { $0.key < $1.key }) { print("  \(k)  \(v)") } }
  print("login agent: \(launchctl(["print", "gui/\(getuid())/\(label)"]) == 0 ? "running" : "not installed")")
}

func check() {
  let (plan, reason) = stolen()
  print(reason)
  // Without a steal, still dry-run the swap so you can see that AED accepts the call here.
  var p = plan
  if p == nil, let m = AED.mapping(), let t = m.first(where: { $0.maxPipes >= 2 }), let o = m.first(where: { $0.maxPipes < 2 }) {
    p = Plan(target: t, other: o)
  }
  guard let p else { return }
  let r = swapDryRun(p)
  print("dry run (\(p.other.name) 0 pipes, \(p.target.name) 2): \(r == kIOReturnError ? "the crossbar has a plan" : "no plan (\(hex(r)))")")
}

switch CommandLine.arguments.dropFirst().first ?? "status" {
case "status": status()
case "check": check()
case "fix":
  let (plan, reason) = stolen()
  print(reason)
  if let plan { print(repair(plan, "manual") ? "repaired" : "repair failed (see above)"); Thread.sleep(forTimeInterval: 3) }
  restore("manual")
case "watch": watch()
case "install": install()
case "uninstall":
  _ = launchctl(["bootout", "gui/\(getuid())/\(label)"])
  try? FileManager.default.removeItem(at: plistURL)
  print("removed \(label)")
default:
  print("usage: repipe [status | check | fix | watch | install | uninstall]")
  exit(2)
}
