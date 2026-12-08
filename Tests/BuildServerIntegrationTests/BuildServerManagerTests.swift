//===----------------------------------------------------------------------===//
//
// This source file is part of the Swift.org open source project
//
// Copyright (c) 2014 - 2019 Apple Inc. and the Swift project authors
// Licensed under Apache License v2.0 with Runtime Library Exception
//
// See https://swift.org/LICENSE.txt for license information
// See https://swift.org/CONTRIBUTORS.txt for the list of Swift project authors
//
//===----------------------------------------------------------------------===//

@_spi(Testing) import BuildServerIntegration
@_spi(SourceKitLSP) import BuildServerProtocol
@_spi(SourceKitLSP) import LanguageServerProtocol
@_spi(SourceKitLSP) import LanguageServerProtocolExtensions
@_spi(SourceKitLSP) import LanguageServerProtocolTransport
@_spi(SourceKitLSP) import SKLogging
import SKOptions
import SKTestSupport
import SwiftExtensions
import TSCBasic
import ToolchainRegistry
@_spi(SourceKitLSP) import ToolsProtocolsSwiftExtensions
import XCTest

fileprivate actor TestBuildServer: CustomBuildServer {
  let inProgressRequestsTracker = CustomBuildServerInProgressRequestTracker()
  private let connectionToSourceKitLSP: any Connection
  private var buildSettingsByFile: [DocumentURI: TextDocumentSourceKitOptionsResponse] = [:]
  private(set) var sourceKitOptionsRequestCount = 0
  private var targetsWithChangedOptionsOnPrepare: [BuildTargetIdentifier]? = nil

  func setBuildSettings(for uri: DocumentURI, to buildSettings: TextDocumentSourceKitOptionsResponse?) {
    buildSettingsByFile[uri] = buildSettings
    connectionToSourceKitLSP.send(OnBuildTargetDidChangeNotification(changes: nil))
  }

  /// Change the build settings the way preparation does: without notifying SourceKit-LSP, reporting the change in the
  /// next prepare response instead.
  func setBuildSettingsChangedByPreparation(
    for uri: DocumentURI,
    to buildSettings: TextDocumentSourceKitOptionsResponse?,
    targetsWithChangedOptions: [BuildTargetIdentifier]?
  ) {
    buildSettingsByFile[uri] = buildSettings
    targetsWithChangedOptionsOnPrepare = targetsWithChangedOptions
  }

  func prepareTarget(_ request: BuildTargetPrepareRequest) async throws -> BuildTargetPrepareResponse {
    defer { targetsWithChangedOptionsOnPrepare = nil }
    return BuildTargetPrepareResponse(targetsWithChangedOptions: targetsWithChangedOptionsOnPrepare)
  }

  init(projectRoot: URL, connectionToSourceKitLSP: any Connection) {
    self.connectionToSourceKitLSP = connectionToSourceKitLSP
  }

  func buildTargetSourcesRequest(_ request: BuildTargetSourcesRequest) -> BuildTargetSourcesResponse {
    return dummyTargetSourcesResponse(files: buildSettingsByFile.keys)
  }

  func textDocumentSourceKitOptionsRequest(
    _ request: TextDocumentSourceKitOptionsRequest
  ) async throws -> TextDocumentSourceKitOptionsResponse? {
    sourceKitOptionsRequestCount += 1
    return buildSettingsByFile[request.textDocument.uri]
  }
}

fileprivate extension BuildServerManager {
  func fileBuildSettingsChanged(_ changedFiles: Set<DocumentURI>) async {
    handle(OnBuildTargetDidChangeNotification(changes: nil))
  }
}

