import XCTest

/// 资料库工作台（侧边栏 · 列表 · 详情 + 检查器）的源码扫描守护。
/// App target 的 SwiftUI 视图无法 @testable import，只能读源码；因此这里只钉产品与安全不变量：
/// 系统三栏不被强制改列、破坏性操作要确认且可撤销的才提供撤销、失败原因先脱敏再显示、
/// 进度刷新不触盘不重排、粘贴/拖入不会绕过「新建下载」的确认。布局细节不在此列。
final class MacOSSplitLayoutBoundaryTests: XCTestCase {

    // MARK: 结构

    func testWorkspaceIsASystemSplitViewThatNeverForcesColumnVisibility() throws {
        let view = try source("LibraryWorkspaceView.swift")
        let app = try source("App.swift")

        XCTAssertTrue(view.contains("NavigationSplitView(columnVisibility: $columnVisibility)"))
        XCTAssertTrue(view.contains(".inspector(isPresented: $workspace.showInspector)"),
                      "检查器用系统 inspector，由用户决定是否打开")
        XCTAssertTrue(view.contains(".inspectorColumnWidth("))
        XCTAssertTrue(app.contains("InspectorCommands()"), "检查器开关需要菜单栏等价入口")
        XCTAssertTrue(app.contains("SidebarCommands()"), "侧边栏开关需要菜单栏等价入口")

        XCTAssertFalse(view.contains("GeometryReader"), "不按窗口宽度改列")
        XCTAssertFalse(view.contains("columnVisibility = "), "列的显示与否只属于用户")
        XCTAssertFalse(view.contains("showInspector = true"), "检查器不能因为窗口变宽自己弹出")
    }

    func testSidebarUsesBadgedSourceListAndShowsTagsOnlyWhenTheyExist() throws {
        let sidebar = try source("LibrarySidebar.swift")

        XCTAssertTrue(sidebar.contains(".listStyle(.sidebar)"))
        XCTAssertTrue(sidebar.contains(".badge(workspace.sidebarCount(for: filter))"))
        XCTAssertTrue(sidebar.contains("if !workspace.availableTags.isEmpty"))
        for destination in [".all", ".active", ".completed", ".needsAttention"] {
            XCTAssertTrue(sidebar.contains(".tag(LibraryWorkspaceModel.SidebarDestination\(destination))"),
                          "侧边栏缺少 \(destination)")
        }
    }

    func testMenuCommandsReachTheWorkspaceWithoutASecondNotificationHop() throws {
        let model = try source("LibraryWorkspaceModel.swift")
        let view = try source("LibraryWorkspaceView.swift")

        XCTAssertTrue(model.contains("AppWorkspaceCommand.searchRequested"))
        XCTAssertTrue(model.contains("self?.presentSearch()"))
        XCTAssertTrue(model.contains("AppWorkspaceCommand.startAllRequested"))
        XCTAssertTrue(model.contains("self?.startAllWaitingTasks()"))
        XCTAssertTrue(view.contains("isPresented: $workspace.searchPresented"),
                      "⌘F 通过 searchable 的 isPresented 聚焦工具栏搜索框")
        XCTAssertFalse(model.contains("moongateLibrarySearchFocus"))
    }

    // MARK: 列表

    func testListOffersKeyboardContextMenuAndNativeEmptyStates() throws {
        let list = try source("LibraryList.swift")
        let delete = try XCTUnwrap(slice(list, from: ".onDeleteCommand", to: ".onPasteCommand"))

        XCTAssertTrue(list.contains("List(selection: workspace.selectedItemBinding)"))
        XCTAssertTrue(list.contains(".contextMenu(forSelectionType: UUID.self)"))
        XCTAssertTrue(list.contains("primaryAction:"), "回车 / 双击要有动作")
        XCTAssertTrue(delete.contains("workspace.removeFromLibrary(itemID: itemID)"),
                      "Delete 键只做可撤销的移出资料库")
        XCTAssertFalse(delete.contains("moveArtifactsToTrash"), "Delete 键不能直接把文件移到废纸篓")
        XCTAssertTrue(list.contains("ContentUnavailableView.search(text: workspace.searchText)"))
        XCTAssertTrue(list.contains("workspace.isLoaded, workspace.projectedItems.isEmpty"),
                      "资料库还在读取时不显示空状态")
    }

