import XCTest

final class MacOSLoginBoundaryTests: XCTestCase {
    /// 回归（"已登录却保存失败"）：保存不再用原始失败 URL 的 host 去校验 jar，
    /// 状态指示与保存共用 Core 里同一个判定。
    func testStatusAndSaveShareTheCoreVerdictInsteadOfMatchingTheFailedURLHost() throws {
        let source = try loginWebViewSource()
        let evaluateBody = try XCTUnwrap(functionBody(prefix: "private func evaluate", in: source))
        let refreshBody = try XCTUnwrap(functionBody(prefix: "private func refreshVerdict", in: source))
        let saveBody = try XCTUnwrap(functionBody(prefix: "private func saveAndComplete", in: source))

        XCTAssertTrue(evaluateBody.contains("CookieSites.exportVerdict(site: site, failedURL: startURL, cookies: cookies)"))
        XCTAssertTrue(refreshBody.contains("evaluate(cookies)"))
        XCTAssertTrue(saveBody.contains("evaluate(cookies)"))
        XCTAssertFalse(source.contains("NetscapeCookieFile.cookieHeader"))
        XCTAssertFalse(source.contains("noUsableCookiesForPage"))
    }

    /// SEC-COOKIE-001：只有判定为 ready 才写 jar，且只写该站点专属文件里属于该站点的 cookie。
    func testJarIsWrittenOnlyWhenReadyAndOnlyToThePerSiteFile() throws {
        let source = try loginWebViewSource()
        let finishBody = try XCTUnwrap(functionBody(prefix: "private func finishSave", in: source))

        XCTAssertEqual(source.components(separatedBy: "NetscapeCookieFile.write").count - 1, 1,
                       "写 jar 只能有一个入口")
        let readyCase = try XCTUnwrap(finishBody.range(of: "case .ready:"))
        let write = try XCTUnwrap(finishBody.range(of: "NetscapeCookieFile.write("))
        let notReadyCase = try XCTUnwrap(finishBody.range(of: "case .signedOut, .empty:"))
        XCTAssertLessThan(readyCase.lowerBound, write.lowerBound)
        XCTAssertLessThan(write.lowerBound, notReadyCase.lowerBound)
        XCTAssertTrue(finishBody.contains("cookies: evaluation.cookies"))
        XCTAssertTrue(finishBody.contains("AppSettings.siteCookieFileURL(jarKey)"))
        let complete = try XCTUnwrap(finishBody.range(of: "onComplete()"))
        XCTAssertLessThan(write.lowerBound, complete.lowerBound, "先写入成功，再通知调用方重试")
        XCTAssertLessThan(complete.lowerBound, notReadyCase.lowerBound, "未登录时绝不回调完成")
    }

    /// 登录后自动保存并完成：监听 cookie 变化，防抖，且不会重复完成。
    func testSignInIsDetectedAutomaticallyAndCompletesOnce() throws {
        let source = try loginWebViewSource()
        let monitorBody = try XCTUnwrap(structBody(named: "final class LoginCookieMonitor", in: source))
        let scheduleBody = try XCTUnwrap(functionBody(prefix: "private func scheduleAutoSave", in: source))
        let saveBody = try XCTUnwrap(functionBody(prefix: "private func saveAndComplete", in: source))
        let finishBody = try XCTUnwrap(functionBody(prefix: "private func finishSave", in: source))
        let endBody = try XCTUnwrap(functionBody(prefix: "private func endMonitoring", in: source))

        XCTAssertTrue(source.contains("WKHTTPCookieStoreObserver"))
        XCTAssertTrue(monitorBody.contains("httpCookieStore.add(self)"))
        XCTAssertTrue(monitorBody.contains("httpCookieStore.remove(self)"))
        XCTAssertTrue(source.contains(".onChange(of: cookieMonitor.changeCount)"))
        XCTAssertTrue(scheduleBody.contains("Task.sleep(nanoseconds: Self.autoSaveQuietNanoseconds)"))
        XCTAssertTrue(scheduleBody.contains("saveAndComplete(userInitiated: false)"))
        XCTAssertTrue(saveBody.contains("guard !isFinished, !isSaving else { return }"))
        XCTAssertTrue(finishBody.contains("guard !isFinished else { return }"))
        XCTAssertTrue(endBody.contains("isFinished = true"))
        XCTAssertTrue(endBody.contains("autoSaveTask?.cancel()"))
    }

