import XCTest

/// 资料库模型与仍在用的资料库视图（侧边栏、检查器、选项 Sheet、条目菜单）的源码扫描守护。
/// 只钉产品与安全不变量：破坏性操作要确认、失败原因先脱敏再显示、
/// 进度刷新不触盘不重排。旧三栏窗口已退役；浏览窗口的交互由 GridTests、CommandsTests、
/// AddTests 和 MainWindowTests 的行为测试覆盖。布局细节不在此列。
final class MacOSSplitLayoutBoundaryTests: XCTestCase {

    // MARK: 结构

    func testSidebarAndInspectorTogglesHaveMenuEquivalents() throws {
        let app = try source("App.swift")

        XCTAssertTrue(app.contains("SidebarCommands()"), "侧边栏开关需要菜单栏等价入口")
        XCTAssertTrue(app.contains("BrowseCommands(localizer: localizer)"), "检查器开关等菜单命令由浏览窗口提供")
    }

    func testSidebarUsesBadgedSourceListAndShowsTagsOnlyWhenTheyExist() throws {
        let sidebar = try source("LibrarySidebar.swift")

        XCTAssertTrue(sidebar.contains(".listStyle(.sidebar)"))
        // Needs Attention also counts links that could not be read, as Home does.
        XCTAssertTrue(sidebar.contains(
            ".badge(filter == .needsAttention ? workspace.needsAttentionCount : workspace.sidebarCount(for: filter))"
        ))
        XCTAssertEqual(sidebar.components(separatedBy: "badgeFilter: .").count - 1, 2,
                       "只有「进行中」和「需要处理」带数字角标")
        XCTAssertTrue(sidebar.contains("if !workspace.availableTags.isEmpty"))
        XCTAssertTrue(sidebar.contains("if showsHome {"), "首页 only while the home page is on")
        for destination in [".home", ".all", ".active", ".completed", ".needsAttention"] {
            XCTAssertTrue(sidebar.contains(".tag(LibraryWorkspaceModel.SidebarDestination\(destination))"),
                          "侧边栏缺少 \(destination)")
        }
    }

    func testMenuCommandsReachTheWorkspaceWithoutASecondNotificationHop() throws {
        let model = try source("LibraryWorkspaceModel.swift")

        XCTAssertTrue(model.contains("AppWorkspaceCommand.searchRequested"))
        XCTAssertTrue(model.contains("self?.presentSearch()"))
        XCTAssertTrue(model.contains("AppWorkspaceCommand.startAllRequested"))
        XCTAssertTrue(model.contains("self?.startAllWaitingTasks()"))
        XCTAssertFalse(model.contains("moongateLibrarySearchFocus"))
    }

    // MARK: 状态文字

    func testStatusTextNeverRendersStoredOrRawQueueText() throws {
        let components = try source("LibraryComponents.swift")

        XCTAssertTrue(components.contains("L.Library.paused"), "暂停要有文字和符号，不能只靠颜色")
        XCTAssertTrue(components.contains("L.Library.waitingForSlot"), "排队中不能显示成「下载中 0%」")

        for text in [components, try source("LibraryInspector.swift")] {
            XCTAssertFalse(text.contains("attention.title"), "已保存的异常标题可能来自旧语言，应按类型重新渲染")
            XCTAssertFalse(text.contains("attention.summary"), "已保存的异常摘要可能来自旧语言，应按类型重新渲染")
            XCTAssertFalse(text.contains("statusText"), "队列的原始状态文字不直接上屏")
        }
    }

    // MARK: 主操作

    func testPrimaryActionsTakeRealRecoveryRoutes() throws {
        let model = try source("LibraryWorkspaceModel.swift")
        let perform = try XCTUnwrap(body(of: "perform", in: model))
        let login = try XCTUnwrap(body(of: "openLogin", in: model))

        XCTAssertTrue(login.contains("appModel.openLoginForQueueItem("), "登录要打开登录窗口，而不是设置页")
        XCTAssertTrue(perform.contains("appModel.showDependencySetup = true"))
        XCTAssertTrue(perform.contains("appModel.repairComponents(forQueueItem: queueItem.id)"),
                      "yt-dlp / deno problems are repaired by the app (see ComponentWiringTests); ffmpeg opens the sheet")
        XCTAssertTrue(perform.contains("restartInterruptedTask(for: itemID)"))
        XCTAssertTrue(perform.contains("locateMissingArtifact(for: itemID)"))
        XCTAssertTrue(perform.contains("appModel.openLocalASRSettings()"))
        XCTAssertTrue(perform.contains("appModel.openCloudASRSettings()"))
    }