private func createBuildServerManager(
  mainFilesProvider: some MainFilesProvider
) async throws -> (manager: BuildServerManager, buildServer: TestBuildServer) {
  let dummyPath = URL(fileURLWithPath: "/")
  let testBuildServer = ThreadSafeBox<TestBuildServer?>(initialValue: nil)
  let spec = BuildServerSpec(
    kind: .injected({ projectRoot, connectionToSourceKitLSP in
      assert(testBuildServer.value == nil, "Build server injector hook can only create a single TestBuildServer")
      let buildServer = TestBuildServer(projectRoot: projectRoot, connectionToSourceKitLSP: connectionToSourceKitLSP)
      testBuildServer.withLock { $0 = buildServer }
      return LocalConnection(receiverName: "TestBuildServer", handler: buildServer)
    }),
    projectRoot: dummyPath,
    configPath: dummyPath
  )

  let manager = await BuildServerManager(
    buildServerSpec: spec,
    toolchainRegistry: ToolchainRegistry.forTesting,
    options: SourceKitLSPOptions(),
    connectionToClient: DummyBuildServerManagerConnectionToClient(),
    buildServerHooks: BuildServerHooks(),
    createMainFilesProvider: { _, _ in mainFilesProvider }
  )
  let buildServer = try unwrap(testBuildServer.value)
  return (manager, buildServer)
}

/// A build server that reports the given dependency graph and has no sources.
fileprivate actor DependencyGraphBuildServer: CustomBuildServer {
  let inProgressRequestsTracker = CustomBuildServerInProgressRequestTracker()
  private let dependencies: KeyValuePairs<BuildTargetIdentifier, [BuildTargetIdentifier]>

  init(dependencies: KeyValuePairs<BuildTargetIdentifier, [BuildTargetIdentifier]>) {
    self.dependencies = dependencies
  }

  init(projectRoot: URL, connectionToSourceKitLSP: any Connection) {
    self.init(dependencies: [:])
  }

  func workspaceBuildTargetsRequest(
    _ request: WorkspaceBuildTargetsRequest
  ) async throws -> WorkspaceBuildTargetsResponse {
    return WorkspaceBuildTargetsResponse(
      targets: dependencies.map { (id, dependencies) in
        BuildTarget(id: id, capabilities: BuildTargetCapabilities(), languageIds: [], dependencies: dependencies)
      }
    )
  }

  func buildTargetSourcesRequest(_ request: BuildTargetSourcesRequest) -> BuildTargetSourcesResponse {
    return BuildTargetSourcesResponse(items: [])
  }

  func textDocumentSourceKitOptionsRequest(
    _ request: TextDocumentSourceKitOptionsRequest
  ) async throws -> TextDocumentSourceKitOptionsResponse? {
    return nil
  }
}

private func createBuildServerManager(
  dependencies: KeyValuePairs<BuildTargetIdentifier, [BuildTargetIdentifier]>
) async -> BuildServerManager {
  let dummyPath = URL(fileURLWithPath: "/")
  let spec = BuildServerSpec(
    kind: .injected({ _, _ in
      LocalConnection(
        receiverName: "DependencyGraphBuildServer",
        handler: DependencyGraphBuildServer(dependencies: dependencies)
      )
    }),
    projectRoot: dummyPath,
    configPath: dummyPath
  )
  return await BuildServerManager(
    buildServerSpec: spec,
    toolchainRegistry: ToolchainRegistry.forTesting,
    options: SourceKitLSPOptions(),
    connectionToClient: DummyBuildServerManagerConnectionToClient(),
    buildServerHooks: BuildServerHooks(),
    createMainFilesProvider: { _, _ in nil }
  )
}

private func target(_ name: String) -> BuildTargetIdentifier {
  return BuildTargetIdentifier(uri: try! URI(string: "test://\(name)"))
}

final class BuildServerManagerTests: SourceKitLSPTestCase {
  func testTargetsSortedForIndexingContainEachTargetOnce() async throws {
    let topLevelA = target("topLevelA")
    let topLevelB = target("topLevelB")
    let shared = target("shared")
    let manager = await createBuildServerManager(dependencies: [
      topLevelA: [shared],
      topLevelB: [shared],
      shared: [],
    ])

    let sortedTargets = try await manager.targetsSortedForIndexing([shared, topLevelA, topLevelB])
    XCTAssertEqual(sortedTargets, [topLevelA, shared, topLevelB])
  }

