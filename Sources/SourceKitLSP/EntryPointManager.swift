//===----------------------------------------------------------------------===//
//
// This source file is part of the Swift.org open source project
//
// Copyright (c) 2014 - 2026 Apple Inc. and the Swift project authors
// Licensed under Apache License v2.0 with Runtime Library Exception
//
// See https://swift.org/LICENSE.txt for license information
// See https://swift.org/CONTRIBUTORS.txt for the list of Swift project authors
//
//===----------------------------------------------------------------------===//

import BuildServerIntegration
import LanguageServerProtocol
import SKUtilities
@_spi(SourceKitLSP) import ToolsProtocolsSwiftExtensions

/// Manages discovered tests and playgrounds.
actor EntryPointManager {
  weak let sourceKitLSPServer: SourceKitLSPServer?

  // Implicitly-unwrapped because initializing it requires capturing `self`.
  private nonisolated(unsafe) var refreshDebouncer: Debouncer<Void>!

  /// The task performing refreshes, if a refresh is in progress.
  private var currentRefreshTask: Task<Void, Never>?

  /// Whether a refresh was requested while `currentRefreshTask` was running.
  private var needsAnotherRefresh = false

  /// `nil` means every workspace needs refreshing. Otherwise this contains the workspaces dirtied by file changes.
  private var pendingWorkspaceRefresh: Set<ObjectIdentifier>? = []

  // Keep track of workspace identity without retaining closed workspaces.
  private var cachedWorkspaces: [WeakWorkspace] = []
  private var testsByWorkspace: [ObjectIdentifier: [AnnotatedTestItem]] = [:]
  private var playgroundsByWorkspace: [ObjectIdentifier: [Playground]] = [:]

  // Collected entry points in the workspaces.
  private(set) var latestWorkspaceTests: [TestItem] = []
  private(set) var latestPlaygrounds: [Playground] = []

  // Callback functions when the list has changed. Non-nil means the client wants that entry point kind.
  var onWorkspaceTestsChanged: (() -> Void)? = nil
  var onWorkspacePlaygroundsChanged: (() -> Void)? = nil

  init(sourceKitLSPServer: SourceKitLSPServer) {
    self.sourceKitLSPServer = sourceKitLSPServer
    self.refreshDebouncer = nil
    self.refreshDebouncer = Debouncer(debounceDuration: .seconds(2)) { [weak self] in
      await self?.refreshImpl()
    }
  }

  /// Sets up the callbacks for each entry point kind.
  /// If `nil`, the entry point of the kind will not be monitored.
  func setCallbacks(
    onWorkspaceTestsChanged: (() -> Void)?,
    onWorkspacePlaygroundsChanged: (() -> Void)?,
  ) {
    self.onWorkspaceTestsChanged = onWorkspaceTestsChanged
    self.onWorkspacePlaygroundsChanged = onWorkspacePlaygroundsChanged
  }

  /// Schedules a new refresh of the cached entry point lists.
  ///
  /// - Parameters:
  ///   - workspaces: The affected workspaces, or `nil` to refresh every workspace.
  ///   - debounce: If `true`, the refresh is debounced to coalesce rapid successive refresh requests,
  ///     such as when multiple index changes arrive in quick succession. If `false` (default), the
  ///     refresh starts immediately.
  func refresh(only workspaces: [Workspace]? = nil, debounce: Bool = false) async {
    guard onWorkspaceTestsChanged != nil || onWorkspacePlaygroundsChanged != nil else {
      // If there's no listener, no need to scan things.
      return
    }

    if let workspaces {
      pendingWorkspaceRefresh?.formUnion(workspaces.map { ObjectIdentifier($0) })
    } else {
      pendingWorkspaceRefresh = nil
    }

    await refreshDebouncer.scheduleCall()
    if !debounce {
      await refreshDebouncer.flush()
    }
  }

  func waitForPendingRefreshes() async {
    await refreshDebouncer.flush()
    while let currentRefreshTask {
      await currentRefreshTask.value
    }
  }

  private func refreshImpl() {
    guard currentRefreshTask == nil else {
      // The in-progress refresh might miss the latest changes. Refresh again once it finishes instead of cancelling it,
      // so that refreshes don't run concurrently and a steady stream of changes can't keep every refresh from finishing.
      needsAnotherRefresh = true
      return
    }
    currentRefreshTask = Task { [weak self] in
      await self?.runRefreshes()
    }
  }

  private func runRefreshes() async {
    repeat {
      needsAnotherRefresh = false
      let scope = pendingWorkspaceRefresh
      pendingWorkspaceRefresh = []
      let workspaces = await sourceKitLSPServer?.workspaces ?? []

      let selectedWorkspaces: [Workspace]
      if !workspaces.elementsEqual(cachedWorkspaces, by: { $0 === $1.value }) {
        cachedWorkspaces = workspaces.map { WeakWorkspace($0) }
        testsByWorkspace = [:]
        playgroundsByWorkspace = [:]
        selectedWorkspaces = workspaces
      } else if let scope {
        selectedWorkspaces = workspaces.filter { scope.contains(ObjectIdentifier($0)) }
      } else {
        selectedWorkspaces = workspaces
      }

      async let testsTask: Void = self.refreshTestsImpl(scanning: selectedWorkspaces, allWorkspaces: workspaces)
      async let playgroundsTask: Void = self.refreshPlaygroundsImpl(
        scanning: selectedWorkspaces,
        allWorkspaces: workspaces
      )
      _ = await (testsTask, playgroundsTask)

      let latestWorkspaces = await sourceKitLSPServer?.workspaces ?? []
      if !latestWorkspaces.elementsEqual(workspaces, by: { $0 === $1 }) {
        pendingWorkspaceRefresh = nil
        needsAnotherRefresh = true
      }
    } while needsAnotherRefresh
    currentRefreshTask = nil
  }

  private func refreshTestsImpl(scanning workspaces: [Workspace], allWorkspaces: [Workspace]) async {
    guard let onWorkspaceTestsChanged, let sourceKitLSPServer else {
      // 'onWorkspaceTestsChanged == nil' means the client is not interested in 'workspace/tests/refresh' request.
      return
    }
    let changedDocuments = await sourceKitLSPServer.takeChangedTestDocuments()
    var selected = Set(workspaces.map { ObjectIdentifier($0) })
    for uri in changedDocuments {
      if selected.count == allWorkspaces.count { break }
      var foundOwner = false
      for workspace in allWorkspaces {
        if await workspace.buildServerManager.sourceFileInfo(for: uri) != nil {
          selected.insert(ObjectIdentifier(workspace))
          foundOwner = true
        }
      }
      if !foundOwner {
        selected = Set(allWorkspaces.map { ObjectIdentifier($0) })
        break
      }
    }
    // A missing entry represents a failed scan. Retry it only when another refresh is requested.
    let toScan = allWorkspaces.filter {
      selected.contains(ObjectIdentifier($0)) || testsByWorkspace[ObjectIdentifier($0)] == nil
    }
    let discovery = TestDiscovery(sourceKitLSPServer: sourceKitLSPServer)
    let results = await toScan.concurrentMap { await discovery.workspaceTests(in: $0) }
    for (workspace, result) in zip(toScan, results) {
      testsByWorkspace[ObjectIdentifier(workspace)] = result
    }
    let newTests = TestDiscovery.finalizeWorkspaceTests(
      allWorkspaces.flatMap { testsByWorkspace[ObjectIdentifier($0)] ?? [] }
    )
    if newTests != latestWorkspaceTests {
      self.latestWorkspaceTests = newTests
      onWorkspaceTestsChanged()
    }
  }

  private func refreshPlaygroundsImpl(scanning workspaces: [Workspace], allWorkspaces: [Workspace]) async {
    guard let onWorkspacePlaygroundsChanged, let sourceKitLSPServer else {
      return
    }
    let discovery = PlaygroundDiscovery(sourceKitLSPServer: sourceKitLSPServer)
    let results = await workspaces.concurrentMap { await discovery.playgrounds(in: $0) }
    for (workspace, result) in zip(workspaces, results) {
      playgroundsByWorkspace[ObjectIdentifier(workspace)] = result
    }
    let newPlaygrounds = PlaygroundDiscovery.finalizeWorkspacePlaygrounds(
      allWorkspaces.flatMap { playgroundsByWorkspace[ObjectIdentifier($0)] ?? [] }
    )
    if newPlaygrounds != latestPlaygrounds {
      self.latestPlaygrounds = newPlaygrounds
      onWorkspacePlaygroundsChanged()
    }
  }
}