    func testFailureReasonIsSanitizedBeforeItReachesTheWorkspace() throws {
        let model = try source("LibraryWorkspaceModel.swift")
        let failure = try XCTUnwrap(body(of: "failure", in: model))

        XCTAssertTrue(failure.contains("LinkFailureClassifier.sanitizedReason(raw)"),
                      "失败原因必须先去掉查询串、凭据样式的值和本地完整路径")
        XCTAssertFalse(model.contains("failureReason: item.statusText"))
        XCTAssertFalse(model.contains("failureReason = raw"))
        XCTAssertTrue(model.contains("ProcessingAttentionClassifier.classify("),
                      "落盘的异常只保存类型，不保存原始报错")
    }

    func testViewsNeverTouchTheDiskWhileProgressTicks() throws {
        let model = try source("LibraryWorkspaceModel.swift")
        for file in ["LibrarySidebar.swift", "LibraryInspector.swift", "LibraryComponents.swift",
                     "LibraryProcessingOptionsSheet.swift", "Browse/ItemMenu.swift",
                     "Shared/LibraryRecoverySheet.swift", "Player/NativeVideoPlayer.swift"] {
            XCTAssertFalse(try source(file).contains("FileManager"), "\(file) 的视图不应直接查磁盘")
        }
        let selection = try XCTUnwrap(slice(model, from: "@Published var selectedItemID", to: "@Published var searchText"))
        XCTAssertTrue(selection.contains("refreshSelectedFiles()"), "选中项变化时才重新查文件")
        XCTAssertFalse(try XCTUnwrap(body(of: "scheduleLiveOverlayRefresh", in: model)).contains("refreshSelectedFiles"),
                       "进度刷新不查文件")
    }

    /// The player itself (stops on teardown, plays a request once) is a
    /// behaviour test in MainWindowTests.
    func testPlayRecordsAnExplicitRequest() throws {
        let model = try source("LibraryWorkspaceModel.swift")
        // The request also says whether to start from the beginning (续播).
        XCTAssertTrue(model.contains("playbackRequest = PlaybackRequest(itemID: itemID, fromBeginning: fromBeginning, startSeconds: seconds)"))
        let deferred = try XCTUnwrap(slice(model, from: "await examinePlayback(of: url)\n                // The person", to: "case .unavailable:"))
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        XCTAssertTrue(deferred.contains("playVideo(itemID: itemID, explainsInPlace: explainsInPlace, fromBeginning: fromBeginning, at: seconds, intentID: intentID)"),
                      "A deferred playback check must preserve the chapter time and restart flag")
        XCTAssertTrue(deferred.contains("guard playerItemID == itemID, playbackIntentID == intentID else { return }"),
                      "A deferred check must not override a later request")
    }

    // MARK: 检查器

    func testInspectorIsAGroupedFormWithoutDeveloperDetails() throws {
        let inspector = try source("LibraryInspector.swift")

        XCTAssertTrue(inspector.contains(".formStyle(.grouped)"))
        XCTAssertTrue(inspector.contains("LabeledContent("))
        for jargon in ["relativePath", ".monospaced()", "version.number", "latestVersion?.number"] {
            XCTAssertFalse(inspector.contains(jargon), "检查器不展示 \(jargon)")
        }
        XCTAssertTrue(inspector.contains("workspace.removeTag(tag, itemID: item.id)"), "标签要能移除")
        XCTAssertTrue(inspector.contains("workspace.addTag(tagInput, itemID: item.id)"))
    }

