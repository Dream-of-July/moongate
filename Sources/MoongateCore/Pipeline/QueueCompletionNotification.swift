import Foundation

public struct QueueCompletionNotification: Equatable {
    public let completedCount: Int
    public let partialFailureCount: Int
    public let failedCount: Int
    public let cancelledCount: Int
    public let titles: [String]
    /// 已完成任务所属的资料库条目，顺序与 `titles` 一致。
    public let libraryItemIDs: [UUID]
    /// 第一个完成的视频的封面，和点击通知后打开的条目一致。
    public var coverURL: URL? = nil
    /// Tasks that stopped to ask which subtitle to use (not failed). With nothing
    /// completed, `titles` and `libraryItemIDs` are theirs.
    public var waitingForChoiceCount: Int = 0

    public init(
        completedCount: Int,
        partialFailureCount: Int,
        failedCount: Int,
        cancelledCount: Int,
        titles: [String],
        libraryItemIDs: [UUID],
        coverURL: URL? = nil,
        waitingForChoiceCount: Int = 0
    ) {
        self.waitingForChoiceCount = waitingForChoiceCount
        self.completedCount = completedCount
        self.partialFailureCount = partialFailureCount
        self.failedCount = failedCount
        self.cancelledCount = cancelledCount
        self.titles = titles
        self.libraryItemIDs = libraryItemIDs
        self.coverURL = coverURL
    }
}

@MainActor
public protocol QueueCompletionNotifying: AnyObject {
    func queueDidComplete(_ notification: QueueCompletionNotification)
}
