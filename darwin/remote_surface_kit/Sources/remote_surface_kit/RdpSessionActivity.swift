import Foundation

/// App Nap may throttle an occluded connection's timers, disk and network before
/// its first audio callback. A live session is user-requested work regardless of
/// its renderer, audibility or window visibility. Idle system sleep stays allowed.
///
/// iOS has no App Nap and the same call is only a statement of intent there: a
/// backgrounded iOS app is suspended whatever it declares, and its connection
/// ends when the system closes the socket.
public final class RdpSessionActivity {
  private static let lock = NSLock()
  // `nonisolated(unsafe)`: all four are under `lock`.
  nonisolated(unsafe) private static var active = 0, started = 0, finished = 0
  nonisolated(unsafe) private static var installed = false

  public static func didInstall(_ value: Bool) {
    lock.lock(); installed = value; lock.unlock()
  }

  public static let callback: @convention(c) (Int32, UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer? = { beginning, raw in
    if beginning != 0 {
      let token = ProcessInfo.processInfo.beginActivity(
        options: .userInitiatedAllowingIdleSystemSleep, reason: "RemoteSurface connection")
      lock.lock(); active += 1; started += 1; lock.unlock()
      return Unmanaged.passRetained(token as AnyObject).toOpaque()
    }
    if let raw {
      let token = Unmanaged<AnyObject>.fromOpaque(raw).takeRetainedValue()
      ProcessInfo.processInfo.endActivity(token as! NSObjectProtocol)
      lock.lock(); active -= 1; finished += 1; lock.unlock()
    }
    return nil
  }

  public static var status: [String: Any] {
    lock.lock(); defer { lock.unlock() }
    return ["installed": installed, "activeSessions": active, "started": started, "finished": finished,
            "idleSystemSleepAllowed": true]
  }
}