    func testRowShowsOneStatusLineAndNeverRendersRawQueueText() throws {
        let list = try source("LibraryList.swift")
        let components = try source("LibraryComponents.swift")
        let row = try XCTUnwrap(slice(list, from: "struct LibraryVideoRow", to: "struct LibraryItemMenu"))

        XCTAssertEqual(row.components(separatedBy: "LibraryStatusLabel(").count - 1, 1,
                       "一行只有一条状态文字")
        XCTAssertTrue(row.contains(".lineLimit(2)"))
        XCTAssertTrue(row.contains("ProgressView(value: processing.progress)"))
        XCTAssertTrue(components.contains("L.Library.paused"), "暂停要有文字和符号，不能只靠颜色")
        XCTAssertTrue(components.contains("L.Library.waitingForSlot"), "排队中不能显示成「下载中 0%」")

        for text in [list, components, try source("LibraryDetail.swift"), try source("LibraryInspector.swift")] {
            XCTAssertFalse(text.contains("attention.title"), "已保存的异常标题可能来自旧语言，应按类型重新渲染")
            XCTAssertFalse(text.contains("attention.summary"), "已保存的异常摘要可能来自旧语言，应按类型重新渲染")
            XCTAssertFalse(text.contains("statusText"), "队列的原始状态文字不直接上屏")
        }
    }

    func testEmptyLibraryOffersNewDownloadAndMentionsPaste() throws {
        let detail = try source("LibraryDetail.swift")
        let empty = try XCTUnwrap(body(of: "emptyLibrary", in: detail))

        XCTAssertTrue(empty.contains("ContentUnavailableView"))
        XCTAssertTrue(empty.contains("workspace.requestNewDownload()"))
        XCTAssertTrue(empty.contains(".buttonStyle(.borderedProminent)"))
        XCTAssertTrue(empty.contains("L.Library.pasteHint"))
    }

    // MARK: 粘贴与拖入

    func testPasteAndDropOnlyOpenNewDownloadPrefilled() throws {
        let view = try source("LibraryWorkspaceView.swift")
        let list = try source("LibraryList.swift")
        let model = try source("LibraryWorkspaceModel.swift")
        let offer = try XCTUnwrap(body(of: "offerNewDownload", in: model))

        XCTAssertTrue(list.contains(".onPasteCommand("))
        XCTAssertTrue(view.contains(".dropDestination(for: String.self)"))
        XCTAssertTrue(view.contains("model.clipboardLinksForNewDownload()"))
        XCTAssertTrue(offer.contains("ViewModel.extractURLs(from: text).isEmpty"), "没有链接时什么也不做")
        XCTAssertTrue(offer.contains("appModel.presentNewDownload(prefilledWith: text)"))
        for forbidden in ["queue.enqueue", "processBatch", "startQueuedTask", "startDownloads"] {
            XCTAssertFalse(offer.contains(forbidden), "粘贴或拖入不能不经确认就开始下载：\(forbidden)")
            XCTAssertFalse(view.contains(forbidden), "粘贴或拖入不能不经确认就开始下载：\(forbidden)")
        }
    }

    // MARK: 详情

