@main
enum VideoQualityChecks {
  static func main() {
    var state = VideoQualityQueue<Int>()
    state.select(60)
    let a = state.next()!
    state.select(15)
    state.select(30)
    precondition(state.next() == nil)
    precondition(!state.complete(a))
    let b = state.next()!
    precondition(b.value == 30)
    precondition(state.complete(b))
    precondition(state.next() == nil)
    state.select(15)
    let c = state.next()!
    state.cancel()
    precondition(!state.complete(c) && state.next() == nil)
    print("PASS  quality updates serialize, keep latest and ignore retired completions")
    precondition(AutoQualityPolicy.ownerIsActive(frontmostPID: 42, ownerPID: 42))
    precondition(!AutoQualityPolicy.ownerIsActive(frontmostPID: 7, ownerPID: 42))
    precondition(!AutoQualityPolicy.ownerIsActive(frontmostPID: nil, ownerPID: 42))
    precondition(!AutoQualityPolicy.ownerIsActive(frontmostPID: 42, ownerPID: nil))
    print("PASS  auto quality follows the shared window owner, not Oriel itself")
  }
}
