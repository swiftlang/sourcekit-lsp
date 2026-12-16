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

@_spi(SourceKitLSP) import LanguageServerProtocol
import SKTestSupport
import XCTest

/// Index-based requests report a header's declarations at their current positions, even if some units still
/// reference a record for an earlier version of the header.
final class StaleHeaderRecordTests: SourceKitLSPTestCase {
  private struct ProjectWithStaleHeaderRecord {
    let project: SwiftPMTestProject
    let headerURI: DocumentURI
    let headerPositions: DocumentPositions
    let headerText: String
    let callerURI: DocumentURI
    let callerPositions: DocumentPositions
  }

  /// Indexes `A.c` and `B.c`, then moves the declarations in the `Header.h` they include down two lines.
  ///
  /// Only one main file is re-indexed for a header change, so `B.c`'s unit keeps the record for the earlier
  /// `Header.h`, whose occurrences sort before the current ones.
  private func makeProjectWithStaleHeaderRecord() async throws -> ProjectWithStaleHeaderRecord {
    let project = try await SwiftPMTestProject(
      files: [
        "MyLibrary/include/Header.h": """
        void myFunc(void);
        void definedFunc(void);
        static inline void callFuncs(void) { myFunc(); definedFunc(); }
        """,
        "MyLibrary/A.c": """
        #include "Header.h"
        void caller(void) { 1️⃣myFunc(); }
        void 2️⃣definedFunc(void) {}
        """,
        "MyLibrary/B.c": """
        #include "Header.h"
        """,
      ],
      enableBackgroundIndexing: true
    )
    let headerURI = try project.uri(for: "Header.h")
    let markedHeader = """


      void 1️⃣myFunc(void);
      void definedFunc(void);
      static inline void callFuncs(void) { 2️⃣myFunc(); definedFunc(); }
      """
    let headerPositions = DocumentPositions(markedText: markedHeader)
    let headerText = extractMarkers(markedHeader).textWithoutMarkers
    try await headerText.writeWithRetry(to: XCTUnwrap(headerURI.fileURL))
    project.testClient.send(DidChangeWatchedFilesNotification(changes: [FileEvent(uri: headerURI, type: .changed)]))
    try await project.testClient.send(SynchronizeRequest(index: true))

    let (callerURI, callerPositions) = try project.openDocument("A.c")
    return ProjectWithStaleHeaderRecord(
      project: project,
      headerURI: headerURI,
      headerPositions: headerPositions,
      headerText: headerText,
      callerURI: callerURI,
      callerPositions: callerPositions
    )
  }

  func testDefinitionOmitsStaleHeaderLocations() async throws {
    let setup = try await makeProjectWithStaleHeaderRecord()
    let response = try await setup.project.testClient.send(
      DefinitionRequest(
        textDocument: TextDocumentIdentifier(setup.callerURI),
        position: setup.callerPositions["1️⃣"]
      )
    )
    XCTAssertEqual(
      response,
      .locations([Location(uri: setup.headerURI, range: Range(setup.headerPositions["1️⃣"]))])
    )
  }

  func testReferencesOmitStaleHeaderLocations() async throws {
    let setup = try await makeProjectWithStaleHeaderRecord()
    let response = try await setup.project.testClient.send(
      ReferencesRequest(
        textDocument: TextDocumentIdentifier(setup.callerURI),
        position: setup.callerPositions["1️⃣"],
        context: ReferencesContext(includeDeclaration: true)
      )
    )
    XCTAssertEqual(
      Set(response),
      [
        Location(uri: setup.headerURI, range: Range(setup.headerPositions["1️⃣"])),
        Location(uri: setup.headerURI, range: Range(setup.headerPositions["2️⃣"])),
        Location(uri: setup.callerURI, range: Range(setup.callerPositions["1️⃣"])),
      ]
    )
  }

  func testCallHierarchyItemUsesCurrentHeaderLocation() async throws {
    let setup = try await makeProjectWithStaleHeaderRecord()
    let items = try await setup.project.testClient.send(
      CallHierarchyPrepareRequest(
        textDocument: TextDocumentIdentifier(setup.callerURI),
        position: setup.callerPositions["1️⃣"]
      )
    )
    let item = try XCTUnwrap(items?.first)
    XCTAssertEqual(items?.count, 1)
    XCTAssertEqual(item.uri, setup.headerURI)
    XCTAssertEqual(item.selectionRange.lowerBound, setup.headerPositions["1️⃣"])
  }

  func testRenameEditsOnlyCurrentHeaderLocations() async throws {
    let setup = try await makeProjectWithStaleHeaderRecord()
    let edit = try await setup.project.testClient.send(
      RenameRequest(
        textDocument: TextDocumentIdentifier(setup.callerURI),
        position: setup.callerPositions["2️⃣"],
        newName: "renamed"
      )
    )
    let headerEdits = try XCTUnwrap(edit?.changes?[setup.headerURI])
    XCTAssertEqual(
      apply(edits: headerEdits, to: setup.headerText),
      """


      void myFunc(void);
      void renamed(void);
      static inline void callFuncs(void) { myFunc(); renamed(); }
      """
    )
  }
}