    /// 底部栏：取消（Esc）与完成（回车，主按钮）；未登录时点完成给出明确提示而不是旧的误导性报错。
    func testBottomBarOffersCancelAndDoneWithStandardShortcuts() throws {
        let source = try loginWebViewSource()
        let bottomBarBody = try XCTUnwrap(functionBody(prefix: "private var bottomBar", in: source))
        let finishBody = try XCTUnwrap(functionBody(prefix: "private func finishSave", in: source))

        XCTAssertTrue(bottomBarBody.contains("localizer.t(L.Common.cancel)"))
        XCTAssertTrue(bottomBarBody.contains(".keyboardShortcut(.cancelAction)"))
        XCTAssertTrue(bottomBarBody.contains("localizer.t(L.Common.done)"))
        XCTAssertTrue(bottomBarBody.contains(".keyboardShortcut(.defaultAction)"))
        XCTAssertTrue(bottomBarBody.contains(".buttonStyle(.borderedProminent)"))
        XCTAssertTrue(bottomBarBody.contains("saveAndComplete(userInitiated: true)"))
        XCTAssertTrue(finishBody.contains("localizer.t(L.Login.finishSignInFirst)"))
    }

    /// 图标按钮必须有无障碍标签。没有「在浏览器中打开」：下载不读浏览器的登录，
    /// 那个按钮只会把人引到用不上的地方；窗口也不自己打开浏览器。
    func testBrowserControlsAreLabelledAndThereIsNoWayOutToTheBrowser() throws {
        let source = try loginWebViewSource()
        let controlsBody = try XCTUnwrap(functionBody(prefix: "private var browserControls", in: source))

        XCTAssertTrue(controlsBody.contains(".labelStyle(.iconOnly)"))
        for key in ["L.Login.back", "L.Login.reload"] {
            XCTAssertTrue(controlsBody.contains(".accessibilityLabel(localizer.t(\(key)))"), key)
            XCTAssertTrue(controlsBody.contains(".help(localizer.t(\(key)))"), key)
        }
        XCTAssertFalse(source.contains("NSWorkspace.shared.open"))
        XCTAssertFalse(source.contains("L.Login.openInBrowser"))
    }

    /// 状态只在已登录时出现；验证模式只有副标题。
    func testTheStatusIsShownOnlyOnceSignedIn() throws {
        let source = try loginWebViewSource()
        let statusBody = try XCTUnwrap(functionBody(prefix: "private var statusText", in: source))

        XCTAssertTrue(statusBody.contains("guard knownSite != nil, verdict == .ready else { return nil }"))
        XCTAssertTrue(statusBody.contains("localizer.t(L.Login.statusSignedIn)"))
        XCTAssertFalse(source.contains("L.Login.statusSignedOut"))
        XCTAssertFalse(source.contains("L.Login.statusVerify"))
    }

    /// cookie 内容绝不显示、绝不写日志；地址栏只显示 host，不带可能含令牌的路径与查询参数。
    func testCookieContentsAreNeverShownOrLogged() throws {
        let source = try loginWebViewSource()
        let displayBody = try XCTUnwrap(functionBody(prefix: "private static func displayHost", in: source))

        for forbidden in ["print(", "NSLog(", "os_log(", "Logger(", "debugPrint(", "dump("] {
            XCTAssertFalse(source.contains(forbidden), forbidden)
        }
        XCTAssertFalse(source.contains("Text(currentURL)"))
        XCTAssertFalse(source.contains("cookie.value"))
        XCTAssertFalse(source.contains(".value)"))
        XCTAssertTrue(displayBody.contains("components.host"))
        XCTAssertFalse(displayBody.contains("components.path"))
        XCTAssertFalse(displayBody.contains("components.query"))
        XCTAssertFalse(displayBody.contains("components.fragment"))
    }