  func testDependencyCycleTerminates() async throws {
    // `a` and `b` form a cycle. `c` is a dependency of a target in the cycle.
    let root = target("root")
    let a = target("a")
    let b = target("b")
    let c = target("c")
    let manager = await createBuildServerManager(dependencies: [
      root: [a],
      a: [c, b],
      b: [a],
      c: [],
    ])

    // Use a timeout so that an infinite loop fails the test instead of hanging it.
    let sortedTargets = try await withTimeout(defaultTimeoutDuration) {
      try await manager.targetsSortedForIndexing([root, a, b, c])
    }
    // The cycle is broken at `a`, so `root` is indexed first and `a`'s dependencies `b` and `c` come after it.
    XCTAssertEqual(sortedTargets, [root, a, b, c])

    let dependents = try await withTimeout(defaultTimeoutDuration) {
      await manager.targets(dependingOn: [c])
    }
    XCTAssertEqual(Set(dependents), [root, a, b])
  }

  func testMainFiles() async throws {
    let a = try DocumentURI(string: "bsm:a")
    let b = try DocumentURI(string: "bsm:b")
    let c = try DocumentURI(string: "bsm:c")
    let d = try DocumentURI(string: "bsm:d")

    let mainFiles = ManualMainFilesProvider(
      [
        a: [c],
        b: [c, d],
        c: [c],
        d: [d],
      ]
    )

    let (manager, _) = try await createBuildServerManager(mainFilesProvider: mainFiles)

    await assertEqual(manager.cachedMainFile(for: a), nil)
    await assertEqual(manager.cachedMainFile(for: b), nil)
    await assertEqual(manager.cachedMainFile(for: c), nil)
    await assertEqual(manager.cachedMainFile(for: d), nil)

    await manager.registerForChangeNotifications(for: a, language: .c)
    await manager.registerForChangeNotifications(for: b, language: .c)
    await manager.registerForChangeNotifications(for: c, language: .c)
    await manager.registerForChangeNotifications(for: d, language: .c)
    await assertEqual(manager.cachedMainFile(for: a), c)
    let bMain = await manager.cachedMainFile(for: b)
    assertContains([c, d], bMain)
    await assertEqual(manager.cachedMainFile(for: c), c)
    await assertEqual(manager.cachedMainFile(for: d), d)

    await mainFiles.updateMainFiles(for: a, to: [a])
    await mainFiles.updateMainFiles(for: b, to: [c, d, a])

    await assertEqual(manager.cachedMainFile(for: a), c)
    await assertEqual(manager.cachedMainFile(for: b), bMain)
    await assertEqual(manager.cachedMainFile(for: c), c)
    await assertEqual(manager.cachedMainFile(for: d), d)

    await manager.mainFilesChanged()

    await assertEqual(manager.cachedMainFile(for: a), a)
    await assertEqual(manager.cachedMainFile(for: b), a)
    await assertEqual(manager.cachedMainFile(for: c), c)
    await assertEqual(manager.cachedMainFile(for: d), d)

    await manager.unregisterForChangeNotifications(for: a)
    await assertEqual(manager.cachedMainFile(for: a), nil)
    await assertEqual(manager.cachedMainFile(for: b), a)
    await assertEqual(manager.cachedMainFile(for: c), c)
    await assertEqual(manager.cachedMainFile(for: d), d)

    await manager.unregisterForChangeNotifications(for: b)
    await manager.mainFilesChanged()
    await manager.unregisterForChangeNotifications(for: c)
    await manager.unregisterForChangeNotifications(for: d)
    await assertEqual(manager.cachedMainFile(for: a), nil)
    await assertEqual(manager.cachedMainFile(for: b), nil)
    await assertEqual(manager.cachedMainFile(for: c), nil)
    await assertEqual(manager.cachedMainFile(for: d), nil)
  }

  func testChangeOfFileForBuildSettingsIsReported() async throws {
    let header = DocumentURI(filePath: "/lib.h", isDirectory: false)
    let otherSource = DocumentURI(filePath: "/a.c", isDirectory: false)
    let source = DocumentURI(filePath: "/lib.c", isDirectory: false)
    let mainFiles = ManualMainFilesProvider([header: [otherSource], otherSource: [otherSource], source: [source]])
    let (manager, _) = try await createBuildServerManager(mainFilesProvider: mainFiles)
    let delegate = await RecordingDelegate(manager)

    await manager.registerForChangeNotifications(for: header, language: .c)
    await assertEqual(manager.cachedMainFile(for: header), otherSource)

    // `lib.c` starts including the header. `a.c`, which sorts first, still includes it too.
    await mainFiles.updateMainFiles(for: header, to: [otherSource, source])
    await manager.mainFilesChanged()

    await assertEqual(manager.cachedMainFile(for: header), source)
    let changedFiles = await delegate.fileBuildSettingsChangedFiles
    XCTAssert(changedFiles.contains(header))
  }

