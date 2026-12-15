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

@_spi(SourceKitLSP) package import LanguageServerProtocol
@_spi(SourceKitLSP) import SKLogging
import SKUtilities
import SemanticIndex
import SourceKitD
import SourceKitLSP
import SwiftSyntax

extension SwiftLanguageService {
  package func inactiveRegions(_ req: InactiveRegionsRequest) async throws -> InactiveRegionsResponse {
    if (try? ReferenceDocumentURL(from: req.textDocument.uri)) != nil {
      // Generated interfaces and macro expansions don't contain `#if` clauses that are evaluated against the
      // document's build settings.
      return InactiveRegionsResponse(regions: [])
    }

    await semanticIndexManagerTask.value?.prepareFileForEditorFunctionality(
      req.textDocument.uri.buildSettingsFile
    )
    let snapshot = try await self.latestSnapshot(for: req.textDocument.uri)
    guard let compileCommand = await self.compileCommand(for: req.textDocument.uri, fallbackAfterTimeout: false),
      !compileCommand.isFallback
    else {
      // Without real build settings the conditions can't be evaluated reliably.
      return InactiveRegionsResponse(regions: [])
    }

    let skreq = sourcekitd.dictionary([
      keys.sourceFile: snapshot.uri.sourcekitdSourceFile,
      keys.primaryFile: snapshot.uri.primaryFile?.pseudoPath,
      keys.compilerArgs: compileCommand.compilerArgs as [any SKDRequestValue],
    ])
    let dict = try await send(sourcekitdRequest: \.activeRegions, skreq, snapshot: snapshot)
    guard let results: SKDResponseArray = dict[keys.results] else {
      return InactiveRegionsResponse(regions: [])
    }

    var inactiveClauseOffsets: [Int] = []
    // swift-format-ignore: ReplaceForEachWithForLoop
    // Reference is to `SKDResponseArray.forEach`, not `Array.forEach`.
    results.forEach { (_, result) -> Bool in
      let isActive: Bool = result[keys.isActive] ?? false
      if !isActive, let offset: Int = result[keys.offset] {
        inactiveClauseOffsets.append(offset)
      }
      return true
    }

    let syntaxTree = await syntaxTreeManager.syntaxTree(for: snapshot)
    let inactiveClauseOffsetSet = Set(inactiveClauseOffsets)
    let regions = inactiveClauseOffsets.compactMap { offset -> Range<Position>? in
      guard let token = syntaxTree.token(at: AbsolutePosition(utf8Offset: offset)),
        let clause = token.parent?.as(IfConfigClauseSyntax.self),
        clause.poundKeyword.id == token.id
      else {
        logger.error("No #if clause at offset \(offset) reported by sourcekitd")
        return nil
      }
      // sourcekitd also reports clauses with a `compiler(...)` or `swift(...)` condition inside an inactive clause, whose
      // region already covers them.
      if Self.hasEnclosingClause(of: clause, amongOffsets: inactiveClauseOffsetSet) {
        return nil
      }
      return inactiveBodyRange(of: clause, in: snapshot)
    }
    return InactiveRegionsResponse(regions: regions)
  }

  /// Whether a `#if` clause enclosing `clause` starts at one of `offsets`.
  private static func hasEnclosingClause(of clause: IfConfigClauseSyntax, amongOffsets offsets: Set<Int>) -> Bool {
    var ancestor = clause.parent
    while let node = ancestor {
      if let enclosingClause = node.as(IfConfigClauseSyntax.self),
        offsets.contains(enclosingClause.poundKeyword.positionAfterSkippingLeadingTrivia.utf8Offset)
      {
        return true
      }
      ancestor = node.parent
    }
    return false
  }

  /// The lines between the clause's directive line and the next directive line of the same `#if`, from the start of
  /// the first line to the end of the last line. `nil` if there are no such lines.
  private func inactiveBodyRange(of clause: IfConfigClauseSyntax, in snapshot: DocumentSnapshot) -> Range<Position>? {
    let directiveEnd =
      clause.condition?.endPositionBeforeTrailingTrivia ?? clause.poundKeyword.endPositionBeforeTrailingTrivia
    guard
      let nextDirective = clause.lastToken(viewMode: .sourceAccurate)?.nextToken(viewMode: .sourceAccurate),
      nextDirective.parent?.is(IfConfigClauseSyntax.self) == true || nextDirective.tokenKind == .poundEndif
    else {
      return nil
    }
    let firstLine = snapshot.position(of: directiveEnd).line + 1
    let lastLine = snapshot.position(of: nextDirective.positionAfterSkippingLeadingTrivia).line - 1
    guard firstLine <= lastLine, var lastLineContents = snapshot.lineTable.line(at: lastLine) else {
      return nil
    }
    while lastLineContents.last?.isNewline ?? false {
      lastLineContents.removeLast()
    }
    return Position(line: firstLine, utf16index: 0)..<Position(line: lastLine, utf16index: lastLineContents.utf16.count)
  }
}
