// Offscreen AppKit regression/timing harness. Compile with the lens host,
// adapter, Theme, session and mode bar; see docs/TESTING.md.
import AppKit
import PondsideCore

@main @MainActor
struct HostTiming {
 static func ms(_ start: ContinuousClock.Instant) -> Double { let d = start.duration(to: .now).components; return Double(d.seconds)*1000 + Double(d.attoseconds)/1e15 }
 static func main() async throws {
  _ = NSApplication.shared
  let root: SyntaxTree
  let tree: SyntaxTree
  if CommandLine.arguments.count == 3 {
   root = SyntaxTree(try String(contentsOfFile:CommandLine.arguments[1],encoding:.utf8))
   tree = SyntaxTree(try String(contentsOfFile:CommandLine.arguments[2],encoding:.utf8))
  } else {
   tree = SyntaxTree("music = { \\collection { c' d' e' fis' g' a' b' } s1 }")
   root = tree
  }
  let collection = tree.collections[tree.collections.count/2]
  var lens = LensScoreBuilder.build(tree:tree,selection:tree.events[collection.events[0]].range,structure:root)!
  let host = LensScoreHostView(frame:NSRect(x:0,y:0,width:600,height:136))
  let window = NSWindow(contentRect:NSRect(x:0,y:0,width:600,height:136),styleMask:[.borderless],backing:.buffered,defer:false)
  window.contentView = host
  try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
   host.onLoad = { host.onLoad = nil; continuation.resume() }
   host.onFailure = { continuation.resume(throwing:NSError(domain:$0,code:1)) }
   do { try host.load(lens) } catch { continuation.resume(throwing:error) }
  }
  host.layoutSubtreeIfNeeded()
  let initialLayoutCount = host.layoutCount
  var samples:[Double] = []
  for i in 0..<100 {
   let event = collection.events[i % collection.events.count]
   precondition(lens.select(target:event,selected:[event],selection:tree.events[event].range,tree:tree))
   let start = ContinuousClock.now
   try host.load(lens)
   host.centerTarget(animated:false)
   host.layoutSubtreeIfNeeded()
   host.displayIfNeeded()
   samples.append(ms(start))
  }
  precondition(host.layoutCount == initialLayoutCount)
  precondition(host.scoreViewInstallCount == 1)
  print("music view installs",host.scoreViewInstallCount,"selection updates",host.selectionUpdateCount)
  print("collection host load+layout+display median ms",samples.sorted()[50],"p95",samples.sorted()[95],"max",samples.max()!)
  let noteWorker = LensNotePreparation()
  var source = tree
  var edits: [Double] = []
  for _ in 0..<8 {
   let index = source.collections[source.collections.count/2].events[1]
   let start = ContinuousClock.now
   let proposal = try await noteWorker.prepare(.move(.step(1)), file: .init(id: "voice", tree: source),
                                                structure: root, files: [root,source], ranges: [source.events[index].range])
   try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
    host.onLoad = { host.onLoad = nil; continuation.resume() }
    host.onFailure = { continuation.resume(throwing:NSError(domain:$0,code:1)) }
    do { try host.load(proposal.lens) } catch { continuation.resume(throwing:error) }
   }
   host.centerTarget(animated:false)
   host.layoutSubtreeIfNeeded()
   host.displayIfNeeded()
   edits.append(ms(start))
   source = proposal.tree
  }
  precondition(host.scoreViewInstallCount == 9 && host.layoutCount == initialLayoutCount + 8)
  print("pitch command + model + layout + host install median ms",edits.sorted()[4],"max",edits.max()!)
  let modes = LensModeBar()
  for _ in 0..<100 {
   modes.configure(current: .notation, available: [.notation,.graphics])
   precondition(modes.selectedSegment == LensMode.notation.rawValue && modes.segmentCount == 3)
  }
  if let rep = host.bitmapImageRepForCachingDisplay(in:host.bounds) {
   host.cacheDisplay(in:host.bounds,to:rep)
   try rep.representation(using:.png,properties:[:])?.write(to:URL(fileURLWithPath:".build/lens-selection.png"))
  }
 }
}