  func testCachedCompilerArgumentsShareStringStorage() async throws {
    let a = try DocumentURI(string: "bsm:a.swift")
    let b = try DocumentURI(string: "bsm:b.swift")
    let (manager, buildServer) = try await createBuildServerManager(mainFilesProvider: ManualMainFilesProvider([:]))

    // Create a separate string with its own storage for each file, as decoding a build server response would.
    func sharedArgument() -> String {
      return String(decoding: Array("-I/path/to/a/directory/that/is/shared/by/all/files".utf8), as: UTF8.self)
    }
    await buildServer.setBuildSettings(
      for: a,
      to: TextDocumentSourceKitOptionsResponse(compilerArguments: [sharedArgument(), "a.swift"])
    )
    await buildServer.setBuildSettings(
      for: b,
      to: TextDocumentSourceKitOptionsResponse(compilerArguments: [sharedArgument(), "b.swift"])
    )
    await manager.waitForUpToDateBuildGraph()

    func storageOfSharedArgument(in document: DocumentURI) async throws -> UnsafeRawPointer? {
      let settings = await manager.buildSettings(
        for: document,
        in: .dummy,
        language: .swift,
        fallbackAfterTimeout: false
      )
      let argument = try XCTUnwrap(settings?.compilerArguments.first { $0 == sharedArgument() })
      return argument.utf8.withContiguousStorageIfAvailable { UnsafeRawPointer($0.baseAddress) } ?? nil
    }
    let storageInA = try await storageOfSharedArgument(in: a)
    let storageInB = try await storageOfSharedArgument(in: b)
    XCTAssertNotNil(storageInA)
    XCTAssertEqual(storageInA, storageInB)
  }

  func testSettingsMainFile() async throws {
    let a = try DocumentURI(string: "bsm:a.swift")
    let mainFiles = ManualMainFilesProvider([a: [a]])

    let (manager, buildServer) = try await createBuildServerManager(mainFilesProvider: mainFiles)

    let del = await BSMDelegate(manager)

    await buildServer.setBuildSettings(for: a, to: TextDocumentSourceKitOptionsResponse(compilerArguments: ["x"]))
    // Wait for the new build settings to settle before registering for change notifications
    await manager.waitForUpToDateBuildGraph()
    await manager.registerForChangeNotifications(for: a, language: .swift)
    assertEqual(
      await manager.buildSettingsInferredFromMainFile(for: a, language: .swift, fallbackAfterTimeout: false)?
        .compilerArguments.first,
      "x"
    )

    let changed = expectation(description: "changed settings")
    await del.setExpected([
      (a, .swift, fallbackBuildSettings(for: a, language: .swift, options: .init()), changed)
    ])
    await buildServer.setBuildSettings(for: a, to: nil)
    try await fulfillmentOfOrThrow(changed)
  }

  func testPrepareInvalidatesOptionsOfTargetsWithChangedOptions() async throws {
    let a = try DocumentURI(string: "bsm:a.swift")
    let (manager, buildServer) = try await createBuildServerManager(mainFilesProvider: ManualMainFilesProvider([:]))
    await buildServer.setBuildSettings(for: a, to: TextDocumentSourceKitOptionsResponse(compilerArguments: ["old"]))
    await manager.waitForUpToDateBuildGraph()
    let target = try await unwrap(manager.canonicalTarget(for: a))

    func firstCompilerArgument() async -> String? {
      await manager.buildSettings(for: a, in: target, language: .swift, fallbackAfterTimeout: false)?.compilerArguments
        .first
    }

    assertEqual(await firstCompilerArgument(), "old")
    let requestCount = await buildServer.sourceKitOptionsRequestCount

    // Preparation that reports no changed options keeps the cached options.
    await buildServer.setBuildSettingsChangedByPreparation(
      for: a,
      to: TextDocumentSourceKitOptionsResponse(compilerArguments: ["new"]),
      targetsWithChangedOptions: nil
    )
    _ = try await manager.prepare(targets: [target])
    assertEqual(await firstCompilerArgument(), "old")
    assertEqual(await buildServer.sourceKitOptionsRequestCount, requestCount)

    // Preparation that reports the target's options as changed invalidates them before `prepare` returns.
    await buildServer.setBuildSettingsChangedByPreparation(
      for: a,
      to: TextDocumentSourceKitOptionsResponse(compilerArguments: ["new"]),
      targetsWithChangedOptions: [target]
    )
    _ = try await manager.prepare(targets: [target])
    assertEqual(await firstCompilerArgument(), "new")
    assertEqual(await buildServer.sourceKitOptionsRequestCount, requestCount + 1)
  }

