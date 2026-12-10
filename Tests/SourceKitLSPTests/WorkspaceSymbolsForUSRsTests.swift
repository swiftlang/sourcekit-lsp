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

final class WorkspaceSymbolsForUSRsTests: SourceKitLSPTestCase {
  func testSourceSymbolsInRequestOrder() async throws {
    let project = try await IndexedSingleSwiftFileTestProject(
      """
      struct 1️⃣Outer {
        struct Inner {
          func 2️⃣method() {}
        }
      }
      """
    )
    let outerUSR = "s:4test5OuterV"
    let methodUSR = "s:4test5OuterV5InnerV6methodyyF"

    let symbols = try await project.testClient.send(
      WorkspaceSymbolsForUSRsRequest(usrs: [methodUSR, "s:4test7UnknownV", outerUSR, methodUSR])
    )

    // Unknown USRs are omitted and duplicates are reported once, in the order they were first requested.
    XCTAssertEqual(
      symbols,
      [
        WorkspaceSymbol(
          name: "method()",
          kind: .method,
          containerName: "Outer.Inner",
          location: .location(Location(uri: project.fileURI, range: Range(project.positions["2️⃣"]))),
          data: SourceKitWorkspaceSymbolData(usr: methodUSR, interfaceURI: nil, moduleName: nil).encodeToLSPAny()
        ),
        WorkspaceSymbol(
          name: "Outer",
          kind: .struct,
          location: .location(Location(uri: project.fileURI, range: Range(project.positions["1️⃣"]))),
          data: SourceKitWorkspaceSymbolData(usr: outerUSR, interfaceURI: nil, moduleName: nil).encodeToLSPAny()
        ),
      ]
    )
  }

  func testSystemSymbolIsLocatedInGeneratedInterface() async throws {
    let project = try await IndexedSingleSwiftFileTestProject(
      """
      let x: String = ""
      """,
      capabilities: ClientCapabilities(
        workspace: .init(symbol: .init(resolveSupport: .init(properties: ["location"]))),
        experimental: [GetReferenceDocumentRequest.method: .dictionary(["supported": .bool(true)])]
      ),
      indexSystemModules: true
    )

    let symbols = try await project.testClient.send(WorkspaceSymbolsForUSRsRequest(usrs: ["s:SS"]))

    let symbol = try XCTUnwrap(symbols.only)
    XCTAssertEqual(symbol.name, "String")
    XCTAssertEqual(symbol.sourceKitData?.usr, "s:SS")
    guard case .uri(let uri) = symbol.location else {
      XCTFail("Expected a URI-only location, got \(symbol.location)")
      return
    }
    XCTAssertEqual(uri.uri.arbitrarySchemeURL.scheme, "sourcekit-lsp")

    // The interface location resolves like one from `sourcekit/workspace/symbolInfo`.
    let resolved = try await project.testClient.send(WorkspaceSymbolResolveRequest(workspaceSymbol: symbol))
    guard case .location = resolved.location else {
      XCTFail("Expected a resolved location, got \(resolved.location)")
      return
    }
  }
}