    func testViewingAnItemNeverRewritesItOrReordersTheList() throws {
        let inspector = try source("LibraryInspector.swift")
        let model = try source("LibraryWorkspaceModel.swift")
        let updateNote = try XCTUnwrap(body(of: "updateNote", in: model))

        XCTAssertTrue(inspector.contains(".task(id: note.text)"), "备注在停止输入后才保存")
        XCTAssertFalse(inspector.contains(".onAppear"), "显示一个项目不应触发任何写入")
        XCTAssertFalse(inspector.contains(".onChange(of: note"))
        XCTAssertTrue(updateNote.contains("guard next != item.note else { return }"))
        for name in ["updateNote", "setPinned", "addTag", "removeTag"] {
            XCTAssertFalse(try XCTUnwrap(body(of: name, in: model)).contains("updatedAt"),
                           "\(name) 不是活动，不能改变列表顺序")
        }
    }

    // MARK: 移除与废纸篓

    func testMoveToTrashIsTheOnlyWayToDeleteAVideo() throws {
        let model = try source("LibraryWorkspaceModel.swift")
        let synchronize = try XCTUnwrap(body(of: "synchronizeQueue", in: model))
        let toast = try XCTUnwrap(body(of: "showToast", in: model))

        // 移出资料库没有了：删除只有移到废纸篓这一条路，也就没有只恢复记录的撤销。
        for retired in [
            "func removeFromLibrary(", "func undoRemoveFromLibrary(", "func canRemoveFromLibrary(",
            "removedItemsForUndo", "undoRemovalAvailable", "case undoRemoval", "func restoreRecords(",
        ] {
            XCTAssertFalse(model.contains(retired), "\(retired) 应该已经删掉")
        }
        for (name, text) in try appSources() {
            XCTAssertFalse(text.contains("L.Library.removeFromLibrary"), "\(name) 还在用“移出资料库”")
            XCTAssertFalse(text.contains("RemovalUndo"), name)
        }
        XCTAssertTrue(synchronize.contains("!suppressedQueueLibraryItemIDs.contains($0.libraryItemID)"))
        XCTAssertTrue(toast.contains("Task.sleep("), "提示会自己消失")
        XCTAssertFalse(model.contains("errorMessage"))
    }

    func testMoveToTrashIsConfirmedGuardedAndNotUndoable() throws {
        let menu = try source("Browse/ItemMenu.swift")
        let inspector = try source("LibraryInspector.swift")
        let model = try source("LibraryWorkspaceModel.swift")
        let trash = try XCTUnwrap(body(of: "moveArtifactsToTrash", in: model))

        // Whichever view moves files to the Trash does it from a confirmation dialog.
        let callers = try appSources().filter { name, text in
            name != "LibraryWorkspaceModel.swift" && text.contains("moveArtifactsToTrash(")
        }
        XCTAssertFalse(callers.isEmpty)
        for (name, text) in callers {
            XCTAssertTrue(text.contains(".confirmationDialog("), "\(name)：废纸篓只能经确认对话框执行")
            XCTAssertTrue(text.contains("role: .destructive"), name)
        }
        XCTAssertFalse(menu.contains("moveArtifactsToTrash"), "菜单只请求确认")
        XCTAssertFalse(inspector.contains("moveArtifactsToTrash"), "检查器只请求确认")
        // U5: the inspector has no "Move to Trash…" of its own; the Video menu, the
        // context menu and Delete are the ways to delete a video.
        XCTAssertFalse(inspector.contains("requestTrash"), "检查器底部不再放删除按钮")
        XCTAssertFalse(inspector.contains("L.Library.moveToTrashEllipsis"))
        XCTAssertTrue(try source("Presentation/BrowseModel+Actions.swift").contains("L.Library.moveToTrashEllipsis"),
                      "菜单里仍有移到废纸篓")

        XCTAssertTrue(trash.contains("guard canMoveToTrash(itemID: item.id) else {"),
                      "模型层也要拒绝进行中任务的废纸篓操作")
        let accepts = try XCTUnwrap(trash.range(of: "guard isUnsaved(item.id) || libraryAcceptsChanges() else { return }"))
        let trashing = try XCTUnwrap(trash.range(of: "FileManager.default.trashItem("))
        XCTAssertLessThan(accepts.lowerBound, trashing.lowerBound, "资料库打不开时，先拒绝，再谈动文件")
        let folders = try XCTUnwrap(trash.range(of: "let folders = emptyFolderCandidates(for: [item.id])"))
        let cleanup = try XCTUnwrap(trash.range(of: "EmptyFolderCleanup.removeEmptyFolders(folders)"))
        XCTAssertLessThan(folders.lowerBound, trashing.lowerBound, "文件夹要在文件移走之前找出来")
        XCTAssertLessThan(trashing.lowerBound, cleanup.lowerBound, "文件都移走了才清空文件夹")
        let failure = try XCTUnwrap(slice(trash, from: "// The record is still there", to: "movedToTrashRemoveFailed"))
        XCTAssertTrue(failure.contains("suppressedQueueLibraryItemIDs.remove(item.id)"),
                      "记录没移掉，它的任务结果就还要继续保存")
        XCTAssertFalse(trash.contains("noFileToTrash"), "没有文件就只删记录，不再走进死胡同")
        XCTAssertTrue(trash.contains("FileManager.default.trashItem(at: url, resultingItemURL: nil)"),
                      "只移到废纸篓，不直接删除")
        XCTAssertFalse(trash.contains("removeItem(at:"))
        // The folder check itself is a behaviour test:
        // PlayerSubtitleTests.testLibraryFilesNeverResolveOutsideTheLibraryFolder.
        XCTAssertTrue(model.contains("LibraryFileLocation.url(for: artifact, root: root(of: artifact))"),
                      "只处理下载文件夹里的文件")
        // An artifact is resolved in its own version's folder; without one, the default folder
        // (behaviour: DownloadsFolderTests.testArtifactsResolveInTheirVersionsOwnFolder).
        XCTAssertTrue(model.contains("?? ViewModel.appDownloadsDirectory"))
    }

