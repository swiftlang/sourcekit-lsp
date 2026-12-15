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

final class InactiveRegionsTests: SourceKitLSPTestCase {
  private func inactiveRegions(
    _ markedSource: String,
    compileFlags: String
  ) async throws -> (regions: [Range<Position>], positions: DocumentPositions) {
    let project = try await MultiFileTestProject(files: [
      "test.swift": markedSource,
      "compile_flags.txt": compileFlags,
    ])
    let (uri, positions) = try project.openDocument("test.swift")
    let response = try await project.testClient.send(InactiveRegionsRequest(textDocument: TextDocumentIdentifier(uri)))
    return (response.regions, positions)
  }

  func testInactiveRegionsCoverBodyLinesOfInactiveClauses() async throws {
    let (regions, positions) = try await inactiveRegions(
      """
      #if FOO
      func active() {}
      #else
      1️⃣func inactive() {
        print("inactive")
      }2️⃣
      #endif
      """,
      compileFlags: "-DFOO"
    )
    XCTAssertEqual(regions, [positions["1️⃣"]..<positions["2️⃣"]])
  }

  func testInactiveRegionsForEachInactiveClauseOfAnIfConfig() async throws {
    let (regions, positions) = try await inactiveRegions(
      """
      #if BAR // trailing comment
      1️⃣func bar() {}2️⃣
      #elseif FOO
      func foo() {}
      #elseif BAZ
      3️⃣func baz() {}6️⃣
      #else
      4️⃣func other() {}5️⃣
      #endif
      """,
      compileFlags: "-DFOO"
    )
    XCTAssertEqual(
      regions,
      [
        positions["1️⃣"]..<positions["2️⃣"],
        positions["3️⃣"]..<positions["6️⃣"],
        positions["4️⃣"]..<positions["5️⃣"],
      ]
    )
  }

  func testInactiveRegionsInsideActiveClause() async throws {
    let (regions, positions) = try await inactiveRegions(
      """
      struct S {
        #if FOO
        func foo() {
          #if BAR
      1️⃣      print("bar")2️⃣
          #endif
        }
        #else
      3️⃣  func other() {}4️⃣
        #endif
      }
      """,
      compileFlags: "-DFOO"
    )
    XCTAssertEqual(regions, [positions["1️⃣"]..<positions["2️⃣"], positions["3️⃣"]..<positions["4️⃣"]])
  }

  func testNestedClausesInsideInactiveClauseAreCoveredByOuterRegion() async throws {
    let (regions, positions) = try await inactiveRegions(
      """
      #if BAR
      1️⃣#if FOO
      func foo() {}
      #else
      func other() {}
      #endif2️⃣
      #endif
      """,
      compileFlags: "-DFOO"
    )
    XCTAssertEqual(regions, [positions["1️⃣"]..<positions["2️⃣"]])
  }

  func testNestedVersionCheckInsideInactiveClauseIsCoveredByOuterRegion() async throws {
    // Version checks inside an inactive clause are reported as unparsed, not inactive.
    let (regions, positions) = try await inactiveRegions(
      """
      #if BAR
      1️⃣#if compiler(>=5)
      func foo() {}
      #else
      func other() {}
      #endif2️⃣
      #endif
      """,
      compileFlags: "-DFOO"
    )
    XCTAssertEqual(regions, [positions["1️⃣"]..<positions["2️⃣"]])
  }

  func testInactiveRegionsForVersionChecks() async throws {
    let (regions, positions) = try await inactiveRegions(
      """
      #if compiler(>=99)
      1️⃣func future() {}2️⃣
      #else
      func current() {}
      #endif
      #if swift(>=5)
      func modern() {}
      #else
      3️⃣func legacy() {}4️⃣
      #endif
      """,
      compileFlags: "-DFOO"
    )
    XCTAssertEqual(regions, [positions["1️⃣"]..<positions["2️⃣"], positions["3️⃣"]..<positions["4️⃣"]])
  }

  func testInactiveClausesWithoutBodyLinesHaveNoRegion() async throws {
    let (regions, _) = try await inactiveRegions(
      """
      #if BAR
      #endif
      #if BAR
      #elseif FOO
      #endif
      """,
      compileFlags: "-DFOO"
    )
    XCTAssertEqual(regions, [])
  }

  func testInactiveRegionsForPostfixIfConfig() async throws {
    let (regions, positions) = try await inactiveRegions(
      """
      struct S {
        var x: Int
      }
      func test(s: S) {
        _ = s
      #if BAR
      1️⃣    .x2️⃣
      #endif
      }
      """,
      compileFlags: "-DFOO"
    )
    XCTAssertEqual(regions, [positions["1️⃣"]..<positions["2️⃣"]])
  }
}