    func testDetailHasOnePrimaryActionAndRealRecoveryRoutes() throws {
        let detail = try source("LibraryDetail.swift")
        let model = try source("LibraryWorkspaceModel.swift")
        let detailView = try XCTUnwrap(slice(detail, from: "struct LibraryDetailView", to: "struct LibraryStageView"))
        let perform = try XCTUnwrap(body(of: "perform", in: model))
        let login = try XCTUnwrap(body(of: "openLogin", in: model))

        XCTAssertEqual(detailView.components(separatedBy: ".buttonStyle(.borderedProminent)").count - 1, 1,
                       "详情只有一个主操作")
        XCTAssertTrue(detailView.contains("workspace.primaryAction(for: item.id)"))
        XCTAssertTrue(detailView.contains("LibraryItemMenu("), "其余操作收进「更多」")
        XCTAssertEqual(detailView.components(separatedBy: "Text(item.title)").count - 1, 1, "标题只出现一次")

        XCTAssertTrue(login.contains("appModel.openLoginForQueueItem("), "登录要打开登录窗口，而不是设置页")
        XCTAssertTrue(perform.contains("appModel.showDependencySetup = true"))
        XCTAssertTrue(perform.contains("appModel.prepareDependencySetup(purpose: outdated ? .update : .setup)"),
                      "下载器过旧的任务打开组件窗时以更新为主")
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
        for file in ["LibraryWorkspaceView.swift", "LibrarySidebar.swift", "LibraryList.swift",
                     "LibraryDetail.swift", "LibraryInspector.swift", "LibraryComponents.swift",
                     "LibraryProcessingOptionsSheet.swift"] {
            XCTAssertFalse(try source(file).contains("FileManager"), "\(file) 的视图不应直接查磁盘")
        }
        let selection = try XCTUnwrap(slice(model, from: "@Published var selectedItemID", to: "@Published var searchText"))
        XCTAssertTrue(selection.contains("refreshSelectedFiles()"), "选中项变化时才重新查文件")
        XCTAssertFalse(try XCTUnwrap(body(of: "scheduleLiveOverlayRefresh", in: model)).contains("refreshSelectedFiles"),
                       "进度刷新不查文件")
    }