  func testSettingsMainFileInitialNil() async throws {
    let a = try DocumentURI(string: "bsm:a.swift")
    let mainFiles = ManualMainFilesProvider([a: [a]])

    let (manager, buildServer) = try await createBuildServerManager(mainFilesProvider: mainFiles)

    let del = await BSMDelegate(manager)
    await manager.registerForChangeNotifications(for: a, language: .swift)

    let changed = expectation(description: "changed settings")
    await del.setExpected([(a, .swift, FileBuildSettings(compilerArguments: ["x"], language: .swift), changed)])
    await buildServer.setBuildSettings(for: a, to: TextDocumentSourceKitOptionsResponse(compilerArguments: ["x"]))
    try await fulfillmentOfOrThrow(changed)
  }

  func testSettingsMainFileWithFallback() async throws {
    let a = try DocumentURI(string: "bsm:a.swift")
    let mainFiles = ManualMainFilesProvider([a: [a]])

    let (manager, buildServer) = try await createBuildServerManager(mainFilesProvider: mainFiles)

    let del = await BSMDelegate(manager)
    let fallbackSettings = fallbackBuildSettings(for: a, language: .swift, options: .init())
    await manager.registerForChangeNotifications(for: a, language: .swift)
    assertEqual(
      await manager.buildSettingsInferredFromMainFile(for: a, language: .swift, fallbackAfterTimeout: false),
      fallbackSettings
    )

    let changed = expectation(description: "changed settings")
    await del.setExpected([
      (a, .swift, FileBuildSettings(compilerArguments: ["non-fallback", "args"], language: .swift), changed)
    ])
    await buildServer.setBuildSettings(
      for: a,
      to: TextDocumentSourceKitOptionsResponse(compilerArguments: ["non-fallback", "args"])
    )
    try await fulfillmentOfOrThrow(changed)

    let revert = expectation(description: "revert to fallback settings")
    await del.setExpected([(a, .swift, fallbackSettings, revert)])
    await buildServer.setBuildSettings(for: a, to: nil)
    try await fulfillmentOfOrThrow(revert)
  }