    /// 关闭登录窗的任何途径都要清掉等待登录的状态；登录完成后重试在等这次登录的任务。
    func testDismissalAlwaysCancelsAndCompletionRetriesWaitingWork() throws {
        let contentView = try source(named: "ContentView.swift")
        let closedBody = try XCTUnwrap(functionBody(prefix: "private func sheetDidChange", in: contentView))
        XCTAssertTrue(closedBody.contains("model.cancelLogin()"))
        XCTAssertFalse(closedBody.contains("model.loginSite = nil"))
        XCTAssertTrue(contentView.contains("onCancel: { model.cancelLogin() }"))

        let viewModel = try source(named: "ViewModel.swift")
        let cancelBody = try XCTUnwrap(functionBody(prefix: "func cancelLogin()", in: viewModel))
        XCTAssertTrue(cancelBody.contains("pendingQueueLoginSite = nil"))

        let completedBody = try XCTUnwrap(functionBody(prefix: "func loginCompleted()", in: viewModel))
        XCTAssertTrue(completedBody.contains("queue.retryFailedNeedingLogin(site: site)"))
        XCTAssertTrue(viewModel.contains("CookieSites.loginSiteIdentifier(site: site, failedURL: loginURL)"),
                      "队列项登录要把站点规范化（youtu.be → youtube.com），写入的 jar 才是下载时读取的那个")
    }

    func testNavigationDelegateMaintainsLoadingStateWithoutReportingCancelledLoads() throws {
        let source = try loginWebViewSource()

        let didStartBody = try XCTUnwrap(
            functionBody(prefix: "func webView(_ webView: WKWebView, didStartProvisionalNavigation", in: source)
        )
        XCTAssertTrue(didStartBody.contains("isLoading.wrappedValue = true"))

        let didFinishBody = try XCTUnwrap(
            functionBody(prefix: "func webView(_ webView: WKWebView, didFinish", in: source)
        )
        XCTAssertTrue(didFinishBody.contains("isLoading.wrappedValue = false"))

        let reportFailureBody = try XCTUnwrap(functionBody(prefix: "private func reportLoadFailure", in: source))
        let clearsLoading = try XCTUnwrap(reportFailureBody.range(of: "isLoading.wrappedValue = false"))
        let checksCancelled = try XCTUnwrap(reportFailureBody.range(of: "NSURLErrorCancelled"))
        XCTAssertLessThan(clearsLoading.lowerBound, checksCancelled.lowerBound)
    }

    private func loginWebViewSource() throws -> String {
        try source(named: "LoginWebView.swift")
    }

    private func source(named fileName: String) throws -> String {
        try String(contentsOf: packageRoot()
            .appendingPathComponent("Sources")
            .appendingPathComponent("Moongate")
            .appendingPathComponent(fileName), encoding: .utf8)
    }

    private func packageRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func functionBody(prefix: String, in source: String) -> String? {
        guard let declaration = source.range(of: prefix) else { return nil }
        guard let openingBrace = source[declaration.lowerBound...].firstIndex(of: "{") else { return nil }

        var depth = 0
        var cursor = openingBrace
        while cursor < source.endIndex {
            switch source[cursor] {
            case "{":
                depth += 1
            case "}":
                depth -= 1
                if depth == 0 {
                    return String(source[openingBrace...cursor])
                }
            default:
                break
            }
            cursor = source.index(after: cursor)
        }
        return nil
    }

    private func structBody(named name: String, in source: String) -> String? {
        functionBody(prefix: name, in: source)
    }
}