    func testVideosDeletedOutsideTheAppLeaveOnlyWhenNothingWorksOnThem() throws {
        let model = try source("LibraryWorkspaceModel.swift")
        let check = try XCTUnwrap(body(of: "removeRecordsOfDeletedVideos", in: model))
        let busy = try XCTUnwrap(body(of: "isBusyForDeletedFilesCheck", in: model))
        let bootstrap = try XCTUnwrap(body(of: "bootstrap", in: model))

        XCTAssertTrue(check.contains("guard bootstrapFinished, accessProblem == nil else { return }"),
                      "资料库打不开或还没读完时什么都不删")
        XCTAssertTrue(check.contains("Task.detached(priority: .utility)"), "只在主线程外查文件在不在")
        XCTAssertTrue(check.contains("suppressedQueueLibraryItemIDs.formUnion(ids)"),
                      "内存里已完成的任务不能把记录带回来")
        XCTAssertTrue(check.contains("unchanged[item.id] == DeletedVideoCheck.recordedFiles(of: item)"),
                      "只删查过的那几个文件的记录，期间有新文件或重新定位过就留下")
        XCTAssertTrue(check.contains("ids.filter { changed.contains($0) }"),
                      "已被上一次删掉的记录不能解除屏蔽，免得内存里的任务把它带回来")
        XCTAssertFalse(check.contains("trashItem("), "用户删的文件，App 不再碰")
        XCTAssertTrue(busy.contains("!canMoveToTrash(itemID: itemID)"))
        XCTAssertTrue(busy.contains("case .queued, .downloading, .translating, .burning, .cancelling: return true"))
        XCTAssertTrue(bootstrap.contains("checkForDeletedFiles(afterNanoseconds: 0)"), "资料库读完先看一次")
        XCTAssertTrue(model.contains("publisher(for: NSApplication.didBecomeActiveNotification)"), "回到前台再看一次")
        XCTAssertTrue(model.contains("LibraryFolderWatcher { [weak self] in"), "下载文件夹有文件被删时也会看")
    }

    func testMissingFileRecoveryUsesARealPickerAndSafelyRelinksTheArtifact() throws {
        let model = try source("LibraryWorkspaceModel.swift")

        XCTAssertTrue(model.contains("func locateMissingArtifact(for itemID: UUID)"))
        XCTAssertTrue(model.contains("NSOpenPanel()"))
        XCTAssertTrue(model.contains("LibraryArtifactRelinker.replacement("),
                      "选中的文件必须经核心层校验仍在下载文件夹内")
        XCTAssertFalse(model.contains("NSWorkspace.shared.open(ViewModel.appDownloadsDirectory)"),
                       "定位文件不能只是打开一个文件夹")
    }