  func testSettingsHeaderChangeMainFile() async throws {
    let h = try DocumentURI(string: "bsm:header.h")
    let cpp1 = try DocumentURI(string: "bsm:main.cpp")
    let cpp2 = try DocumentURI(string: "bsm:other.cpp")
    let mainFiles = ManualMainFilesProvider(
      [
        h: [cpp1],
        cpp1: [cpp1],
        cpp2: [cpp2],
      ]
    )

    let (manager, buildServer) = try await createBuildServerManager(mainFilesProvider: mainFiles)

    let del = await BSMDelegate(manager)

    await buildServer.setBuildSettings(
      for: cpp1,
      to: TextDocumentSourceKitOptionsResponse(compilerArguments: ["C++ 1"])
    )
    await buildServer.setBuildSettings(
      for: cpp2,
      to: TextDocumentSourceKitOptionsResponse(compilerArguments: ["C++ 2"])
    )

    // Wait for the new build settings to settle before registering for change notifications
    await manager.waitForUpToDateBuildGraph()
    await manager.registerForChangeNotifications(for: h, language: .c)
    assertEqual(
      await manager.buildSettingsInferredFromMainFile(for: h, language: .c, fallbackAfterTimeout: false)?
        .compilerArguments.first,
      "C++ 1"
    )

    await mainFiles.updateMainFiles(for: h, to: [cpp2])

    let changed = expectation(description: "changed settings to cpp2")
    await del.setExpected([(h, .c, FileBuildSettings(compilerArguments: ["C++ 2"], language: .c), changed)])
    await manager.mainFilesChanged()
    try await fulfillmentOfOrThrow(changed)

    let changed2 = expectation(description: "still cpp2, no update")
    changed2.isInverted = true
    await del.setExpected([(h, .c, nil, changed2)])
    await manager.mainFilesChanged()
    try await fulfillmentOfOrThrow(changed2, timeout: 1)

    await mainFiles.updateMainFiles(for: h, to: [cpp1, cpp2])

    let changed3 = expectation(description: "added lexicographically earlier main file")
    await del.setExpected([(h, .c, FileBuildSettings(compilerArguments: ["C++ 1"], language: .c), changed3)])
    await manager.mainFilesChanged()
    try await fulfillmentOfOrThrow(changed3, timeout: 1)

    await mainFiles.updateMainFiles(for: h, to: [])

    let changed4 = expectation(description: "changed settings to []")
    await del.setExpected([
      (h, .c, fallbackBuildSettings(for: h, language: .cpp, options: .init()), changed4)
    ])
    await manager.mainFilesChanged()
    try await fulfillmentOfOrThrow(changed4)
  }

  func testSettingsOneMainTwoHeader() async throws {
    let h1 = try DocumentURI(string: "bsm:header1.h")
    let h2 = try DocumentURI(string: "bsm:header2.h")
    let cpp = try DocumentURI(string: "bsm:main.cpp")
    let mainFiles = ManualMainFilesProvider(
      [
        h1: [cpp],
        h2: [cpp],
      ]
    )

    let (manager, buildServer) = try await createBuildServerManager(mainFilesProvider: mainFiles)

    let del = await BSMDelegate(manager)

    let cppArg = "C++ Main File"
    await buildServer.setBuildSettings(
      for: cpp,
      to: TextDocumentSourceKitOptionsResponse(compilerArguments: [cppArg, cpp.pseudoPath])
    )

    // Wait for the new build settings to settle before registering for change notifications
    await manager.waitForUpToDateBuildGraph()

    await manager.registerForChangeNotifications(for: h1, language: .c)
    await manager.registerForChangeNotifications(for: h2, language: .c)

    assertEqual(
      await manager.buildSettingsInferredFromMainFile(for: h1, language: .c, fallbackAfterTimeout: false)?
        .compilerArguments.prefix(3),
      ["-xc++", cppArg, h1.pseudoPath]
    )
    assertEqual(
      await manager.buildSettingsInferredFromMainFile(for: h2, language: .c, fallbackAfterTimeout: false)?
        .compilerArguments.prefix(3),
      ["-xc++", cppArg, h2.pseudoPath]
    )

    let newCppArg = "New C++ Main File"
    let changed1 = expectation(description: "initial settings h1 via cpp")
    let changed2 = expectation(description: "initial settings h2 via cpp")
    let newArgsH1 = FileBuildSettings(compilerArguments: ["-xc++", newCppArg, h1.pseudoPath], language: .c)
    let newArgsH2 = FileBuildSettings(compilerArguments: ["-xc++", newCppArg, h2.pseudoPath], language: .c)
    await del.setExpected([
      (h1, .c, newArgsH1, changed1),
      (h2, .c, newArgsH2, changed2),
    ])
    await buildServer.setBuildSettings(
      for: cpp,
      to: TextDocumentSourceKitOptionsResponse(compilerArguments: [newCppArg, cpp.pseudoPath])
    )
    try await fulfillmentOfOrThrow(changed1, changed2)
  }
}

// MARK: Helper Classes for Testing

