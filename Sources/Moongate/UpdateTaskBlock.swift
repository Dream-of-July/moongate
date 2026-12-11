/// The "finish your tasks first" notice of the update check.
///
/// It appears after a check was refused, always shows the current number of
/// unfinished tasks, and is gone for good once they are all done.
struct UpdateTaskBlock: Equatable {
    private var openTaskCount = 0
    private var wasRefused = false

    /// The number to show, or nil when there is nothing to say.
    var visibleCount: Int? {
        wasRefused && openTaskCount > 0 ? openTaskCount : nil
    }

    /// Returns whether the check has to wait for `count` unfinished tasks.
    mutating func refusesCheck(openTaskCount count: Int) -> Bool {
        openTaskCountDidChange(to: count)
        wasRefused = count > 0
        return wasRefused
    }

    mutating func openTaskCountDidChange(to count: Int) {
        openTaskCount = count
        if count == 0 { wasRefused = false }
    }
}