    func testCopyLinkIsOfferedOnlyWhenTheLinkStillIdentifiesTheVideo() throws {
        let actions = try source("Presentation/BrowseModel+Actions.swift")
        let copyable = try XCTUnwrap(body(of: "copyableSourceLink", in: try source("LibraryWorkspaceModel.swift")))

        XCTAssertTrue(actions.contains("hasSourceLink: { [unowned self] in copyableSourceLink(itemID: $0) != nil }"))
        XCTAssertTrue(copyable.contains("request.url"), "任务还在时复制用户粘贴的原链接")
        XCTAssertTrue(copyable.contains("source.supportsRestart"), "只剩去掉参数的链接且已无法定位视频时不提供复制")
    }

    // MARK: 选项 Sheet

    func testOptionsSheetEditsItsOwnDraftForTheItemItWasOpenedFor() throws {
        let sheet = try source("LibraryProcessingOptionsSheet.swift")
        let model = try source("LibraryWorkspaceModel.swift")
        let apply = try XCTUnwrap(body(of: "applyQueuedOptions", in: model))

        XCTAssertTrue(sheet.contains("@State private var draft: LibraryProcessingConfiguration"))
        XCTAssertTrue(sheet.contains("private var itemID: UUID { mode.itemID }"))
        XCTAssertFalse(sheet.contains("selectedItem"), "Sheet 不能跟着背后的选中项换内容")
        XCTAssertFalse(model.contains("processingDraft"), "草稿属于 Sheet，不属于当前选中项")
        XCTAssertTrue(sheet.contains(".keyboardShortcut(.cancelAction)"))
        XCTAssertTrue(sheet.contains(".keyboardShortcut(.defaultAction)"))
        XCTAssertFalse(sheet.contains(".navigationTitle("), "macOS 的 sheet 没有标题栏，标题要自己画出来")
        XCTAssertTrue(apply.contains("queueItem.isDeferredDraft"), "已经开始的任务不能再改选项")
        XCTAssertTrue(apply.contains(
            "appModel.updateQueuedTaskConfiguration(\n            id: queueItem.id, configuration: configuration, keepsSourceSubtitle: keepsSourceSubtitle\n        )"
        ))
    }

    func testOptionsSheetSharesNewDownloadVocabulary() throws {
        let sheet = try source("LibraryProcessingOptionsSheet.swift")
        let more = try XCTUnwrap(body(of: "moreOptionsSection", in: sheet))
        let subtitle = try XCTUnwrap(body(of: "subtitleSection", in: sheet))

        XCTAssertTrue(subtitle.contains("Picker(localizer.t(L.Download.subtitleResult)"))
        XCTAssertTrue(more.contains("DisclosureGroup(localizer.t(L.Download.moreOptions)"))
        XCTAssertTrue(more.contains("qualityPicker"), "画质收在更多选项里")
        XCTAssertTrue(sheet.contains("L.Library.keepCurrentQuality"),
                      "任务已选定具体画质时，菜单不能空着")
        XCTAssertTrue(sheet.contains("DownloadRecognitionChoice.allCases"), "识别方式只有三个结果导向的选项")
        for jargon in ["TranscriptionModelPicker", "hlsManifest", "platformAuto", "TextField(", "translationModel", "version.number"] {
            XCTAssertFalse(sheet.contains(jargon), "选项 Sheet 的常规流程不出现 \(jargon)")
        }
    }

    func testReprocessKeepsTheSheetOpenUntilTheTaskReallyExists() throws {
        let sheet = try source("LibraryProcessingOptionsSheet.swift")
        let model = try source("LibraryWorkspaceModel.swift")
        let start = try XCTUnwrap(body(of: "startReprocess", in: sheet))
        let blocker = try XCTUnwrap(slice(model, from: "func reprocessBlockerReason(for plan", to: "func setPinned"))

        XCTAssertTrue(start.contains("await workspace.createReprocessTask(itemID: itemID, configuration: draft)"))
        XCTAssertTrue(start.contains("case .failure(let message):"))
        XCTAssertTrue(start.contains("errorText = message"))
        XCTAssertTrue(sheet.contains(".interactiveDismissDisabled(isWorking)"))
        XCTAssertTrue(blocker.contains("guard plan.steps.contains(.refreshVideo) else { return nil }"),
                      "只有需要重新下载时才要求原链接可用")
        XCTAssertTrue(blocker.contains("source.supportsRestart"))
    }