/// A `BuildServerManagerDelegate` that records the files whose build settings changed.
private actor RecordingDelegate: BuildServerManagerDelegate {
  var fileBuildSettingsChangedFiles: Set<DocumentURI> = []

  init(_ manager: BuildServerManager) async {
    await manager.setDelegate(self)
  }

  func fileBuildSettingsChanged(_ changedFiles: Set<DocumentURI>) async {
    fileBuildSettingsChangedFiles.formUnion(changedFiles)
  }

  func filesDependenciesUpdated(_ changedFiles: Set<DocumentURI>) async {}

  func buildTargetsChanged(_ changedTargets: Set<BuildTargetIdentifier>?) async {}
}

/// A simple `MainFilesProvider` that wraps a dictionary, for testing.
private final actor ManualMainFilesProvider: MainFilesProvider {
  private var mainFiles: [DocumentURI: Set<DocumentURI>]

  init(_ mainFiles: [DocumentURI: Set<DocumentURI>]) {
    self.mainFiles = mainFiles
  }

  func updateMainFiles(for file: DocumentURI, to mainFiles: Set<DocumentURI>) async {
    self.mainFiles[file] = mainFiles
  }

  func mainFiles(containing file: DocumentURI, crossLanguage: Bool) -> Set<DocumentURI> {
    if let result = mainFiles[file] {
      return result
    }
    return Set()
  }
}

/// A `BuildServerMangerDelegate` setup for testing.
private actor BSMDelegate: BuildServerManagerDelegate {
  func watchFiles(_ fileWatchers: [LanguageServerProtocol.FileSystemWatcher]) async {}

  fileprivate typealias ExpectedBuildSettingChangedCall = (
    uri: DocumentURI, language: Language, settings: FileBuildSettings?, expectation: XCTestExpectation,
    file: StaticString, line: UInt
  )
  fileprivate typealias ExpectedDependenciesUpdatedCall = (
    uri: DocumentURI, expectation: XCTestExpectation, file: StaticString, line: UInt
  )

  unowned let manager: BuildServerManager
  var expected: [ExpectedBuildSettingChangedCall] = []

  /// - Note: Needed to set `expected` outside of the actor's isolation context.
  func setExpected(
    _ expected: [(uri: DocumentURI, language: Language, settings: FileBuildSettings?, expectation: XCTestExpectation)],
    file: StaticString = #filePath,
    line: UInt = #line
  ) {
    self.expected = expected.map { ($0.uri, $0.language, $0.settings, $0.expectation, file, line) }
  }

  init(_ manager: BuildServerManager) async {
    self.manager = manager
    await manager.setDelegate(self)
  }

  func fileBuildSettingsChanged(_ changedFiles: Set<DocumentURI>) async {
    for uri in changedFiles {
      guard let expectedIndex = expected.firstIndex(where: { $0.uri == uri }) else {
        XCTFail("unexpected settings change for \(uri)")
        continue
      }
      let expected = expected[expectedIndex]
      self.expected.remove(at: expectedIndex)

      XCTAssertEqual(uri, expected.uri, file: expected.file, line: expected.line)
      let settings = await manager.buildSettingsInferredFromMainFile(
        for: uri,
        language: expected.language,
        fallbackAfterTimeout: false
      )

      if let expectedSettings = expected.settings {
        let actualArgs = settings?.compilerArguments.prefix(expectedSettings.compilerArguments.count)
        XCTAssertEqual(
          actualArgs,
          ArraySlice(expectedSettings.compilerArguments),
          file: expected.file,
          line: expected.line
        )
        XCTAssertEqual(
          settings?.workingDirectory,
          expectedSettings.workingDirectory,
          file: expected.file,
          line: expected.line
        )
        XCTAssertEqual(settings?.isFallback, expectedSettings.isFallback, file: expected.file, line: expected.line)
      } else {
        XCTAssertNil(settings, file: expected.file, line: expected.line)
      }

      expected.expectation.fulfill()
    }
  }

  func filesDependenciesUpdated(_ changedFiles: Set<DocumentURI>) {}

  func buildTargetsChanged(_ changedTargets: Set<BuildTargetIdentifier>?) async {}

  var clientSupportsWorkDoneProgress: Bool { false }

  nonisolated func sendNotificationToClient(_ notification: some NotificationType) {}

  func sendRequestToClient<R: RequestType>(_ request: R) async throws -> R.Response {
    throw ResponseError.methodNotFound(R.method)
  }

  func waitUntilInitialized() async {}
}
