import Foundation

enum AutoQualityPolicy {
  static func ownerIsActive(frontmostPID: pid_t?, ownerPID: pid_t?) -> Bool {
    guard let ownerPID else { return false }
    return frontmostPID == ownerPID
  }
}