    // MARK: 性能与持久化

    func testLibraryCoordinatorPersistsStructureNotProgress() throws {
        let model = try source("LibraryWorkspaceModel.swift")
        let receive = try XCTUnwrap(body(of: "receiveQueue", in: model))
        let rebuild = try XCTUnwrap(body(of: "rebuildProjectionCache", in: model))
        let overlay = try XCTUnwrap(body(of: "scheduleLiveOverlayRefresh", in: model))
        let schedule = try XCTUnwrap(body(of: "scheduleQueueSynchronization", in: model))
        let synchronize = try XCTUnwrap(body(of: "synchronizeQueue", in: model))

        XCTAssertTrue(receive.contains("guard bootstrapFinished else { return }"),
                      "资料库读完之前不写入，避免与读取竞争")
        XCTAssertTrue(receive.contains("scheduleLiveOverlayRefresh"))
        XCTAssertFalse(receive.contains("rebuildProjectionCache()"), "进度刷新不能触发整库筛选排序")
        XCTAssertTrue(receive.contains("QueueLibrarySnapshot($0, artifacts: artifactsForQueueItem($0))"),
                      "进度刷新复用文件信息，不反复读取大小和修改时间")
        XCTAssertTrue(rebuild.contains("liveProcessing: liveProcessing"))
        XCTAssertTrue(overlay.contains("affectedItemIDs"))
        XCTAssertTrue(overlay.contains("requiresProjectionRefresh"))
        XCTAssertFalse(overlay.contains("LibraryProjection.membershipSignatures("),
                       "纯进度刷新不为整库重建成员资格")
        XCTAssertTrue(schedule.contains("queueSynchronizationGate.shouldSchedule"))
        XCTAssertFalse(schedule.contains("Task.sleep("), "新任务和阶段变化要立即落库")
        XCTAssertTrue(schedule.contains("queueSyncGeneration &+= 1"))
        XCTAssertTrue(synchronize.contains("isCurrentQueueSync(generation)"),
                      "被更新快照取代的同步不能回写旧状态")
        XCTAssertTrue(synchronize.contains("store.mutate"),
                      "读、改、写要一步完成；没有变化时不写盘由 testMutateWithoutAChangeDoesNotWrite 保证")
        XCTAssertFalse(synchronize.contains("store.save("), "整库覆盖会丢掉期间保存的其他改动")
    }

    // MARK: 资料库打不开、找回与恢复

    func testLibraryThatCannotBeOpenedIsNeverSavedOver() throws {
        let model = try source("LibraryWorkspaceModel.swift")
        let bootstrap = try XCTUnwrap(body(of: "bootstrap", in: model))
        let synchronize = try XCTUnwrap(body(of: "synchronizeQueue", in: model))

        XCTAssertTrue(bootstrap.contains("accessProblem = Self.accessProblem(for: error)"))
        XCTAssertTrue(synchronize.contains("guard accessProblem == nil else {"),
                      "打不开时，下载只显示在本次会话里，不写盘")
    }

    func testProblemScreensOfferTheStepThatHelps() throws {
        let views = try source("LibraryRestoreViews.swift")
        let model = try source("LibraryWorkspaceModel.swift")
        let action = try XCTUnwrap(slice(views, from: "private struct LibraryAccessProblemAction", to: "private struct LibraryCheckForUpdatesButton"))
        let update = try XCTUnwrap(body(of: "checkForUpdates", in: model))

        XCTAssertTrue(action.contains("case .newerVersion:\n            LibraryCheckForUpdatesButton("))
        XCTAssertTrue(action.contains("case .unreadable:\n            Button(localizer.t(L.Common.retry), action: retry)"))
        XCTAssertEqual(views.components(separatedBy: "LibraryAccessProblemAction(\n").count - 1, 2,
                       "详情和列表下方的提示都给出同一个操作")
        XCTAssertTrue(update.contains("guard !updater.blockInstallDueToOpenTasks(count: appModel.queue.openTaskCount) else {"),
                      "和菜单里的检查更新走同一条路")
    }