    func testPlayerStopsOnTeardownAndPlaysAnExplicitRequestOnce() throws {
        let detail = try source("LibraryDetail.swift")
        let model = try source("LibraryWorkspaceModel.swift")

        XCTAssertTrue(detail.contains("playerView.player?.pause()"), "离开详情时播放器要停下")
        XCTAssertTrue(detail.contains("handledPlaybackRequestID != playbackRequestID"))
        XCTAssertTrue(detail.contains("workspace.consumePlaybackRequest(id: requestID)"))
        XCTAssertTrue(model.contains("playbackRequest = PlaybackRequest(itemID: itemID)"))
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

    func testRemovalIsUndoableThroughTheSingleTransientToast() throws {
        let model = try source("LibraryWorkspaceModel.swift")
        let view = try source("LibraryWorkspaceView.swift")
        let remove = try XCTUnwrap(body(of: "removeFromLibrary", in: model))
        let undo = try XCTUnwrap(body(of: "undoRemoveFromLibrary", in: model))
        let restoreRecords = try XCTUnwrap(body(of: "restoreRecords", in: model))
        let finishUndo = try XCTUnwrap(body(of: "finishUndo", in: model))
        let synchronize = try XCTUnwrap(body(of: "synchronizeQueue", in: model))
        let toast = try XCTUnwrap(body(of: "showToast", in: model))

        XCTAssertTrue(remove.contains("showToast(Self.removalMessage(count: result.removed.count), action: .undoRemoval)"))
        XCTAssertTrue(remove.contains("suppressedQueueLibraryItemIDs.formUnion(result.removed.map(\\.id))"),
                      "移出后，仍在内存里的任务不能把记录带回来")
        XCTAssertTrue(remove.contains("self.selectedItemID = nil"), "移出选中项后回到空状态，不跳到另一条")
        XCTAssertTrue(remove.contains("canRemoveFromLibrary(itemID: $0)"),
                      "进行中的任务不能被移出资料库：移出可撤销，停止下载不可撤销")
        XCTAssertFalse(remove.contains("cancelTask("), "移出资料库不能顺手停止下载")
        XCTAssertTrue(undo.contains("Self.restoreRecords(saved, into: store)"))
        XCTAssertTrue(restoreRecords.contains("where present.insert(item.id).inserted"),
                      "撤销只补回缺少的记录，不覆盖已经回来的那一条")
        XCTAssertTrue(undo.contains("finishUndo(of: items)"))
        XCTAssertTrue(finishUndo.contains("resumeQueueUpdates(for: items.map(\\.id))"))
        XCTAssertTrue(synchronize.contains("!suppressedQueueLibraryItemIDs.contains($0.libraryItemID)"))
        XCTAssertTrue(toast.contains("Task.sleep("), "提示会自己消失")
        XCTAssertTrue(view.contains("LibraryToastView("))
        XCTAssertFalse(view.contains(".alert("), "普通反馈不用模态提醒")
        XCTAssertFalse(model.contains("errorMessage"))
    }

    func testMoveToTrashIsConfirmedGuardedAndNotUndoable() throws {
        let view = try source("LibraryWorkspaceView.swift")
        let list = try source("LibraryList.swift")
        let inspector = try source("LibraryInspector.swift")
        let detail = try source("LibraryDetail.swift")
        let model = try source("LibraryWorkspaceModel.swift")
        let trash = try XCTUnwrap(body(of: "moveArtifactsToTrash", in: model))
        let dialog = try XCTUnwrap(slice(view, from: ".confirmationDialog(", to: "private var splitView"))

        XCTAssertTrue(dialog.contains("role: .destructive"))
        XCTAssertTrue(dialog.contains("role: .cancel"))
        XCTAssertTrue(dialog.contains("guard let itemID = trashItemID else { return }"),
                      "确认时只处理打开对话框的那一项，不能退回到当前选中项")
        XCTAssertTrue(dialog.contains("workspace.moveArtifactsToTrash(itemID: itemID)"))
        for file in [list, inspector, detail] {
            XCTAssertFalse(file.contains("moveArtifactsToTrash"), "废纸篓只能经确认对话框执行")
        }
        XCTAssertTrue(list.contains("requestTrash(itemID)"))
        XCTAssertTrue(inspector.contains("requestTrash(item.id)"))
        XCTAssertTrue(inspector.contains(".disabled(isActive)"), "任务还在用的文件不能移到废纸篓")

        XCTAssertTrue(trash.contains("guard processing(for: item.id)?.state.isActive != true"),
                      "模型层也要拒绝进行中任务的废纸篓操作")
        let accepts = try XCTUnwrap(trash.range(of: "guard isUnsaved(item.id) || libraryAcceptsChanges() else { return }"))
        let trashing = try XCTUnwrap(trash.range(of: "FileManager.default.trashItem("))
        XCTAssertLessThan(accepts.lowerBound, trashing.lowerBound, "资料库打不开时，先拒绝，再谈动文件")
        let failure = try XCTUnwrap(slice(trash, from: "// The record is still there", to: "movedToTrashRemoveFailed"))
        XCTAssertTrue(failure.contains("suppressedQueueLibraryItemIDs.remove(item.id)"),
                      "记录没移掉，它的任务结果就还要继续保存")
        XCTAssertTrue(trash.contains("guard !existingURLs.isEmpty"))
        XCTAssertTrue(trash.contains("FileManager.default.trashItem(at: url, resultingItemURL: nil)"),
                      "只移到废纸篓，不直接删除")
        XCTAssertFalse(trash.contains("removeItem(at:"))
        XCTAssertTrue(trash.contains("removedItemsForUndo = []"), "文件进了废纸篓就不能只恢复一条记录")
        XCTAssertTrue(trash.contains("undoRemovalAvailable = false"))
        XCTAssertTrue(model.contains("guard candidate.path.hasPrefix(rootPrefix) else { return nil }"),
                      "只处理下载文件夹里的文件")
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
        let list = try source("LibraryList.swift")
        let copyable = try XCTUnwrap(body(of: "copyableSourceLink", in: try source("LibraryWorkspaceModel.swift")))

        XCTAssertTrue(list.contains("if workspace.copyableSourceLink(itemID: itemID) != nil"))
        XCTAssertTrue(copyable.contains("request.url"), "任务还在时复制用户粘贴的原链接")
        XCTAssertTrue(copyable.contains("source.supportsRestart"), "只剩去掉参数的链接且已无法定位视频时不提供复制")
    }

    // MARK: 选项 Sheet

    func testOptionsSheetEditsItsOwnDraftForTheItemItWasOpenedFor() throws {
        let sheet = try source("LibraryProcessingOptionsSheet.swift")
        let model = try source("LibraryWorkspaceModel.swift")
        let view = try source("LibraryWorkspaceView.swift")
        let apply = try XCTUnwrap(body(of: "applyQueuedOptions", in: model))

        XCTAssertTrue(sheet.contains("@State private var draft: LibraryProcessingConfiguration"))
        XCTAssertTrue(sheet.contains("private var itemID: UUID { mode.itemID }"))
        XCTAssertFalse(sheet.contains("selectedItem"), "Sheet 不能跟着背后的选中项换内容")
        XCTAssertFalse(model.contains("processingDraft"), "草稿属于 Sheet，不属于当前选中项")
        XCTAssertTrue(view.contains("configuration: workspace.configuration(for: sheet.itemID)"))
        XCTAssertTrue(sheet.contains(".keyboardShortcut(.cancelAction)"))
        XCTAssertTrue(sheet.contains(".keyboardShortcut(.defaultAction)"))
        XCTAssertFalse(sheet.contains(".navigationTitle("), "macOS 的 sheet 没有标题栏，标题要自己画出来")
        XCTAssertTrue(apply.contains("queueItem.isDeferredDraft"), "已经开始的任务不能再改选项")
        XCTAssertTrue(apply.contains("appModel.updateQueuedTaskConfiguration(id: queueItem.id, configuration: configuration)"))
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

    func testLibraryThatCannotBeOpenedIsNeverShownAsEmpty() throws {
        let list = try source("LibraryList.swift")
        let detail = try XCTUnwrap(body(of: "content", in: try source("LibraryDetail.swift")))
        let model = try source("LibraryWorkspaceModel.swift")
        let bootstrap = try XCTUnwrap(body(of: "bootstrap", in: model))
        let synchronize = try XCTUnwrap(body(of: "synchronizeQueue", in: model))

        let listProblem = try XCTUnwrap(list.range(of: "workspace.accessProblem != nil"))
        let listEmpty = try XCTUnwrap(list.range(of: "} else if workspace.isLibraryEmpty {"))
        XCTAssertLessThan(listProblem.lowerBound, listEmpty.lowerBound)
        let detailProblem = try XCTUnwrap(detail.range(of: "LibraryAccessProblemView("))
        let detailEmpty = try XCTUnwrap(detail.range(of: "emptyLibrary"))
        XCTAssertLessThan(detailProblem.lowerBound, detailEmpty.lowerBound)
        XCTAssertTrue(bootstrap.contains("accessProblem = Self.accessProblem(for: error)"))
        XCTAssertTrue(synchronize.contains("guard accessProblem == nil else {"),
                      "打不开时，下载只显示在本次会话里，不写盘")
    }

    func testProblemScreensOfferTheStepThatHelps() throws {
        let views = try source("LibraryRestoreViews.swift")
        let model = try source("LibraryWorkspaceModel.swift")
        let detail = try XCTUnwrap(body(of: "content", in: try source("LibraryDetail.swift")))
        let list = try source("LibraryList.swift")
        let action = try XCTUnwrap(slice(views, from: "private struct LibraryAccessProblemAction", to: "private struct LibraryCheckForUpdatesButton"))
        let update = try XCTUnwrap(body(of: "checkForUpdates", in: model))

        XCTAssertTrue(action.contains("case .newerVersion:\n            LibraryCheckForUpdatesButton("))
        XCTAssertTrue(action.contains("case .unreadable:\n            Button(localizer.t(L.Common.retry), action: retry)"))
        XCTAssertEqual(views.components(separatedBy: "LibraryAccessProblemAction(\n").count - 1, 2,
                       "详情和列表下方的提示都给出同一个操作")
        XCTAssertTrue(update.contains("guard !updater.blockInstallDueToOpenTasks(count: appModel.queue.openTaskCount) else {"),
                      "和菜单里的检查更新走同一条路")

        let unreadable = try XCTUnwrap(detail.range(of: "LibraryUnreadableItemsView("))
        let firstRun = try XCTUnwrap(detail.range(of: "emptyLibrary"))
        XCTAssertLessThan(unreadable.lowerBound, firstRun.lowerBound, "有视频读不出来时不能显示成第一次使用")
        let listUnreadable = try XCTUnwrap(list.range(of: "workspace.unreadableItemCount > 0"))
        let listEmpty = try XCTUnwrap(list.range(of: "} else if workspace.isLibraryEmpty {"))
        XCTAssertLessThan(listUnreadable.lowerBound, listEmpty.lowerBound)
    }

    func testEditsWaitForALibraryThatOpensAndNeverWriteBackAWholeItem() throws {
        let model = try source("LibraryWorkspaceModel.swift")
        for name in ["setPinned", "updateNote", "addTag", "removeTag", "relinkMissingArtifact", "removeFromLibrary"] {
            XCTAssertTrue(try XCTUnwrap(body(of: name, in: model)).contains("libraryAcceptsChanges()"), name)
        }
        XCTAssertFalse(model.contains("store.upsert("), "内存里的整条记录可能比磁盘上的旧")
        let remove = try XCTUnwrap(body(of: "removeFromLibrary", in: model))
        XCTAssertTrue(remove.contains("removeUnsavedItems(unsaved)"),
                      "没有存进资料库的下载可以直接移出列表")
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
        XCTAssertEqual(toast.components(separatedBy: "Self.announce(trimmed)").count - 1, 1)
        XCTAssertEqual(model.components(separatedBy: "AccessibilityNotification.Announcement(").count - 1, 1)
    }

    func testVideosThatComeBackAreSavedAgainAndAStaleUndoIsDropped() throws {
        let model = try source("LibraryWorkspaceModel.swift")
        let restore = try XCTUnwrap(body(of: "restore", in: model))
        let resume = try XCTUnwrap(body(of: "resumeQueueUpdates", in: model))
        let replay = try XCTUnwrap(body(of: "replayQueue", in: model))

        XCTAssertTrue(restore.contains("resumeQueueUpdates(for: restored.map(\\.id))"))
        XCTAssertTrue(restore.contains("Self.isBack($0, in: restored)"))
        XCTAssertTrue(try XCTUnwrap(body(of: "finishUndo", in: model)).contains("resumeQueueUpdates(for: items.map(\\.id))"))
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

    // MARK: 无障碍

    func testIconOnlyControlsCarryLabelsAndHelp() throws {
        let detail = try source("LibraryDetail.swift")
        let components = try source("LibraryComponents.swift")
        let inspector = try source("LibraryInspector.swift")
        let list = try source("LibraryList.swift")

        for name in ["inspectorButton"] {
            let button = try XCTUnwrap(body(of: name, in: detail))
            XCTAssertTrue(button.contains("Label("), "\(name) 需要文字标签")
            XCTAssertTrue(button.contains(".help("), "\(name) 需要提示")
            XCTAssertTrue(button.contains(".disabled(") || name == "inspectorButton",
                          "\(name) 在没有选中项时应停用而不是消失")
        }
        XCTAssertTrue(detail.contains(".accessibilityLabel(localizer.t(L.Library.openInDefaultApp))"))
        XCTAssertTrue(components.contains(".accessibilityLabel(localizer.t(L.Library.dismissNotice))"))
        XCTAssertTrue(inspector.contains(".accessibilityLabel(localizer.t(L.Library.removeTag, tag))"))
        XCTAssertTrue(list.contains(".accessibilityValue(accessibilityValue)"), "列表行要把状态和进度读给旁白")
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
