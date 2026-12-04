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
@_spi(SourceKitLSP) import ToolsProtocolsSwiftExtensions
import XCTest

final class SynthesizedExtensionMemberTests: SourceKitLSPTestCase {
  /// A public protocol extension member reached through a conforming type is found in the index although cursor info
  /// identifies it with a `::SYNTHESIZED::` USR.
  func testIndexLookupsOfMemberReachedThroughConformingType() async throws {
    let project = try await SwiftPMTestProject(
      files: [
        "Greeter.swift": """
        public protocol Greeter {}
        extension Greeter {
          public func 1️⃣greet() {}
        }
        public struct Person: Greeter {
          public init() {}
        }
        """,
        "Use.swift": """
        func use() {
          Person().2️⃣greet()
        }
        """,
      ],
      enableBackgroundIndexing: true
    )
    let (useURI, usePositions) = try project.openDocument("Use.swift")
    let greeterURI = try project.uri(for: "Greeter.swift")
    let declaration = Location(uri: greeterURI, range: Range(try project.position(of: "1️⃣", in: "Greeter.swift")))
    let call = Location(uri: useURI, range: Range(usePositions["2️⃣"]))

    let symbolInfo = try await project.testClient.send(
      SymbolInfoRequest(textDocument: TextDocumentIdentifier(useURI), position: usePositions["2️⃣"])
    )
    let usr = try XCTUnwrap(symbolInfo.only?.usr)
    XCTAssert(usr.contains("::SYNTHESIZED::"), "Expected cursor info to report a synthesized USR, got \(usr)")

    let references = try await project.testClient.send(
      ReferencesRequest(
        textDocument: TextDocumentIdentifier(useURI),
        position: usePositions["2️⃣"],
        context: ReferencesContext(includeDeclaration: true)
      )
    )
    XCTAssertEqual(references, [declaration, call])

    let workspaceReferences = try await project.testClient.send(
      WorkspaceReferencesRequest(symbol: SourceKitSymbolIdentifier(usr: usr, uri: useURI))
    )
    XCTAssertEqual(workspaceReferences, [call])

    let callHierarchyItems = try await project.testClient.send(
      CallHierarchyPrepareRequest(textDocument: TextDocumentIdentifier(useURI), position: usePositions["2️⃣"])
    )
    let item = try XCTUnwrap(callHierarchyItems?.only)
    XCTAssertEqual(item.name, "Greeter.greet()")
    XCTAssertEqual(item.uri, greeterURI)
  }

  /// Renaming a public protocol extension member from a call through a conforming type renames each occurrence once,
  /// although cursor info identifies the member with a `::SYNTHESIZED::` USR.
  func testRenameMemberReachedThroughConformingType() async throws {
    try await assertMultiFileRename(
      files: [
        "Greeter.swift": """
        public protocol Greeter {}
        extension Greeter {
          public func 1️⃣greet() {}
        }
        public struct Person: Greeter {
          public init() {}
        }
        """,
        "Use.swift": """
        func use() {
          Person().2️⃣greet()
          Person().greet()
        }
        """,
      ],
      newName: "welcome",
      expectedPrepareRenamePlaceholder: "greet",
      expected: [
        "Greeter.swift": """
        public protocol Greeter {}
        extension Greeter {
          public func welcome() {}
        }
        public struct Person: Greeter {
          public init() {}
        }
        """,
        "Use.swift": """
        func use() {
          Person().welcome()
          Person().welcome()
        }
        """,
      ]
    )
  }
}