    func testEditsWaitForALibraryThatOpensAndNeverWriteBackAWholeItem() throws {
        let model = try source("LibraryWorkspaceModel.swift")
        for name in ["setPinned", "updateNote", "addTag", "removeTag", "relinkMissingArtifact", "moveArtifactsToTrash"] {
            XCTAssertTrue(try XCTUnwrap(body(of: name, in: model)).contains("libraryAcceptsChanges()"), name)
        }
        XCTAssertFalse(model.contains("store.upsert("), "内存里的整条记录可能比磁盘上的旧")
        let trash = try XCTUnwrap(body(of: "moveArtifactsToTrash", in: model))
        XCTAssertTrue(trash.contains("envelope.items.removeAll { $0.id == item.id }"),
                      "没有存进资料库的下载可以直接从列表删掉")
        XCTAssertTrue(try XCTUnwrap(body(of: "libraryOperationFailed", in: model)).contains("L.Library.cannotOpen"))
    }

    func testMenuCommandStaysPendingWhileASheetIsUp() throws {
        let model = try source("LibraryWorkspaceModel.swift")
        let run = try XCTUnwrap(body(of: "runPendingLibraryCommand", in: model))
        let guarded = try XCTUnwrap(run.range(of: "guard showsItsSheet || !isPresentingSheet else { return }"))
        let cleared = try XCTUnwrap(run.range(of: "AppWorkspaceCommand.pendingLibraryCommand = nil"))
        XCTAssertLessThan(guarded.lowerBound, cleared.lowerBound, "弹窗还在时不能把请求丢掉")
        XCTAssertTrue(model.contains("publisher(for: NSWindow.didEndSheetNotification)"), "弹窗收起后接着执行")
    }

    func testEveryToastIsAnnouncedOnce() throws {
        let model = try source("LibraryWorkspaceModel.swift")
        let toast = try XCTUnwrap(body(of: "showToast", in: model))
        XCTAssertEqual(toast.components(separatedBy: "Self.announce(trimmed, style: style)").count - 1, 1)
        XCTAssertEqual(model.components(separatedBy: "AccessibilityNotification.Announcement(").count - 1, 1)
    }

    func testVideosThatComeBackAreSavedAgain() throws {
        let model = try source("LibraryWorkspaceModel.swift")
        let restore = try XCTUnwrap(body(of: "restore", in: model))
        let resume = try XCTUnwrap(body(of: "resumeQueueUpdates", in: model))
        let replay = try XCTUnwrap(body(of: "replayQueue", in: model))

        XCTAssertTrue(restore.contains("resumeQueueUpdates(for: restored.map(\\.id))"))
        XCTAssertTrue(resume.contains("suppressedQueueLibraryItemIDs.subtract(itemIDs)"))
        XCTAssertTrue(resume.contains("replayQueue()"))
        XCTAssertTrue(replay.contains("queueSynchronizationGate.invalidateAfterFailure()"))
        XCTAssertTrue(replay.contains("receiveQueue(appModel.queue.items)"))
    }

    func testARelinkedFileIsUsedForEveryLaterQueueSnapshot() throws {
        let model = try source("LibraryWorkspaceModel.swift")
        let relink = try XCTUnwrap(body(of: "relinkMissingArtifact", in: model))
        XCTAssertTrue(relink.contains("useRelinkedArtifact(replacement, insteadOf: original, versionID: versionID)"))
        XCTAssertTrue(relink.contains("replayQueue()"))
        XCTAssertTrue(try XCTUnwrap(body(of: "artifactsForQueueItem", in: model)).contains("relinkedArtifacts.applied("))
    }

    func testRestoreFromBackupNeedsAnExplicitConfirmation() throws {
        let model = try source("LibraryWorkspaceModel.swift")
        let present = try XCTUnwrap(body(of: "presentBackups", in: model))
        XCTAssertFalse(present.contains("importBackup"), "打开列表不能顺手导入")
        XCTAssertEqual(model.components(separatedBy: "store.importBackup(").count - 1, 1)
        XCTAssertTrue(try source("App.swift").contains("AppWorkspaceCommand.restoreFromBackupRequested"))
        XCTAssertTrue(try source("App.swift").contains("AppWorkspaceCommand.findVideosOnDiskRequested"))
    }

    func testWorkspaceNeverSelectsAnItemOnItsOwn() throws {
        let model = try source("LibraryWorkspaceModel.swift")
        let bootstrap = try XCTUnwrap(body(of: "bootstrap", in: model))
        let sidebar = try XCTUnwrap(slice(model, from: "@Published var sidebarDestination", to: "@Published var selectedItemID"))
        let search = try XCTUnwrap(slice(model, from: "@Published var searchText", to: "@Published var showInspector"))

        XCTAssertTrue(bootstrap.contains("restoreExplicitSelectionIfAvailable()"), "只恢复用户明确选过的项目")
        XCTAssertFalse(bootstrap.contains("selectedItemID ="))
        XCTAssertFalse(model.contains("projectedItems.first?.id"), "不擅自选中第一条")
        XCTAssertTrue(sidebar.contains("clearSelectionIfHiddenByProjection()"))
        XCTAssertTrue(search.contains("clearSelectionIfHiddenByProjection()"))
    }

    /// 播放器窗口自己的检查器（转写、画面文字、视频信息）收着这些请求；主窗口的检查器不需要。
    func testAnInspectorRequestGoesWhenTheInspectorCloses() throws {
        let model = try source("Player/PlayerWindowModel.swift")
        let toggle = try XCTUnwrap(slice(model, from: "var showsInspector: Bool", to: "private(set) var inspectorRequest"))
        XCTAssertTrue(toggle.contains("if !showsInspector { inspectorRequest = nil }"), "关掉检查器时，没被取走的请求一起作废")
        let post = try XCTUnwrap(body(of: "post", in: model))
        XCTAssertTrue(post.contains("request.lifetime"), "聚焦请求过期后作废，光标不会突然跳进搜索框")
        let info = try XCTUnwrap(body(of: "showInformation", in: model))
        XCTAssertTrue(info.contains("BrowsePage.player.infoRequest"), "播放器窗口里的显示简介打开信息标签")
        let workspace = try source("LibraryWorkspaceModel.swift")
        XCTAssertFalse(workspace.contains("inspectorRequest"), "主窗口不再替播放器收请求")
    }

    // MARK: 无障碍

    func testIconOnlyControlsCarryLabels() throws {
        let inspector = try source("LibraryInspector.swift")
        XCTAssertTrue(inspector.contains(".accessibilityLabel(localizer.t(L.Library.removeTag, tag))"))
    }

    // MARK: Helpers

    private func source(_ fileName: String) throws -> String {
        try String(
            contentsOf: packageRoot()
                .appendingPathComponent("Sources")
                .appendingPathComponent("Moongate")
                .appendingPathComponent(fileName),
            encoding: .utf8
        )
    }

    /// Every Swift file of the app target, keyed by its path below `Sources/Moongate`.
    private func appSources() throws -> [String: String] {
        let root = packageRoot().appendingPathComponent("Sources").appendingPathComponent("Moongate")
        let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" } ?? []
        var sources: [String: String] = [:]
        for file in files {
            let name = String(file.standardizedFileURL.path.dropFirst(root.standardizedFileURL.path.count + 1))
            sources[name] = try String(contentsOf: file, encoding: .utf8)
        }
        return sources
    }

    private func packageRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func slice(_ source: String, from: String, to: String) -> String? {
        guard let start = source.range(of: from) else { return nil }
        let tail = source[start.lowerBound...]
        guard let end = tail.range(of: to, range: start.upperBound..<source.endIndex) else {
            return String(tail)
        }
        return String(source[start.lowerBound..<end.lowerBound])
    }

    /// 第一处 `func name(` 或 `var name:` 声明后的花括号体（按括号配对，不理解 Swift 语法）。
    private func body(of name: String, in source: String) -> String? {
        let declarations = ["func \(name)(", "var \(name):"]
        guard let declaration = declarations.compactMap({ source.range(of: $0) }).min(by: { $0.lowerBound < $1.lowerBound }),
              let openingBrace = source[declaration.upperBound...].firstIndex(of: "{") else {
            return nil
        }
        var depth = 0
        var cursor = openingBrace
        while cursor < source.endIndex {
            switch source[cursor] {
            case "{": depth += 1
            case "}":
                depth -= 1
                if depth == 0 {
                    return String(source[openingBrace...cursor])
                }
            default: break
            }
            cursor = source.index(after: cursor)
        }
        return nil
    }
}
